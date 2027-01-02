// SPDX-License-Identifier: MIT

//! `startScreen` (#1137): what an app shows before its document, as
//! GNOME Builder's and JetBrains' welcome screens: its name and a line
//! under it, the actions that start (New, Open…: `zui.Action`s, fired
//! through `Frame.fire` when pressed), the places the user pinned, and
//! recent files (an app's own, or `zui.recent.list`'s), each a row with
//! its name and where it is. No recent files: a quiet line saying so.
//! Rows are one Tab stop a list (a focus group: Up/Down move, Enter
//! opens); the first action takes the focus as it first shows, so Enter
//! starts right away. Laid out centred, at most `Options.max_width` wide.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Action = @import("../core/action.zig").Action;
const button = @import("button.zig");
const label = @import("label.zig");
const common = @import("common.zig");

/// A recent file or a pinned place.
pub const Entry = struct {
    /// What it's called: a file's name.
    name: []const u8,
    /// Where it is, in words (a folder, "2 days ago"): its row's second
    /// line, and its description.
    detail: []const u8 = "",
};

pub const Options = struct {
    key: u64 = 0,
    /// The app's name, a title; and a line under it.
    title: []const u8,
    subtitle: []const u8 = "",
    /// What starts: New, Open… Disabled ones drawn so, pressed none.
    actions: []const Action = &.{},
    pinned: []const Entry = &.{},
    recent: []const Entry = &.{},
    /// Said where the recent files would be when there are none.
    empty: []const u8 = "No recent files",
    /// The content's width at most, logical px.
    max_width: f32 = 560,
};

/// What was chosen this frame, at most one of each.
pub const Result = struct {
    /// An action's index in `Options.actions` (also fired by name).
    action: ?usize = null,
    pinned: ?usize = null,
    recent: ?usize = null,
};

pub fn startScreen(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, opts: Options) error{OutOfMemory}!Result {
    var out: Result = .{};
    const id = f.id(src, opts.key);
    const s = f.scale;
    const gap = @round(f.theme.spacing.md * s);
    const row_h = @round(common.controlHeight(f) * 1.6);
    const width = @min(rect.w - 2 * gap, @round(opts.max_width * s));
    const x = rect.x + @round((rect.w - width) / 2);
    var y = rect.y + @round(f.theme.spacing.xxl * s);
    try f.beginNode(.{ .id = id, .role = .region, .label = opts.title, .bounds = rect });
    defer f.endNode();

    const title_h = @round(f.theme.text_sizes.title * s * 1.5);
    try label.label(f, .{ .x = x, .y = y, .w = width, .h = title_h }, opts.title, .{ .role = .title });
    y += title_h;
    if (opts.subtitle.len > 0) {
        const h = @round(f.theme.text_sizes.body * s * 1.6);
        try label.label(f, .{ .x = x, .y = y, .w = width, .h = h }, opts.subtitle, .{ .role = .caption });
        y += h;
    }
    y += gap;

    // The actions, a row of buttons; the first focused as it first shows.
    const First = struct { shown: bool = false };
    const first = f.state(First, id) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // a key of its own
    };
    var bx = x;
    const ch = common.controlHeight(f);
    for (opts.actions, 0..) |a, i| {
        const bw = (try button.content(f, a.label)).max_width;
        const b_src = @src();
        if (i == 0 and !first.shown) f.focus(f.id(b_src, i ^ opts.key));
        if (try button.button(f, b_src, .{ .x = bx, .y = y, .w = bw, .h = ch }, a.label, .{ .key = i ^ opts.key, .kind = if (i == 0) .primary else .normal, .disabled = !a.enabled })) {
            out.action = i;
            try f.fire(a.name);
        }
        bx += bw + gap;
    }
    first.shown = true;
    if (opts.actions.len > 0) y += ch + 2 * gap;

    if (opts.pinned.len > 0) {
        y = try section(f, id, "Pinned", opts.pinned, x, y, width, row_h, &out.pinned);
        y += gap;
    }
    if (opts.recent.len > 0) {
        _ = try section(f, id, "Recent", opts.recent, x, y, width, row_h, &out.recent);
    } else {
        const h = @round(f.theme.text_sizes.body * s * 1.6);
        try label.label(f, .{ .x = x, .y = y, .w = width, .h = h }, "Recent", .{ .role = .heading });
        try label.label(f, .{ .x = x, .y = y + h, .w = width, .h = h }, opts.empty, .{ .role = .caption });
    }
    return out;
}

