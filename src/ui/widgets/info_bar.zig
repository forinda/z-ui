// SPDX-License-Identifier: MIT

//! Info bar: a message across the top of what it is about ("The file
//! changed on disk.") with buttons for what to do about it ("Reload")
//! and a close button. Inline, above the content, not in a toast: it
//! stays until it's answered or closed.
//!
//!     const acts = [_]zui.Action{.{ .name = "reload", .label = "Reload" }};
//!     const r = try zui.widgets.infoBar(f, @src(), rect, "The file changed on disk.", &app.changed, .{
//!         .severity = .warning,
//!         .actions = &acts,
//!     });
//!     for (r.pressed) |k| app.run(acts[k].name); // or action.dispatch
//!
//! In a layout, above the content (its height follows the slide; the
//! same `src` for both, so both find the same bar):
//!
//!     const here = @src();
//!     const top = try l.node(column, .{ .width = .grow, .content = try zui.widgets.infoBarContent(f, here, msg, app.changed, opts) });
//!     ...
//!     _ = try zui.widgets.infoBar(f, here, l.rect(top), msg, &app.changed, opts);
//!
//! Modelled on GTK 4's `GtkInfoBar` and libadwaita's `AdwBanner`. A
//! severity (`Severity`: info, warning, error, question, GTK's message
//! types) picks the icon (Lucide's info, triangle alert, circle x,
//! circle question mark) and the color of it and the bar's edge: the
//! theme's accent, `warning` or `invalid` (audited at 3:1 on the
//! background and the surface, `Theme.pairs`), on the surface. The icon
//! is named by the severity ("Warning") for screen readers: the color
//! isn't the only sign.
//!
//! Buttons are `zui.Action`s, as the toolbar's: each fires its name
//! (`Frame.fire`, for `action.dispatch`), and `Result.pressed` lists the
//! ones pressed this frame, in the bar's order, so two pressed in one
//! frame (a click and Enter on another) both come. A disabled action is
//! a muted button that takes nothing. The close button, or Escape while
//! something in the bar has focus (GtkInfoBar's binding), sets
//! `revealed` false and `Result.closed`. The message is a rich label
//! (`RichSpan`s: bold, colored, links, followed in `Result.links`).
//!
//! Showing and hiding: `revealed` slides it in and out, as GtkRevealer's
//! slide-down (250 ms, ease-out-cubic): the bar's bottom shows first,
//! and `Result.height` (and `content`'s height, for a layout) is the
//! part shown, so what's below moves with it. While it slides it takes
//! no input and no Tab: only a bar wholly shown does. Under reduced
//! motion it's there, and gone, at once. A bar not showing a pixel has
//! no nodes.
//!
//! Screen readers: the bar is an `alert` for errors and warnings and a
//! `status` for info and questions (WAI-ARIA: an alert is important and
//! usually time-sensitive; a status is advisory), named by its message,
//! its icon, message, buttons and close under it. One that appears is
//! announced as toasts are: its node comes, and the AT-SPI bridge sends
//! `ChildrenChanged` `add` for it, which Orca presents for alerts.
//!
//! Spec: https://www.w3.org/TR/wai-aria-1.2/#alert,
//! https://www.w3.org/TR/wai-aria-1.2/#status; GTK 4's
//! gtk/deprecated/gtkinfobar.c, libadwaita's adw-banner.c.
// ponytail: buttons stay on the message's line, the message wrapping
// into what they leave; on a narrow bar GTK puts them below. Add a
// second row when the message would get less than its longest word.
// ponytail: no announcement API (GTK 4.14's `gtk_accessible_announce`,
// AT-SPI's `Announcement`): an alert is heard by its node appearing,
// as GtkInfoBar's and toasts' are. Add `Frame.announce` with live
// regions if a bar whose message changes in place must be heard again.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const Id = @import("../core/id.zig").Id;
const Action = @import("../core/action.zig").Action;
const Interaction = @import("../core/input.zig").Interaction;
const Role = @import("../core/semantics.zig").Role;
const Theme = @import("../core/theme.zig").Theme;
const layout = @import("../core/layout.zig");
const animate = @import("../core/animate.zig");
const measure = @import("../text/measure.zig");
const icons = @import("../icons/icons.zig");
const lucide = @import("../icons/lucide.zig");
const common = @import("common.zig");
const icon = @import("icon.zig");
const rich_label = @import("rich_label.zig");
const segmented = @import("segmented.zig");

