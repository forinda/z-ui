// SPDX-License-Identifier: MIT

//! Shortcuts dialog: an app's keys in one place, made from its actions.
//!
//!     _ = try zui.widgets.shortcutsDialog(f, @src(), &app.keys_open, gpa, &app.keys_query, &.{
//!         .{ .title = "Files", .actions = &app.file_actions },
//!         .{ .title = "Editing", .actions = &app.edit_actions },
//!     }, .{});
//!
//! As libadwaita's `AdwShortcutsDialog` (GTK's `GtkShortcutsWindow`
//! before it): a modal dialog listing the actions that have a shortcut,
//! by the caller's sections, each row its title and the keys as caps
//! (`shortcut_label.zig`); disabled actions and those without keys left
//! out. A search field at the top filters them by title (fuzzy,
//! `Frame.rank`), the matches then listed best first, without sections.
//! A list taller than the dialog scrolls. Escape clears the search, then
//! closes it. Ctrl+? is the conventional key to open it; binding it is
//! the app's.
//!
//! Spec: https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.ShortcutsDialog.html

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const action = @import("../core/action.zig");
const Action = action.Action;
const Shortcut = action.Shortcut;
const Scroll = @import("../core/scroll.zig").Scroll;
const common = @import("common.zig");
const dialog = @import("dialog.zig");
const label = @import("label.zig");
const search_field = @import("search_field.zig");
const shortcut_label = @import("shortcut_label.zig");

/// A group of actions under a title.
pub const Section = struct {
    title: []const u8,
    actions: []const Action,
};

pub const Options = struct {
    /// Tells apart dialogs built by the same call (in a loop).
    key: u64 = 0,
    /// Its title.
    title: []const u8 = "Keyboard Shortcuts",
};

/// A row: an action of a section.
const Entry = struct { section: usize, action: *const Action };

/// The entries' titles for `Frame.rank`.
const Titles = struct {
    entries: []const Entry,

    pub fn label(t: Titles, k: usize) ?[]const u8 {
        return t.entries[k].action.label;
    }
};

const State = struct {
    was_open: bool = false,
    /// The list's height last frame (pixels): how far it scrolls.
    content_h: f32 = 0,
};

/// The dialog's size, logical pixels (within the window).
const dialog_w = 480;
const dialog_h = 560;

