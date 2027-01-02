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

/// What `startScreen` shows: its title and line, the actions, the pinned
/// places and recent files.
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

/// The start screen in `rect` (pixels, the frame's scale), centred, at
/// most `Options.max_width` wide, scrolling when taller than `rect`:
/// the first enabled action takes the focus as it first shows (Enter
/// starts it); what was chosen by its index in `opts`' lists, a
/// pressed action also fired through `Frame.fire`.
pub fn startScreen(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, opts: Options) error{OutOfMemory}!Result {
    var out: Result = .{};
    const id = f.id(src, opts.key);
    const s = f.scale;
    const gap = @round(f.theme.spacing.md * s);
    const row_h = @round(common.controlHeight(f) * 1.6);
    const bar = @round(8 * s);
    const width = @max(0, @min(rect.w - 2 * gap - bar, @round(opts.max_width * s)));
    const x = rect.x + @round((rect.w - width) / 2);
    const title_h = @round(f.theme.text_sizes.title * s * 1.5);
    const line_h = @round(f.theme.text_sizes.body * s * 1.6);
    const ch = common.controlHeight(f);

    // The actions laid out first: a row, wrapped where it passes the
    // width.
    const places = try f.arena.alloc([2]f32, opts.actions.len);
    var bx: f32 = 0;
    var by: f32 = 0;
    for (opts.actions, places) |a, *pl| {
        const bw = @min(width, (try button.content(f, a.label)).max_width);
        if (bx > 0 and bx + bw > width) {
            bx = 0;
            by += ch + gap;
        }
        pl.* = .{ bx, by };
        bx += bw + gap;
    }
    const actions_h: f32 = if (opts.actions.len > 0) by + ch + 2 * gap else 0;
    const top = @round(f.theme.spacing.xxl * s);
    const sub_h: f32 = if (opts.subtitle.len > 0) line_h else 0;
    const section_h = struct {
        fn h(n: usize, lh: f32, rh: f32) f32 {
            return lh + @as(f32, @floatFromInt(n)) * rh;
        }
    }.h;
    const pinned_h: f32 = if (opts.pinned.len > 0) section_h(opts.pinned.len, line_h, row_h) + gap else 0;
    const recent_h: f32 = if (opts.recent.len > 0) section_h(opts.recent.len, line_h, row_h) else 2 * line_h;
    const content_h = top + title_h + sub_h + gap + actions_h + pinned_h + recent_h + gap;

    // Taller than its room, it scrolls.
    const sid = f.id(@src(), @backingInt(id));
    const sc = f.state(@import("../core/scroll.zig").Scroll, sid) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // a key of its own
    };
    const bounds: @import("../core/scroll.zig").Scroll.Bounds = .{ .hit = rect, .view = rect, .content_w = rect.w, .content_h = content_h, .step = 3 * row_h, .bar = bar };
    try sc.update(f, sid, bounds);
    const regions = if (f.input) |inp| inp.next.items.len else 0;
    try f.beginNode(.{ .id = id, .role = .region, .label = opts.title, .bounds = rect });
    defer f.endNode();
    try sc.begin(f, rect);
    var y = rect.y + top - @as(f32, @floatCast(sc.y));

    try label.label(f, .{ .x = x, .y = y, .w = width, .h = title_h }, opts.title, .{ .role = .title });
    y += title_h;
    if (opts.subtitle.len > 0) {
        try label.label(f, .{ .x = x, .y = y, .w = width, .h = line_h }, opts.subtitle, .{ .role = .caption });
        y += line_h;
    }
    y += gap;

    // The first enabled action focused as it first shows.
    const First = struct { shown: bool = false, revealed: @import("../core/id.zig").Id = .none };
    const first = f.state(First, id) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // a key of its own
    };
    var focus_given = first.shown;
    // Its buttons' ids by its own: two start screens apart.
    const key_base = @backingInt(id);
    for (opts.actions, places, 0..) |a, pl, i| {
        const bw = @min(width, (try button.content(f, a.label)).max_width);
        const b_src = @src();
        if (!focus_given and a.enabled) {
            f.focus(f.id(b_src, key_base ^ i));
            focus_given = true;
        }
        if (try button.button(f, b_src, .{ .x = x + pl[0], .y = y + pl[1], .w = bw, .h = ch }, a.label, .{ .key = key_base ^ i, .kind = if (i == 0) .primary else .normal, .disabled = !a.enabled })) {
            out.action = i;
            try f.fire(a.name);
        }
    }
    first.shown = true;
    y += actions_h;

    if (opts.pinned.len > 0) {
        y = try section(f, id, "Pinned", opts.pinned, x, y, width, row_h, &out.pinned);
        y += gap;
    }
    if (opts.recent.len > 0) {
        _ = try section(f, id, "Recent", opts.recent, x, y, width, row_h, &out.recent);
    } else {
        try label.label(f, .{ .x = x, .y = y, .w = width, .h = line_h }, "Recent", .{ .role = .heading });
        try label.label(f, .{ .x = x, .y = y + line_h, .w = width, .h = line_h }, opts.empty, .{ .role = .caption });
    }
    // A row the focus comes to scrolled into view, before the view's end
    // cuts what's out of it.
    // Only as the focus comes to it: the wheel moves past it after.
    if (f.input) |inp| if (inp.focused != first.revealed) for (inp.next.items[@min(regions, inp.next.items.len)..]) |r| if (r.id == inp.focused) {
        first.revealed = inp.focused;
        const up: f64 = r.rect.y - rect.y;
        const below: f64 = r.rect.y + r.rect.h - (rect.y + rect.h);
        const ny = if (up < 0) sc.y + up else if (below > 0) sc.y + @min(below, up) else sc.y;
        if (ny != sc.y) {
            sc.y = std.math.clamp(ny, 0, @max(0, content_h - rect.h));
            f.redraw = true;
        }
    };
    try sc.end(f);
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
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

/// One start screen (one source place), whatever frame shows it.
fn show(f: *Ui.Frame, area: Rect, opts: Options) !Result {
    return startScreen(f, @src(), area, opts);
}

test "#1137: the start screen: its first action focused as it shows, recent files a list a key chooses from, none said so" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const area: Rect = .{ .x = 0, .y = 0, .w = 640, .h = 420 };
    var f = try t.frame(640, 420, 1);
    _ = try show(&f, area, .{ .title = "Notes", .subtitle = "Write things down", .actions = &actions, .recent = &recent });
    try testing.expect(find(&f, .list_item, "notes.md") != null);
    try testing.expectEqualStrings("~/Documents", find(&f, .list_item, "notes.md").?.description);
    try f.end();
    // Its first action has the focus: Enter presses it.
    t_ui.key(&t.ui, .enter);
    f = try t.frame(640, 420, 1);
    const r = try show(&f, area, .{ .title = "Notes", .actions = &actions, .recent = &recent });
    try testing.expectEqual(0, r.action.?);
    try f.end();
    // No recent files: said.
    f = try t.frame(640, 420, 1);
    _ = try show(&f, area, .{ .title = "Notes", .actions = &actions });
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