/// What kind of message a bar holds: GTK's message types.
pub const Severity = enum {
    /// Something to know ("Opened read-only").
    info,
    /// Something to take care over ("The file changed on disk").
    warning,
    /// Something that went wrong ("Couldn't save").
    @"error",
    /// Something to answer ("Reload the file?").
    question,

    /// Its node's role: `alert` for errors and warnings, else `status`.
    pub fn role(s: Severity) Role {
        return switch (s) {
            .@"error", .warning => .alert,
            .info, .question => .status,
        };
    }

    /// Its icon and edge's color in `t`.
    pub fn color(s: Severity, t: *const Theme) Color {
        return switch (s) {
            .info, .question => t.colors.accent,
            .warning => t.colors.warningColor(),
            .@"error" => t.colors.invalid,
        };
    }

    /// Its icon (Lucide).
    pub fn iconOf(s: Severity) icons.Icon {
        return switch (s) {
            .info => lucide.info,
            .warning => lucide.triangle_alert,
            .@"error" => lucide.circle_x,
            .question => lucide.circle_question_mark,
        };
    }

    /// What its icon is called for screen readers.
    pub fn name(s: Severity) []const u8 {
        return switch (s) {
            .info => "Information",
            .warning => "Warning",
            .@"error" => "Error",
            .question => "Question",
        };
    }
};

/// How an info bar is built.
pub const Options = struct {
    /// Tells apart bars built by the same call (in a loop).
    key: u64 = 0,
    severity: Severity = .info,
    /// A button per action at the bar's right end, in order. Borrowed
    /// for the call.
    actions: []const Action = &.{},
    /// A close button; Escape within the bar closes it too.
    closable: bool = true,
    /// The message's spans: bold, colors, links (`rich_label.Span`).
    /// Borrowed for the call.
    spans: []const rich_label.Span = &.{},
    /// The most it grows to (pixels): a longer message is cut there,
    /// from its top, the buttons inside it.
    max_height: ?f32 = null,
};

/// What happened to an info bar this frame.
pub const Result = struct {
    /// The actions pressed, as indexes into `Options.actions`, in the
    /// bar's order; empty for none. In the frame's arena.
    pressed: []const usize = &.{},
    /// Closed this frame (the close button or Escape): `revealed` is
    /// false now.
    closed: bool = false,
    /// The message's links followed, as indexes into `Options.spans`.
    links: []const usize = &.{},
    /// How much of the bar shows (pixels): what follows goes this far
    /// below `rect`'s top. 0 while hidden.
    height: f32 = 0,
    /// The bar's id.
    id: Id = .none,
};

/// How it slides: GtkRevealer's 250 ms of ease-out-cubic.
const reveal_curve: animate.Curve = .eased(250, .ease_out_cubic);