/// While `open.*`, the shortcuts of `sections` in a modal dialog; the
/// search text in `query` (`gpa` its allocator), cleared as it opens.
/// Escape (with the search empty) closes it (`open` false).
pub fn shortcutsDialog(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, open: *bool, gpa: std.mem.Allocator, query: *std.ArrayList(u8), sections: []const Section, opts: Options) !void {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    if (open.* and !st.was_open) {
        query.clearRetainingCapacity();
        st.* = .{};
    }
    try f.pushId(id);
    defer f.popId();
    const s = f.scale;
    // Open after the dialog had its say (Escape): opened again, it starts
    // anew.
    defer st.was_open = open.*;
    // Within the window, a margin around it.
    const margin = 2 * @round(f.theme.spacing.xl * s);
    const dw = @round(@min(dialog_w * s, @max(0, f.width - margin)));
    const dh = @round(@min(dialog_h * s, @max(0, f.height - margin)));
    const dlg = try dialog.beginDialog(f, @src(), open, dw, dh, .{ .title = opts.title }) orelse return;
    const in = dlg.rect;
    const row_h = common.controlHeight(f);
    const gap = @round(f.theme.spacing.md * s);

    // The search field; Escape in it clears it, then goes to the dialog.
    _ = try search_field.searchField(f, @src(), .{ .x = in.x, .y = in.y, .w = in.w, .h = row_h }, gpa, query, .{ .placeholder = "Search Shortcuts", .delay_ms = 0 });

    // The actions with keys, enabled; with a search, those it matches.
    var entries: std.ArrayList(Entry) = .empty;
    for (sections, 0..) |sec, k| for (sec.actions) |*a| if (a.enabled and a.shortcut != null) {
        try entries.append(f.arena, .{ .section = k, .action = a });
    };
    const searching = query.items.len > 0;
    const shown: []const usize = if (searching) try f.rank(id, query.items, entries.items.len, Titles{ .entries = entries.items }) else blk: {
        const all = try f.arena.alloc(usize, entries.items.len);
        for (all, 0..) |*x, k| x.* = k;
        break :blk all;
    };

    // The list, scrolled.
    const view: Rect = .{ .x = in.x, .y = in.y + row_h + gap, .w = in.w, .h = @max(0, in.h - row_h - gap) };
    const sid: Id = .of(id, @src(), 0);
    const sc = try f.state(Scroll, sid);
    const bar = @round(8 * s);
    const bounds: Scroll.Bounds = .{ .hit = view, .view = view, .content_w = view.w, .content_h = st.content_h, .step = row_h, .bar = bar };
    try sc.update(f, sid, bounds);
    try sc.begin(f, view);
    const x = view.x;
    const w = @max(0, view.w - bar);
    var y = view.y - @as(f32, @floatCast(sc.y));
    if (shown.len == 0) {
        const r: Rect = .{ .x = x, .y = y, .w = w, .h = row_h };
        try f.describe(.{ .id = .none, .role = .status, .label = "No Shortcuts Found", .bounds = r });
        try label.draw(f, r, "No Shortcuts Found", .{ .@"align" = .center, .color = f.theme.colors.text_muted });
        y += row_h;
    }
    var section: ?usize = null;
    var list_open = false;
    for (shown) |k| {
        const e = entries.items[k];
        // A list per section; one list of matches while searching.
        if (!list_open or (!searching and section != e.section)) {
            if (list_open) {
                f.endNode();
                y += gap;
            }
            const title = if (searching) "Results" else sections[e.section].title;
            if (!searching) {
                try label.draw(f, .{ .x = x, .y = y, .w = w, .h = row_h }, title, .{ .size = f.theme.text_sizes.caption, .color = f.theme.colors.text_muted });
                y += row_h;
            }
            try f.beginNode(.{ .id = .none, .role = .list, .label = title, .bounds = .{ .x = x, .y = y, .w = w, .h = row_h } });
            list_open = true;
            section = e.section;
        }
        const r: Rect = .{ .x = x, .y = y, .w = w, .h = row_h };
        try f.beginNode(.{ .id = .none, .role = .list_item, .label = e.action.label, .bounds = r });
        const keys = &[_]Shortcut{e.action.shortcut.?};
        const kw = (try shortcut_label.content(f, keys)).min_width;
        try label.draw(f, .{ .x = x, .y = y, .w = @max(0, w - kw - gap), .h = row_h }, e.action.label, .{});
        try shortcut_label.shortcutLabel(f, .{ .x = x + w - kw, .y = y, .w = kw, .h = row_h }, keys, .{});
        f.endNode();
        y += row_h;
    }
    if (list_open) f.endNode();
    try sc.end(f);
    st.content_h = y + @as(f32, @floatCast(sc.y)) - view.y;
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
    try dlg.end();
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Node = @import("../core/semantics.zig").Node;
const Role = @import("../core/semantics.zig").Role;
const Theme = @import("../core/theme.zig").Theme;

const files = [_]Action{
    .{ .name = "open", .label = "Open", .shortcut = .ctrl(.o) },
    .{ .name = "save", .label = "Save", .shortcut = .ctrl(.s) },
    .{ .name = "save-as", .label = "Save As", .shortcut = .{ .key = .s, .mods = .{ .ctrl = true, .shift = true } } },
    .{ .name = "print", .label = "Print", .shortcut = .ctrl(.p), .enabled = false },
    .{ .name = "revert", .label = "Revert" }, // no keys
};
const editing = [_]Action{
    .{ .name = "undo", .label = "Undo", .shortcut = .ctrl(.z) },
    .{ .name = "find", .label = "Find", .shortcut = .ctrl(.f) },
};
const demo = [_]Section{ .{ .title = "Files", .actions = &files }, .{ .title = "Editing", .actions = &editing } };

const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    open: bool = true,
    query: std.ArrayList(u8) = .empty,
    sections: []const Section = &demo,
    h: f32 = 600,

    fn deinit(s: *Scene) void {
        s.query.deinit(testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(600, s.h, 1);
        try shortcutsDialog(&s.f, @src(), &s.open, testing.allocator, &s.query, s.sections, .{});
        try s.f.end();
    }

    fn node(s: *const Scene, role: Role, name: []const u8) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, name)) return n;
        return null;
    }

    /// The rows' titles, in order.
    fn rows(s: *const Scene, buf: [][]const u8) [][]const u8 {
        var k: usize = 0;
        for (s.f.semantics.nodes.items) |n| if (n.role == .list_item) {
            buf[k] = n.label;
            k += 1;
        };
        return buf[0..k];
    }
};