/// A heading over rows of entries, one Tab stop; the row chosen into
/// `chosen`. Returns the y under it.
fn section(f: *Ui.Frame, id: @import("../core/id.zig").Id, heading: []const u8, entries: []const Entry, x: f32, y0: f32, width: f32, row_h: f32, chosen: *?usize) error{OutOfMemory}!f32 {
    const s = f.scale;
    var y = y0;
    const h = @round(f.theme.text_sizes.body * s * 1.6);
    try label.label(f, .{ .x = x, .y = y, .w = width, .h = h }, heading, .{ .role = .heading });
    y += h;
    const group = f.id(@src(), @backingInt(id) ^ std.hash.Wyhash.hash(0, heading));
    try f.beginFocusGroup(group, .{ .orientation = .vertical, .role = .list, .label = heading });
    defer f.endFocusGroup();
    for (entries, 0..) |e, i| {
        const r: Rect = .{ .x = x, .y = y, .w = width, .h = row_h };
        const rid = f.id(@src(), @backingInt(group) ^ i);
        const in = try f.interact(rid, r, .{ .click = true, .focus = true });
        if (common.activated(f, rid, in)) chosen.* = i;
        const radius = @round(f.theme.radii.md * s);
        try f.draw(.{ .rect = .{ .bounds = r, .color = try common.hoverFill(f, rid, in), .radius = .all(radius) } });
        try f.describe(.{ .id = rid, .role = .list_item, .label = e.name, .bounds = r });
        if (e.detail.len > 0) try f.describeBy(rid, e.detail);
        // Its name over where it is.
        const pad = @round(f.theme.spacing.md * s);
        const line = @round(row_h / 2);
        try label.draw(f, .{ .x = x + pad, .y = y, .w = width - 2 * pad, .h = if (e.detail.len > 0) line else row_h }, e.name, .{});
        if (e.detail.len > 0) try label.draw(f, .{ .x = x + pad, .y = y + line, .w = width - 2 * pad, .h = row_h - line }, e.detail, .{ .role = .caption });
        if (in.focused) try common.focusRing(f, r, radius);
        y += row_h;
    }
    return y;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const actions = [_]Action{ .{ .name = "file.new", .label = "New" }, .{ .name = "file.open", .label = "Open…" } };
const recent = [_]Entry{ .{ .name = "notes.md", .detail = "~/Documents" }, .{ .name = "plan.md", .detail = "~/Work" } };

fn find(f: *const Ui.Frame, role: @import("../core/semantics.zig").Role, name: []const u8) ?@import("../core/semantics.zig").Node {
    for (f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, name)) return n;
    return null;
}

test "#1137: the start screen: its first action focused as it shows, recent files a list a key chooses from, none said so" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const area: Rect = .{ .x = 0, .y = 0, .w = 640, .h = 420 };
    var f = try t.frame(640, 420, 1);
    _ = try startScreen(&f, @src(), area, .{ .title = "Notes", .subtitle = "Write things down", .actions = &actions, .recent = &recent });
    try testing.expect(find(&f, .list_item, "notes.md") != null);
    try testing.expectEqualStrings("~/Documents", find(&f, .list_item, "notes.md").?.description);
    try f.end();
    // Its first action has the focus: Enter presses it.
    t_ui.key(&t.ui, .enter);
    f = try t.frame(640, 420, 1);
    const r = try startScreen(&f, @src(), area, .{ .title = "Notes", .actions = &actions, .recent = &recent });
    try testing.expectEqual(0, r.action.?);
    try f.end();
    // No recent files: said.
    f = try t.frame(640, 420, 1);
    _ = try startScreen(&f, @src(), area, .{ .title = "Notes", .actions = &actions });
    try testing.expect(find(&f, .label, "No recent files") != null);
    try f.end();
}

test "golden: the start screen, dark, light and high contrast; audited" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "start_screen_dark", "start_screen_light", "start_screen_high_contrast" }, 0..) |gname, k| {
        t.ui.theme = themes[k];
        var f = try t.frame(640, 420, 1);
        _ = try startScreen(&f, @src(), .{ .x = 0, .y = 0, .w = 640, .h = 420 }, .{ .title = "Notes", .subtitle = "Write things down", .actions = &actions, .pinned = &.{.{ .name = "Journal", .detail = "~/Journal" }}, .recent = &recent });
        const bm = try t.render(&f);
        defer testing.allocator.free(bm.pixels);
        try @import("../render/golden.zig").expectMatches(bm, gname);
        const audit = @import("../core/audit.zig");
        var found = try audit.audit(testing.allocator, audit.Input.fromFrame(&f, bm));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}