/// An info bar across `rect`'s width from its top, showing `message`
/// while `revealed.*` (set false when it's closed); its height is its
/// own, the message wrapped at the width (`Result.height`, `content`).
/// `message` is borrowed for the call.
pub fn infoBar(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, message: []const u8, revealed: *bool, opts: Options) !Result {
    const id = f.id(src, opts.key);
    const t = try reveal(f, id, revealed.*);
    const g = try geometry(f, opts);
    const msg = try rich_label.content(f, message, opts.spans, .{});
    const natural = g.fullHeight(msg, rect.w);
    const full = g.capped(natural, opts.max_height);
    const shown = @round(full * t);
    // A bar not showing a pixel: nothing drawn, no nodes.
    if (shown <= 0) return .{ .id = id };
    // Slid down as GtkRevealer's slide-down: its bottom shows first.
    const bar: Rect = .{ .x = rect.x, .y = rect.y + shown - full, .w = rect.w, .h = full };
    const visible: Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = shown };
    // Only a bar wholly shown, and staying, takes input (and Tab).
    const live = revealed.* and shown >= full;

    try f.pushId(id);
    defer f.popId();
    const s = f.scale;
    const row_y = bar.y + g.pad;
    const row_h = full - 2 * g.pad;
    const ctl_y = @round(row_y + (row_h - g.ctl_h) / 2);
    // From the right: the close button, then the actions.
    var right = bar.x + bar.w - g.pad;
    const close_id = closeId(id);
    var close_rect: Rect = undefined;
    if (opts.closable) {
        right -= g.ctl_h;
        close_rect = .{ .x = right, .y = ctl_y, .w = g.ctl_h, .h = g.ctl_h };
        right -= g.gap;
    }
    const slots = try f.arena.alloc(Rect, opts.actions.len);
    var k = opts.actions.len;
    while (k > 0) {
        k -= 1;
        right -= g.buttons[k];
        slots[k] = .{ .x = right, .y = ctl_y, .w = g.buttons[k], .h = g.ctl_h };
        right -= g.gap;
    }

    // Input before any node: a bar closed this frame is described as
    // closing, not as it was.
    var pressed: std.ArrayList(usize) = .empty;
    const ins = try f.arena.alloc(Interaction, opts.actions.len);
    for (opts.actions, slots, ins, 0..) |a, r, *i, n| {
        const bid = buttonId(id, n);
        i.* = if (live and a.enabled) try f.interact(bid, r, .{ .click = true, .focus = true }) else .{};
        if (live and a.enabled and common.activated(f, bid, i.*)) {
            try f.fire(a.name);
            try pressed.append(f.arena, n);
        }
    }
    const close_i: Interaction = if (live and opts.closable) try f.interact(close_id, close_rect, .{ .click = true, .focus = true }) else .{};
    const label_src = @src();
    const label_id = f.id(label_src, 0);
    var closed = live and opts.closable and common.activated(f, close_id, close_i);
    if (live and opts.closable and !closed and !f.escape_taken and escapeWithin(f, id, label_id, opts)) {
        closed = true;
        f.escape_taken = true;
    }
    if (closed) {
        revealed.* = false;
        // The slide out starts now, not next frame.
        _ = try reveal(f, id, false);
    }

    const c = f.theme.colors;
    const tint = opts.severity.color(f.theme);
    const radius = f.theme.radii.md * s;
    const sliding = shown < full;
    if (sliding) try f.draw(.{ .push_clip = visible });
    try f.draw(.{ .rect = .{ .bounds = bar, .color = c.surface, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = bar, .color = tint, .width = @max(1, @round(s)), .radius = .all(radius) } });
    try f.beginNode(.{ .id = id, .role = opts.severity.role(), .label = message, .bounds = visible });
    const icon_rect: Rect = .{ .x = bar.x + g.pad, .y = @round(row_y + (row_h - g.icon) / 2), .w = g.icon, .h = g.icon };
    try icon.icon(f, icon_rect, opts.severity.iconOf(), .{ .size = icon_size, .weight = icon_weight, .color = tint, .label = opts.severity.name() });
    const msg_x = icon_rect.x + g.icon + g.gap;
    const msg_w = g.messageWidth(rect.w);
    const msg_h = @ceil(msg.height(msg.ctx, msg_w));
    // Cut to the bar (`max_height`): from its top, drawn and taking
    // input no further; links wholly below no Tab stops (the label's
    // rect the part shown).
    const cut = msg_h > row_h;
    const row: Rect = .{ .x = msg_x, .y = row_y, .w = msg_w, .h = @max(0, row_h) };
    if (cut) {
        try f.draw(.{ .push_clip = row });
        try f.pushInputClip(row);
    }
    const r = try rich_label.richLabel(f, label_src, .{ .x = msg_x, .y = if (cut) row_y else @round(row_y + (row_h - msg_h) / 2), .w = msg_w, .h = if (cut) row.h else msg_h }, message, opts.spans, .{ .inert = !live or closed });
    if (cut) {
        f.popInputClip();
        try f.draw(.pop_clip);
    }
    for (opts.actions, slots, ins, 0..) |a, sl, i, n| {
        const bid = buttonId(id, n);
        try f.describe(.{ .id = if (a.enabled) bid else .none, .role = .button, .label = a.label, .bounds = sl, .disabled = !a.enabled });
        try segmented.face(f, bid, sl, a.label, false, i, !a.enabled, true);
    }
    if (opts.closable) {
        try f.describe(.{ .id = close_id, .role = .button, .label = "Close", .bounds = close_rect });
        const hot = try common.transition(f, .of(close_id, @src(), 0), close_i.hovered or close_i.active);
        if (hot > 0) try f.draw(.{ .rect = .{ .bounds = close_rect, .color = c.control_hover.fade(hot), .radius = .all(radius) } });
        if (close_i.focused) try common.focusRing(f, close_rect, radius);
        try icon.icon(f, close_rect, lucide.x, .{ .size = icon_size, .weight = icon_weight, .color = c.text });
    }
    f.endNode();
    if (sliding) try f.draw(.pop_clip);
    return .{ .pressed = pressed.items, .closed = closed, .links = if (live) r.activated else &.{}, .height = shown, .id = id };
}