test "#682: built from the actions: a list per section, a row per action with keys, enabled" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.dialog, "Keyboard Shortcuts") != null);
    try testing.expect(s.node(.list, "Files") != null);
    try testing.expect(s.node(.list, "Editing") != null);
    var buf: [8][]const u8 = undefined;
    const r = s.rows(&buf);
    try testing.expectEqual(5, r.len); // not Print (disabled), not Revert (no keys)
    try testing.expectEqualStrings("Open", r[0]);
    try testing.expectEqualStrings("Save As", r[2]);
    try testing.expectEqualStrings("Undo", r[3]);
    // A row holds its keys as a label.
    try testing.expect(s.node(.label, "Control+Shift+S") != null);
    // The search field has the focus.
    try testing.expect(s.node(.search_input, "Search Shortcuts").?.state.focused);
}

test "#682: typing filters by title, best first, without sections" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    try s.frame();
    t_ui.typeText(&s.t.ui, "sa");
    try s.frame();
    try s.frame();
    var buf: [8][]const u8 = undefined;
    const r = s.rows(&buf);
    try testing.expectEqual(2, r.len);
    try testing.expectEqualStrings("Save", r[0]);
    try testing.expectEqualStrings("Save As", r[1]);
    try testing.expectEqual(null, s.node(.list, "Files"));
    // Matches from several sections: one list of them all.
    t_ui.key(&s.t.ui, .backspace);
    t_ui.key(&s.t.ui, .backspace);
    t_ui.typeText(&s.t.ui, "o");
    try s.frame();
    try s.frame();
    try testing.expect(s.rows(&buf).len >= 2); // Open, Undo
    var lists: usize = 0;
    for (s.f.semantics.nodes.items) |n| lists += @intFromBool(n.role == .list);
    try testing.expectEqual(1, lists);
    try testing.expect(s.node(.list, "Results") != null);
    // Nothing matches: says so.
    t_ui.typeText(&s.t.ui, "qq");
    try s.frame();
    try s.frame();
    try testing.expectEqual(0, s.rows(&buf).len);
    try testing.expect(s.node(.status, "No Shortcuts Found") != null);
}

test "#682: Escape clears the search, then closes the dialog" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    try s.frame();
    t_ui.typeText(&s.t.ui, "und");
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(s.open);
    try testing.expectEqualStrings("", s.query.items);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(!s.open);
    // Opened again, the search starts empty.
    try s.query.appendSlice(testing.allocator, "left over");
    s.open = true;
    try s.frame();
    try testing.expectEqualStrings("", s.query.items);
}

test "#682: a list taller than the dialog scrolls" {
    var s: Scene = .{ .h = 240 };
    try s.t.init();
    defer s.deinit();
    var many: [40]Action = undefined;
    var names: [40][8]u8 = undefined;
    for (&many, &names, 0..) |*a, *n, k| a.* = .{ .name = "a", .label = try std.fmt.bufPrint(n, "Item {d}", .{k}), .shortcut = .ctrl(.a) };
    const secs = [_]Section{.{ .title = "Many", .actions = &many }};
    s.sections = &secs;
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.scrollbar, "vertical") != null);
    const before = s.node(.list_item, "Item 0").?.bounds.y;
    const d = s.node(.dialog, "Keyboard Shortcuts").?.bounds;
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = d.x + d.w / 2, .y = d.y + d.h - 20 } });
    s.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_y = 3, .source = .wheel } });
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.list_item, "Item 0").?.bounds.y < before);
}

test "golden: the shortcuts dialog, dark and light" {
    const themes = [_]Theme{ Theme.dark, Theme.light };
    inline for (.{ "shortcuts_dialog_dark", "shortcuts_dialog_light" }, 0..) |name, k| {
        var t: t_ui.TestUi = undefined;
        try t.init();
        defer t.deinit();
        t.ui.theme = themes[k];
        var open = true;
        var q: std.ArrayList(u8) = .empty;
        defer q.deinit(testing.allocator);
        for (0..2) |frame| {
            var f = try t.frame(520, 420, 1);
            try shortcutsDialog(&f, @src(), &open, testing.allocator, &q, &demo, .{});
            if (frame == 0) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}