fn buttonId(bar: Id, n: usize) Id {
    return .of(bar, @src(), n);
}

fn closeId(bar: Id) Id {
    return .of(bar, @src(), 0);
}

/// An info bar's size for layout (`layout.Content`): its widths, and its
/// height at a width as `infoBar` will show it this frame (the message
/// wrapped at what the buttons leave, times how far it is revealed).
/// Give it the same `src`, `revealed` and options as the bar, at the
/// same place in the id scopes (`Frame.pushId`). Valid for the frame.
pub fn content(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, message: []const u8, revealed: bool, opts: Options) !layout.Content {
    const m = try f.arena.create(Measured);
    m.* = .{
        .g = try geometry(f, opts),
        .msg = try rich_label.content(f, message, opts.spans, .{}),
        .t = try reveal(f, f.id(src, opts.key), revealed),
        .max = opts.max_height,
    };
    return .{ .ctx = m, .max_width = m.g.fixed + m.msg.max_width, .min_width = m.g.fixed + m.msg.min_width, .height = Measured.height };
}

const Measured = struct {
    g: Geometry,
    msg: layout.Content,
    t: f32,
    max: ?f32,

    fn height(ctx: *const anyopaque, width: f32) f32 {
        const m: *const Measured = @ptrCast(@alignCast(ctx));
        return @round(m.g.capped(m.g.fullHeight(m.msg, width), m.max) * m.t);
    }
};

/// Where a bar's parts go across it (pixels).
const Geometry = struct {
    pad: f32,
    gap: f32,
    icon: f32,
    ctl_h: f32,
    /// Each action's button's width.
    buttons: []const f32,
    /// The width of all but the message.
    fixed: f32,

    /// The message's width in a bar `w` wide.
    fn messageWidth(g: Geometry, w: f32) f32 {
        return @max(0, w - g.fixed);
    }

    /// The bar's height wholly shown, `w` wide: its message wrapped,
    /// or its controls, whichever is higher, and padding.
    /// `full` within `max`, never too short for a button's row.
    fn capped(g: Geometry, full: f32, max: ?f32) f32 {
        const m = max orelse return full;
        return @min(full, @max(m, g.ctl_h + 2 * g.pad));
    }

    fn fullHeight(g: Geometry, msg: layout.Content, w: f32) f32 {
        const h = msg.height(msg.ctx, g.messageWidth(w));
        return @max(@ceil(if (h > 0) h else 0), g.ctl_h) + 2 * g.pad;
    }
};

fn geometry(f: *Ui.Frame, opts: Options) error{OutOfMemory}!Geometry {
    const s = f.scale;
    const pad = @round(f.theme.spacing.md * s);
    const ctl_h = common.controlHeight(f);
    const icon_px = @round(icon_size * s);
    const inner = @round(f.theme.spacing.lg * s);
    const buttons = try f.arena.alloc(f32, opts.actions.len);
    var fixed = pad + icon_px + pad + pad;
    for (opts.actions, buttons) |a, *w| {
        const text = if (f.faces.len > 0) measure.width(f.faces, a.label, f.theme.text_sizes.body * s) else 0;
        w.* = @ceil(text) + 2 * inner;
        fixed += pad + w.*;
    }
    if (opts.closable) fixed += pad + ctl_h;
    return .{ .pad = pad, .gap = pad, .icon = icon_px, .ctl_h = ctl_h, .buttons = buttons, .fixed = fixed };
}

/// The icons' size, logical pixels, and their strokes' weight: Lucide's
/// 2 on its 24 grid is 1.33 px at 16, a smudge at scale 1; 1.5 makes
/// it 2 px, as GNOME's 16 px symbolic icons' strokes read.
const icon_size = 16;
const icon_weight = 1.5;

/// 0..1: how far bar `id` shows, sliding toward `revealed` as
/// GtkRevealer's slide-down (250 ms, ease-out-cubic; at once under
/// reduced motion). The first frame it's asked for starts hidden, so a
/// bar built revealed slides in. The find bar slides the same way.
pub fn reveal(f: *Ui.Frame, id: Id, revealed: bool) error{OutOfMemory}!f32 {
    return f.animateFrom(.of(id, @src(), 0), 0, if (revealed) 1 else 0, reveal_curve) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // a key of its own
    };
}

/// Whether Escape went to something in bar `id`: a button, the close,
/// or a link in its message (`label_id`'s).
fn escapeWithin(f: *const Ui.Frame, id: Id, label_id: Id, opts: Options) bool {
    const esc = &[_]@import("../platform/key.zig").Key{.escape};
    for (0..opts.actions.len) |n| {
        const bid = buttonId(id, n);
        if (common.keyPressed(f, bid, f.interaction(bid), esc, false)) return true;
    }
    if (common.keyPressed(f, closeId(id), f.interaction(closeId(id)), esc, false)) return true;
    for (opts.spans, 0..) |sp, n| if (sp.link != null) {
        const lid = rich_label.linkId(label_id, n);
        if (common.keyPressed(f, lid, f.interaction(lid), esc, false)) return true;
    };
    return false;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Node = @import("../core/semantics.zig").Node;
const action = @import("../core/action.zig");

const acts = [_]Action{
    .{ .name = "reload", .label = "Reload" },
    .{ .name = "keep", .label = "Keep" },
    .{ .name = "merge", .label = "Merge", .enabled = false },
};

const at: Rect = .{ .x = 10, .y = 10, .w = 460, .h = 0 };

/// A bar in a test Ui: a button above it, so Tab has somewhere else to go.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    revealed: bool = true,
    opts: Options = .{ .actions = &acts },
    message: []const u8 = "The file changed on disk.",
    last: Result = .{},
    ran: []const usize = &.{},

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(480, 200, 1);
        _ = try @import("button.zig").button(&s.f, @src(), .{ .x = 10, .y = 160, .w = 60, .h = 24 }, "Below", .{});
        s.last = try infoBar(&s.f, @src(), at, s.message, &s.revealed, s.opts);
        s.ran = try action.dispatch(&s.f, &acts);
        try s.f.end();
    }

    /// A frame long after the last: any slide is over.
    fn settle(s: *Scene) !void {
        s.t.ui.clock_ms += 1000;
        try s.frame();
    }

    fn node(s: *const Scene, role: Role, label: []const u8) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and (label.len == 0 or std.mem.eql(u8, n.label, label))) return n;
        return null;
    }

    fn press(s: *Scene, label: []const u8) void {
        const b = s.node(.button, label).?.bounds;
        t_ui.click(&s.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    }
};

fn scene(s: *Scene) !void {
    s.* = .{};
    try s.t.init();
    s.t.ui.reduced_motion = true;
}

test "#425: errors and warnings are alerts, info and questions statuses, named by the message; the icon says the severity in its color" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    inline for (.{ .@"error", .warning, .info, .question }, .{ .alert, .alert, .status, .status }) |sev, role| {
        s.opts.severity = sev;
        try s.frame();
        const bar = s.node(role, "").?;
        try testing.expectEqualStrings(s.message, bar.label);
        try testing.expectEqual(s.last.height, bar.bounds.h);
        const img = s.node(.image, "").?;
        try testing.expectEqualStrings(Severity.name(sev), img.label);
        var tinted = false;
        for (s.f.list.commands.items) |c| if (c == .path) {
            tinted = tinted or std.meta.eql(c.path.paint.solid, Severity.color(sev, s.f.theme));
        };
        try testing.expect(tinted);
    }
    // Under the bar: its icon, message, buttons and close.
    const bar = s.node(.status, "").?;
    var under: usize = 0;
    for (s.f.semantics.nodes.items) |n| if (n.parent != null and std.mem.eql(u8, s.f.semantics.nodes.items[n.parent.?].label, bar.label) and s.f.semantics.nodes.items[n.parent.?].role == .status) {
        under += 1;
    };
    try testing.expectEqual(1 + 1 + acts.len + 1, under);
    try testing.expect(s.node(.button, "Close") != null);
}

test "#425: a pressed action fires its name and is listed; a disabled one takes nothing" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    try s.frame();
    s.press("Keep");
    try s.frame();
    try testing.expectEqualSlices(usize, &.{1}, s.last.pressed);
    try testing.expectEqualSlices(usize, &.{1}, s.ran);
    try testing.expect(s.revealed); // pressing doesn't close it
    s.press("Merge");
    try s.frame();
    try testing.expectEqual(0, s.last.pressed.len);
    try testing.expect(s.node(.button, "Merge").?.state.disabled);
}

test "#425: two pressed in one frame both come, in the bar's order" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    try s.frame();
    s.press("Keep"); // Keep focused
    try s.frame();
    // Enter on Keep, then a click on Reload, in one frame.
    t_ui.key(&s.t.ui, .enter);
    s.press("Reload");
    try s.frame();
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, s.last.pressed);
}

test "#425: the close button, or Escape within the bar, closes it; Escape elsewhere doesn't" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    try s.frame();
    s.press("Below"); // focus outside the bar
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(s.revealed and !s.last.closed);
    s.press("Close");
    try s.frame();
    try testing.expect(!s.revealed and s.last.closed);
    try s.frame();
    try testing.expectEqual(0, s.last.height);
    try testing.expect(s.node(.alert, "") == null and s.node(.status, "") == null);
    // Shown again, Escape on a focused button closes it.
    s.revealed = true;
    try s.frame();
    s.press("Reload");
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(!s.revealed and s.last.closed);
    try testing.expect(s.f.escape_taken);
    // Not closable: no close button, and Escape leaves it.
    s.revealed = true;
    s.opts.closable = false;
    try s.frame();
    try testing.expect(s.node(.button, "Close") == null);
    s.press("Reload");
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(s.revealed);
}

test "#425: it slides in over 250 ms, the height growing, taking no click or Tab until wholly shown" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    s.t.ui.reduced_motion = false;
    s.revealed = false;
    try s.frame();
    try testing.expectEqual(0, s.last.height);
    try testing.expect(s.node(.status, "") == null);
    s.revealed = true;
    try s.frame(); // starts at 0: nothing shows yet
    try testing.expectEqual(0, s.last.height);
    try testing.expect(s.f.redraw);
    s.t.ui.clock_ms += 100;
    try s.frame();
    const part = s.last.height;
    const bar = s.node(.status, "").?;
    try testing.expect(part > 0 and bar.bounds.h == part);
    // The press lands on a button, but it isn't shown wholly: nothing.
    s.press("Reload");
    s.t.ui.clock_ms += 10;
    try s.frame();
    try testing.expectEqual(0, s.last.pressed.len);
    t_ui.key(&s.t.ui, .tab);
    s.t.ui.clock_ms += 10;
    try s.frame();
    for (s.f.semantics.nodes.items) |n| try testing.expect(!n.state.focused or std.mem.eql(u8, n.label, "Below"));
    try s.settle();
    try testing.expect(s.last.height > part);
    try testing.expect(!s.f.redraw);
    s.press("Reload");
    try s.frame();
    try testing.expectEqualSlices(usize, &.{0}, s.last.pressed);
}

test "#425: closed, it slides out taking nothing, then has no nodes; under reduced motion it goes at once" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    s.t.ui.reduced_motion = false;
    try s.frame();
    try s.settle();
    const full = s.last.height;
    s.press("Close");
    try s.frame();
    try testing.expect(!s.revealed);
    s.t.ui.clock_ms += 100;
    try s.frame();
    try testing.expect(s.last.height > 0 and s.last.height < full);
    // Sliding out: still described, but nothing to Tab to or press.
    try testing.expect(s.node(.status, "") != null);
    s.press("Reload");
    s.t.ui.clock_ms += 10;
    try s.frame();
    try testing.expectEqual(0, s.last.pressed.len);
    t_ui.key(&s.t.ui, .tab);
    s.t.ui.clock_ms += 10;
    try s.frame();
    for (s.f.semantics.nodes.items) |n| try testing.expect(!n.state.focused or std.mem.eql(u8, n.label, "Below"));
    try s.settle();
    try testing.expectEqual(0, s.last.height);
    try testing.expect(s.node(.status, "") == null);
    // Reduced motion: whole the frame it's revealed, gone the frame after it closes.
    s.t.ui.reduced_motion = true;
    s.revealed = true;
    try s.frame();
    try testing.expectEqual(full, s.last.height);
    try testing.expect(!s.f.redraw);
    s.press("Close");
    try s.frame();
    try s.frame();
    try testing.expectEqual(0, s.last.height);
}

test "#425: a link in the message is followed; the message wraps, and the height with it" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    s.message = "Saved elsewhere. Open the folder to see it.";
    s.opts.spans = &.{.{ .start = 17, .end = 32, .link = "folder" }};
    try s.frame();
    const one_line = s.last.height;
    const link = s.node(.link, "Open the folder").?.bounds;
    t_ui.click(&s.t.ui, link.x + 2, link.y + 2);
    try s.frame();
    try testing.expectEqualSlices(usize, &.{0}, s.last.links);
    // The link has focus now: Escape there closes the bar too.
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(s.last.closed);
    s.revealed = true;
    // Long enough to wrap: taller.
    s.message = "Saved elsewhere. Open the folder to see it, or keep working here as if nothing had happened at all, which is fine.";
    try s.frame();
    try testing.expect(s.last.height > one_line);
}

test "#425: content's height is the bar's at that width, times how far it shows; a column puts it above content, moving with it" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    s.t.ui.reduced_motion = false;
    s.message = "Settings changed. Restart to use them, or carry on with the old ones for now if you like.";
    const here = @src(); // the same id for the content and the bar
    for (0..3) |k| {
        s.t.ui.clock_ms = @intCast(k * 100);
        var f = try s.t.frame(480, 300, 1);
        var l: layout.Layout = .init(f.arena);
        const column = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow });
        const top = try l.node(column, .{ .width = .grow, .content = try content(&f, here, s.message, true, s.opts) });
        const rest = try l.node(column, .{ .width = .grow, .height = .grow });
        l.solve(.{ .x = 0, .y = 0, .w = 300, .h = 300 });
        const r = try infoBar(&f, here, l.rect(top), s.message, &s.revealed, s.opts);
        try f.end();
        // Sliding in from 0 at the first frame, then partway, then a bit more.
        if (k == 0) try testing.expectEqual(0, r.height) else try testing.expect(r.height > 0);
        try testing.expectEqual(r.height, l.rect(top).h);
        try testing.expectEqual(r.height, l.rect(rest).y);
    }
    // Narrower wraps more; hidden is 0 high.
    s.t.ui.clock_ms = 2000;
    var f = try s.t.frame(480, 300, 1);
    const c = try content(&f, here, s.message, true, s.opts);
    try testing.expect(c.height(c.ctx, 260) > c.height(c.ctx, 400));
    try testing.expect(c.min_width > 0 and c.max_width > c.min_width);
    var g = try s.t.frame(480, 300, 1);
    const hidden = try content(&g, @src(), s.message, false, s.opts);
    try testing.expectEqual(0, hidden.height(hidden.ctx, 300));
}

test "#425: an alert that appears is a ChildrenChanged add on its parent, as a toast's status is" {
    if (@import("builtin").os.tag == .linux) {
        const events = @import("../platform/atspi/events.zig");
        var s: Scene = undefined;
        try scene(&s);
        defer s.t.deinit();
        s.opts.severity = .@"error";
        s.revealed = false;
        var tracker: events.Tracker = .{};
        defer tracker.deinit(testing.allocator);
        var out: std.ArrayList(events.Event) = .empty;
        defer out.deinit(testing.allocator);
        try s.frame();
        try tracker.diff(testing.allocator, s.f.semantics.nodes.items, true, &out);
        out.clearRetainingCapacity();
        s.revealed = true;
        try s.frame();
        try tracker.diff(testing.allocator, s.f.semantics.nodes.items, true, &out);
        var hex: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&hex, "{x:0>16}", .{@backingInt(s.last.id)}) catch unreachable;
        var added = false;
        for (out.items) |e| if (e.kind == .children and std.mem.eql(u8, e.detail, "add")) {
            added = added or std.mem.endsWith(u8, e.data.child, &hex);
        };
        try testing.expect(added);
    } else return error.SkipZigTest;
}

test "#425: out of memory building a bar as it slides comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var shown = true;
            for (0..3) |k| {
                ui.clock_ms = @intCast(k * 100);
                var f = try ui.begin(300, 200, 1);
                _ = try infoBar(&f, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 0 }, "Saved.", &shown, .{ .actions = &acts, .spans = &.{.{ .start = 0, .end = 5, .link = "x" }} });
                try f.end();
            }
        }
    }.run, .{});
}

test "#920 review: a link cut off with the rest of a capped message is no Tab stop" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.t.deinit();
    s.opts.actions = &.{};
    s.opts.closable = false;
    s.opts.max_height = 40;
    s.message = "A long error, line after line, that goes on and on and on past the bar's room for it, and then further still, and further, until at last there is a link to the log.";
    const start: u32 = @intCast(std.mem.indexOf(u8, s.message, "the log").?);
    s.opts.spans = &.{.{ .start = start, .end = start + 7, .link = "log" }};
    try s.settle();
    for (0..4) |_| {
        t_ui.key(&s.t.ui, .tab);
        try s.frame();
        try testing.expect(!s.node(.link, "the log").?.state.focused);
    }
}

test "golden: info bars of each severity, dark and light, and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast(), Theme.dark };
    inline for (.{ "info_bar_dark", "info_bar_light", "info_bar_high_contrast", "info_bar_dark_2x" }, 0..) |name, k| {
        t.ui.theme = themes[k];
        const sc: f32 = if (k == 3) 2 else 1; // HiDPI: icons and edges stay sharp
        var f = try t.frame(420 * sc, 230 * sc, sc);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 420 * sc, .h = 230 * sc }, .color = f.theme.colors.background } });
        var y: f32 = 8 * sc;
        const messages = [_][]const u8{ "Opened read-only.", "The file changed on disk.", "Couldn't save: the disk is full.", "Reload the file?" };
        inline for (.{ .info, .warning, .@"error", .question }, 0..) |sev, n| {
            var shown = true;
            const r = try infoBar(&f, @src(), .{ .x = 8 * sc, .y = y, .w = 404 * sc, .h = 0 }, messages[n], &shown, .{
                .key = n,
                .severity = sev,
                .actions = if (n == 1) acts[0..2] else if (n == 3) acts[0..1] else &.{},
                .closable = n != 3,
            });
            y += r.height + 8 * sc;
        }
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}
