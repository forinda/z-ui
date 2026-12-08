// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A tour of zui's widgets in one window: a sidebar of controls in a
//! tone of its own (a style) (a toolbar of actions, buttons (one
//! destructive, red by a style), a checkbox, a switch, radios, a segmented control, a
//! toggle group, a toggle button with a badge, a slider) beside a panel
//! showing what they set, with a menu bar, a dialog, a context menu, a
//! tooltip, tabs, a popup menu, a progress bar and ring, a spinner, a tree, a text area, a
//! sortable table, an expander and an accordion, and a status bar. Drag the divider, press Tab to walk the focus, switch
//! theme with the switch.
//!
//! `zig build widgets` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");
const Rect = zui.DrawList.Rect;

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

const Size = enum { small, medium, large };

const App = struct {
    sidebar: f32 = 0.4,
    tab: usize = 0,
    wrap: bool = true,
    light: bool = false,
    size: Size = .medium,
    /// The segmented control: how the preview's text is aligned.
    text_align: usize = 0,
    /// The toggle group: bold, italic and underline, each on or off.
    style: [3]bool = .{ false, false, false },
    /// The toggle button with a badge: the inbox shown or not.
    inbox: bool = false,
    volume: f32 = 30,
    /// The Preview tab's Working button: a spinner and an indeterminate
    /// bar while it's on.
    working: bool = false,
    menu_open: bool = false,
    picked: []const u8 = "nothing yet",
    clicks: u32 = 0,
    /// The About dialog (File › About).
    about_open: bool = false,
    /// The Notes tab: its text and the edits to undo, grown with `gpa`.
    gpa: std.mem.Allocator = std.heap.page_allocator,
    notes: std.ArrayList(u8) = .empty,
    history: ?zui.widgets.TextHistory = null,
    /// The Files tab: which folders are open, which entry of `files` is
    /// selected (an entry, not a row: rows move as folders open and close).
    open: [files.len]bool = .{ true, true, false, false, false, false, false },
    file: usize = 0,
    /// The Table tab: the rows selected, how they're sorted, and their
    /// order (indices into the made-up files, sorted when a title is
    /// clicked).
    selection: zui.widgets.Selection = .{},
    sort: ?zui.widgets.Sort = null,
    order: ?[]usize = null,
    /// The Settings tab: the expander, and which accordion section is
    /// open (one at a time).
    advanced: bool = false,
    hidden: bool = false,
    sections: [3]bool = .{ true, false, false },

    pub fn deinit(app: *App) void {
        app.notes.deinit(app.gpa);
        if (app.history) |*h| h.deinit();
        if (app.order) |o| app.gpa.free(o);
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        const w = zui.widgets;
        f.title = "widgets";
        // The theme is the frame's, for every widget built in it. The
        // switch below changes it after it was used: zui builds a frame
        // that took input again before showing it, so it shows at once.
        f.theme = if (app.light) &zui.Theme.light else &zui.Theme.dark;
        const s = f.scale;
        const pad = @round(f.theme.spacing.lg * s);
        const gap = @round(f.theme.spacing.sm * s);
        const h = w.controlHeight(f);
        const status_h = @round(f.theme.text.small * s * 2);
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });

        // The window less its title bar, when zui draws one.
        const c = f.content;
        // A menu bar along the top: each title opens its menu.
        const view = [_]w.MenuItem{ .{ .label = "Light theme", .checked = app.light }, .{ .label = "Wrap text", .checked = app.wrap } };
        const menus = [_]w.Menu{
            .{ .label = "File", .items = &.{.{ .label = "About…" }} },
            .{ .label = "View", .items = &view },
        };
        if (try w.menuBar(f, @src(), .{ .x = c.x, .y = c.y, .w = c.w, .h = h }, &menus, .{ .label = "Menu" })) |choice| switch (choice.menu) {
            0 => app.about_open = true,
            else => if (choice.item == 0) {
                app.light = !app.light;
            } else {
                app.wrap = !app.wrap;
            },
        };
        // A modal dialog: the rest of the window waits until it closes.
        if (try w.beginDialog(f, @src(), &app.about_open, @round(320 * s), @round(160 * s), .{ .title = "About" })) |in| {
            try w.label(f, .{ .x = in.x, .y = in.y, .w = in.w, .h = @max(0, in.h - h - gap) }, "Every widget zui has, in one window.", .{ .wrap = true });
            if (try w.button(f, @src(), .{ .x = in.x + in.w - @round(80 * s), .y = in.y + in.h - h, .w = @round(80 * s), .h = h }, "Close", .{ .kind = .primary })) app.about_open = false;
            try w.endDialog(f);
        }

        // Sidebar and main area, with a divider to drag.
        const panes = try w.split(f, @src(), .{ .x = c.x, .y = c.y + h, .w = c.w, .h = c.h - h - status_h }, .row, &app.sidebar, .{ .min_a = 200, .min_b = 240, .label = "Sidebar" });

        // The sidebar: one control per row.
        // A panel begun holds the widgets built until it ends: a screen
        // reader finds them in it.
        // In its own tone: a style on the panel holds for every widget
        // in it (Catppuccin's crust on dark; on light a paler surface).
        const dark = f.theme.scheme == .dark;
        const tone: zui.Color = if (dark) .hex(0x11111b) else .hex(0xfafafc);
        const side = try w.beginPanel(f, inset(panes[0], pad / 2), .{ .title = "Controls", .style = .{ .colors = .{ .surface = tone } } });
        var y = side.y;
        const row = struct {
            fn next(r: Rect, at: *f32, height: f32, space: f32) Rect {
                defer at.* += height + space;
                return .{ .x = r.x, .y = at.*, .w = r.w, .h = height };
            }
        }.next;
        // A toolbar of actions: what doesn't fit goes into its "…" menu
        // (drag the divider). Checkable actions are toggle buttons.
        const acts = [_]zui.Action{
            .{ .name = "count", .label = "Count", .shortcut = .ctrl(.k) },
            .{ .name = "wrap", .label = "Wrap", .checked = app.wrap },
            .{ .name = "light", .label = "Light", .checked = app.light },
            .{ .name = "about", .label = "About…" },
            .{ .name = "reset", .label = "Reset", .enabled = app.clicks > 0 },
        };
        try w.toolbar(f, @src(), row(side, &y, h, gap), &.{ .{ .action = &acts[0] }, .{ .action = &acts[1] }, .{ .action = &acts[2] }, .separator, .{ .action = &acts[3] }, .{ .action = &acts[4] } }, .{ .label = "Tools" });
        for (try zui.action.dispatch(f, &acts)) |i| switch (i) {
            0 => app.clicks += 1,
            1 => app.wrap = !app.wrap,
            2 => app.light = !app.light,
            3 => app.about_open = true,
            else => app.clicks = 0,
        };
        const half = @round((side.w - gap) / 2);
        const buttons = row(side, &y, h, gap);
        const press: Rect = .{ .x = buttons.x, .y = buttons.y, .w = half, .h = h };
        if (try w.button(f, @src(), press, "Press me", .{})) app.clicks += 1;
        try w.tooltip(f, @src(), press, "Counts the presses", .{});
        // A destructive button: a primary one in red (a style), disabled
        // while there's nothing to clear.
        const red: zui.Color = if (dark) .hex(0xf38ba8) else .hex(0xa00c2c);
        if (try w.button(f, @src(), .{ .x = buttons.x + half + gap, .y = buttons.y, .w = half, .h = h }, "Clear", .{
            .kind = .primary,
            .disabled = app.clicks == 0,
            .style = .{ .colors = .{ .accent = red } },
        })) app.clicks = 0;
        _ = try w.checkbox(f, @src(), row(side, &y, h, gap), "Wrap text", &app.wrap, .{});
        _ = try w.toggle(f, @src(), row(side, &y, h, gap), "Light theme", &app.light, .{});
        // One Tab stop; the arrows choose.
        try f.beginFocusGroup(f.id(@src(), 0), .{ .role = .radio_group, .label = "Size" });
        for ([_]Size{ .small, .medium, .large }, [_][]const u8{ "Small", "Medium", "Large" }, 0..) |size, text, i|
            _ = try w.radio(f, @src(), row(side, &y, h, gap), text, &app.size, size, .{ .key = i });
        f.endFocusGroup();
        // One of n on one bar: a radio group drawn as segments.
        _ = try w.segmented(f, @src(), row(side, &y, h, gap), &.{ "Left", "Center", "Right" }, &app.text_align, .{ .label = "Align" });
        // n of n: a toolbar of toggle buttons, the arrows move, Space toggles.
        _ = try w.toggleGroup(f, @src(), row(side, &y, h, gap), &.{ "Bold", "Italic", "Underline" }, &app.style, .{ .label = "Text style" });
        // A badge built straight after its widget is read with it.
        const inbox = row(side, &y, h, gap);
        _ = try w.toggleButton(f, @src(), inbox, "Inbox", &app.inbox, .{});
        if (app.clicks > 0) _ = try w.badge(f, .{ .x = inbox.x, .y = inbox.y, .w = inbox.w - pad, .h = h }, .{ .count = app.clicks }, .{ .label = "presses", .on_accent = app.inbox });
        _ = try w.slider(f, @src(), row(side, &y, h, gap), "Volume", &app.volume, 0, 100, .{ .step = 1 });
        try w.progress(f, row(side, &y, @round(6 * s), gap), app.volume / 100, .{ .label = "Volume" });
        w.endPanel(f);

        // The main area: tabs over a panel, a menu button opening a popup.
        const main_area = inset(panes[1], pad / 2);
        const strip: Rect = .{ .x = main_area.x, .y = main_area.y, .w = main_area.w, .h = h };
        // The tab shown controls the panel below: a tab panel, by its id.
        const shown_id = f.id(@src(), 0);
        _ = try w.tabs(f, @src(), strip, &.{ "Preview", "About", "Files", "Notes", "Table", "Settings" }, &app.tab, .{ .label = "Views", .panel = shown_id });
        const body = try w.beginPanel(f, .{ .x = main_area.x, .y = strip.y + h + gap, .w = main_area.w, .h = @max(0, main_area.h - h - gap) }, .{ .id = shown_id, .role = .tab_panel });
        const status = switch (app.tab) {
            2 => try tree(app, f, body),
            4 => try table(app, f, body),
            3 => try notes(app, f, body),
            5 => try settings(app, f, body),
            else => try preview(app, f, body, shown_id),
        };
        w.endPanel(f);
        try w.statusBar(f, .{ .x = f.content.x, .y = f.content.y + f.content.h - status_h, .w = f.content.w, .h = status_h }, &.{ "zui widgets", status }, &.{if (app.light) "Light" else "Dark"});
    }
};

/// The Settings tab: an expander, then an accordion of three sections,
/// one open at a time. Returns what the status bar says.
fn settings(app: *App, f: *zui.Ui.Frame, body: Rect) ![]const u8 {
    const w = zui.widgets;
    const h = w.controlHeight(f);
    const gap = @round(f.theme.spacing.md * f.scale);
    const muted: w.LabelOptions = .{ .color = f.theme.colors.text_muted, .wrap = true };
    const e = try w.beginExpander(f, @src(), .{ .x = body.x, .y = body.y, .w = body.w, .h = h }, "Advanced", &app.advanced, .{ .content_height = 2 * 24 });
    if (e.content) |r| _ = try w.checkbox(f, @src(), .{ .x = r.x + 24 * f.scale, .y = r.y, .w = r.w - 24 * f.scale, .h = 24 * f.scale }, "Show hidden files", &app.hidden, .{});
    try w.endExpander(f, e);
    var a = try w.beginAccordion(f, @src(), .{ .x = body.x, .y = body.y + e.height + gap, .w = body.w, .h = 0 }, &app.sections, .{ .single = true });
    const texts = [_][]const u8{ "Every widget is a function.", "Text is shaped by zui's own font engine.", "Down and Up move between these headers." };
    for ([_][]const u8{ "General", "Fonts", "Keys" }, texts) |title, text|
        if (try a.section(title, 32)) |r| try w.label(f, .{ .x = r.x + 24 * f.scale, .y = r.y, .w = @max(0, r.w - 24 * f.scale), .h = r.h }, text, muted);
    _ = try a.end();
    return if (app.advanced) "Advanced shown" else "Advanced hidden";
}

/// The Notes tab: a text area, wrapped lines, undo with Ctrl+Z. Returns
/// what the status bar says.
fn notes(app: *App, f: *zui.Ui.Frame, body: Rect) ![]const u8 {
    if (app.history == null) app.history = .init(app.gpa);
    _ = try zui.widgets.textArea(f, @src(), body, app.gpa, &app.notes, .{ .placeholder = "Write a note", .history = &app.history.? });
    return std.fmt.allocPrint(f.arena, "{d} bytes", .{app.notes.items.len});
}

/// The Preview and About tabs: a menu button opening a popup, text, a
/// context menu. Returns what the status bar says.
fn preview(app: *App, f: *zui.Ui.Frame, body: Rect, panel: zui.Id) ![]const u8 {
    const w = zui.widgets;
    const s = f.scale;
    const h = w.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * s);
    const menu: Rect = .{ .x = body.x, .y = body.y, .w = @round(110 * s), .h = h };
    if (try w.button(f, @src(), menu, "Insert…", .{})) app.menu_open = !app.menu_open;
    // Beside it: the volume as a ring; while Working is on, a spinner and
    // a bar of unknown length, the panel marked busy for screen readers.
    var x = menu.x + menu.w + gap;
    _ = try w.toggleButton(f, @src(), .{ .x = x, .y = body.y, .w = @round(90 * s), .h = h }, "Working", &app.working, .{});
    x += @round(90 * s) + gap;
    try w.progressRing(f, .{ .x = x, .y = body.y, .w = h, .h = h }, app.volume / 100, .{ .label = "Volume" });
    x += h + gap;
    if (app.working) {
        try w.spinner(f, .{ .x = x, .y = body.y, .w = h, .h = h }, .{ .label = "Working", .busy = panel });
        x += h + gap;
        try w.progress(f, .{ .x = x, .y = body.y + @round((h - 6 * s) / 2), .w = @max(0, body.x + body.w - x), .h = @round(6 * s) }, null, .{ .label = "Working", .busy = panel });
    }
    const text_size: f32 = switch (app.size) {
        .small => f.theme.text.small,
        .medium => f.theme.text.body,
        .large => f.theme.text.title,
    };
    const text = if (app.tab == 0)
        try std.fmt.allocPrint(f.arena, "Pressed {d} times. Inserted: {s}. This text wraps at the panel's edge when \"Wrap text\" is checked, and ends in an ellipsis when not.", .{ app.clicks, app.picked })
    else
        "Every widget here is a function: it draws into a rectangle and returns what happened. The app keeps the values they change.";
    const text_y = menu.y + h + gap;
    const text_align: w.Align = switch (app.text_align) {
        0 => .start,
        1 => .center,
        else => .end,
    };
    try w.label(f, .{ .x = body.x, .y = text_y, .w = body.w, .h = @max(0, body.y + body.h - text_y) }, text, .{ .wrap = app.wrap, .size = text_size, .@"align" = text_align });
    // A right click in the panel inserts too.
    const inserts = [_][]const u8{ "A table", "An image", "A link" };
    const context = [_]w.MenuItem{ .{ .label = inserts[0] }, .{ .label = inserts[1] }, .{ .label = inserts[2] } };
    if (try w.contextMenu(f, @src(), body, &context, .{ .label = "Insert" })) |p| app.picked = inserts[p.item];

    // The popup: built last of the main area, drawn above everything.
    // Its size is the outside: the items plus the popup's padding.
    const popup_pad = @round(f.theme.spacing.sm * s);
    if (try w.beginPopup(f, @src(), &app.menu_open, menu, @round(160 * s), 3 * h + 2 * gap + 2 * popup_pad, .{ .label = "Insert" })) |in| {
        for ([_][]const u8{ "A table", "An image", "A link" }, 0..) |item, i| {
            const r: Rect = .{ .x = in.x, .y = in.y + @as(f32, @floatFromInt(i)) * (h + gap), .w = in.w, .h = h };
            if (try w.button(f, @src(), r, item, .{ .key = i })) {
                app.picked = item;
                app.menu_open = false;
            }
        }
        try w.endPopup(f);
    }

    return std.fmt.allocPrint(f.arena, "{d} presses", .{app.clicks});
}

/// The Table tab's rows: made up from their index.
const table_rows = 10_000;
const kinds = [_][]const u8{ "file", "folder", "link" };

fn rowSize(k: usize) usize {
    return (k * 7919) % 100_000;
}

/// The Table tab: ten thousand rows, sorted by a click on a title.
/// Returns what the status bar says.
fn table(app: *App, f: *zui.Ui.Frame, body: Rect) ![]const u8 {
    const w = zui.widgets;
    if (app.order == null) {
        const o = try app.gpa.alloc(usize, table_rows);
        for (o, 0..) |*v, k| v.* = k;
        app.order = o;
    }
    const order = app.order.?;
    const columns = [_]w.Column{
        .{ .label = "Name", .width = .{ .grow = 1 }, .min = 80 },
        .{ .label = "Size", .width = .{ .fixed = 90 } },
        .{ .label = "Kind", .width = .{ .fixed = 80 } },
    };
    var t = try w.beginTable(f, @src(), body, &columns, order.len, &app.selection, &app.sort, .{ .label = "Files" });
    while (try t.next()) |row| {
        const k = order[row.index];
        try w.label(f, try row.cell(0), try std.fmt.allocPrint(f.arena, "file {d}", .{k}), .{});
        try w.label(f, try row.cell(1), try std.fmt.allocPrint(f.arena, "{d} KB", .{rowSize(k)}), .{});
        try w.label(f, try row.cell(2), kinds[k % kinds.len], .{});
    }
    const r = try t.end();
    if (r.sorted) if (app.sort) |s| {
        const By = struct {
            fn less(by: zui.widgets.Sort, a: usize, b: usize) bool {
                const lt = switch (by.column) {
                    1 => rowSize(a) < rowSize(b),
                    2 => a % kinds.len < b % kinds.len or (a % kinds.len == b % kinds.len and a < b),
                    else => a < b,
                };
                const gt = switch (by.column) {
                    1 => rowSize(a) > rowSize(b),
                    2 => a % kinds.len > b % kinds.len or (a % kinds.len == b % kinds.len and a > b),
                    else => a > b,
                };
                return if (by.descending) gt else lt;
            }
        };
        std.sort.pdq(usize, order, s, By.less);
    };
    return std.fmt.allocPrint(f.arena, "{d} selected", .{@max(app.selection.at, app.selection.anchor) - @min(app.selection.at, app.selection.anchor) + 1});
}

/// The Files tab's tree: each entry's depth; a folder holds the deeper
/// entries after it.
const files = [_]struct { name: []const u8, depth: usize }{
    .{ .name = "src", .depth = 0 },
    .{ .name = "ui", .depth = 1 },
    .{ .name = "widgets", .depth = 2 },
    .{ .name = "list.zig", .depth = 3 },
    .{ .name = "editor", .depth = 1 },
    .{ .name = "main.zig", .depth = 2 },
    .{ .name = "build.zig", .depth = 0 },
};

fn isFolder(k: usize) bool {
    return k + 1 < files.len and files[k + 1].depth > files[k].depth;
}

/// The row showing entry `k`: its own, or, inside a closed folder, that
/// folder's (the last row shown before it).
fn rowOf(rows: []const usize, k: usize) usize {
    var at: usize = 0;
    for (rows, 0..) |r, i| if (r <= k) {
        at = i;
    };
    return at;
}

/// The entries shown: those whose folders are all open, in order.
fn shown(app: *const App, out: *[files.len]usize) []usize {
    var n: usize = 0;
    var hidden_below: ?usize = null; // inside a closed folder this deep
    for (files, 0..) |e, k| {
        if (hidden_below) |d| {
            if (e.depth > d) continue;
            hidden_below = null;
        }
        out[n] = k;
        n += 1;
        if (isFolder(k) and !app.open[k]) hidden_below = e.depth;
    }
    return out[0..n];
}

fn tree(app: *App, f: *zui.Ui.Frame, body: Rect) ![]const u8 {
    const w = zui.widgets;
    var buf: [files.len]usize = undefined;
    const rows = shown(app, &buf);
    var sel = rowOf(rows, app.file);
    var l = try w.beginList(f, @src(), body, rows.len, &sel, .{ .label = "Files", .tree = true });
    while (try l.next()) |row| {
        const k = rows[row.index];
        const content = try row.disclosure(files[k].depth, if (!isFolder(k)) .leaf else if (app.open[k]) .open else .closed);
        try w.label(f, content, files[k].name, .{});
    }
    const res = try l.end();
    app.file = rows[sel];
    for ([_]?usize{ res.toggle, res.activated }) |at| if (at) |i| if (isFolder(rows[i])) {
        app.open[rows[i]] = !app.open[rows[i]];
    };
    // Right opens a folder, then steps into it; Left closes it, then
    // steps out to its parent.
    if (res.expand) |i| if (isFolder(rows[i])) {
        if (app.open[rows[i]]) app.file = rows[i + 1] else app.open[rows[i]] = true;
    };
    if (res.collapse) |i| {
        if (isFolder(rows[i]) and app.open[rows[i]]) {
            app.open[rows[i]] = false;
        } else {
            var p = i;
            while (p > 0 and files[rows[p - 1]].depth >= files[rows[i]].depth) p -= 1;
            if (p > 0) app.file = rows[p - 1];
        }
    }
    return files[app.file].name;
}

/// `r` shrunk by `by` on every side.
fn inset(r: zui.DrawList.Rect, by: f32) zui.DrawList.Rect {
    return .{ .x = r.x + by, .y = r.y + by, .w = @max(0, r.w - 2 * by), .h = @max(0, r.h - 2 * by) };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "widgets", null);
    defer window.close();
    // Screen readers (Orca) read the widgets when the accessibility bus is there.
    var a11y = try zui.atspi.Bridge.open(gpa, init.environ_map, "widgets");
    defer if (a11y) |*b| b.deinit();
    ui.accessibility = if (a11y) |*b| b else null;

    var app: App = .{ .gpa = gpa };
    defer app.deinit();
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

fn find(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and (label.len == 0 or std.mem.eql(u8, n.label, label))) return n;
    return null;
}

fn click(w: *zui.headless.Window, r: zui.DrawList.Rect) void {
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
}

test "widgets: every kind is there, and they drive each other" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{};

    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    for ([_]zui.semantics.Role{ .button, .checkbox, .@"switch", .radio, .radio_group, .toolbar, .toggle_button, .slider, .progressbar, .tab_list, .tab, .status, .group }) |role|
        if (find(&ui, role, "") == null) {
            std.debug.print("no {t}\n", .{role});
            return error.Missing;
        };
    try testing.expectEqualStrings("30%", find(&ui, .progressbar, "").?.value);

    // The switch turns the theme light; a radio picks the size.
    const light = find(&ui, .@"switch", "Light theme").?.bounds;
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, light);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(app.light);
    // The theme was set before the switch changed it: the frame shown is
    // light all the same, without another event.
    const bg = zui.Theme.light.colors.background;
    const px = w2.bitmap().pixels[0];
    try testing.expectEqual(@as(u32, 0xff000000) | @as(u32, bg.r) << 16 | @as(u32, bg.g) << 8 | bg.b, px);
    const large = find(&ui, .radio, "Large").?.bounds;
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    click(&w3, large);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqual(Size.large, app.size);

    // A segment aligns the preview; a toggle turns on alone.
    const right = find(&ui, .radio, "Right").?.bounds;
    var w6: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w6.close();
    click(&w6, right);
    try ui.run(testing.io, &w6, &app, App.build);
    try testing.expectEqual(2, app.text_align);
    const italic = find(&ui, .toggle_button, "Italic").?.bounds;
    var w7: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w7.close();
    click(&w7, italic);
    try ui.run(testing.io, &w7, &app, App.build);
    try testing.expectEqual([3]bool{ false, true, false }, app.style);
    try testing.expect(find(&ui, .toggle_button, "Italic").?.state.pressed);

    // The toolbar's Wrap action turns wrapping off; what doesn't fit is
    // in its More menu.
    const wrap = find(&ui, .toggle_button, "Wrap").?;
    try testing.expect(wrap.state.pressed);
    try testing.expect(find(&ui, .button, "More") != null);
    var w8: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w8.close();
    click(&w8, wrap.bounds);
    try ui.run(testing.io, &w8, &app, App.build);
    try testing.expect(!app.wrap);
    try testing.expect(!find(&ui, .toggle_button, "Wrap").?.state.pressed);

    // The menu button opens a popup; choosing an item closes it.
    const menu = find(&ui, .button, "Insert…").?.bounds;
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    click(&w4, menu);
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expect(app.menu_open);
    const item = (find(&ui, .button, "A table") orelse return error.NoMenuItem).bounds;
    var w5: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w5.close();
    click(&w5, item);
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expect(!app.menu_open);
    try testing.expectEqualStrings("A table", app.picked);
}

test "widgets: Working shows a spinner and an indeterminate bar, the panel busy; off, they go" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{};
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("30%", find(&ui, .progressbar, "Volume").?.value);
    try testing.expect(find(&ui, .progressbar, "Working") == null);
    const working = find(&ui, .toggle_button, "Working").?.bounds;
    for (0..2) |k| {
        var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer w2.close();
        click(&w2, working);
        try ui.run(testing.io, &w2, &app, App.build);
        try testing.expectEqual(k == 0, app.working);
        try testing.expectEqual(k == 0, find(&ui, .progressbar, "Working") != null);
        try testing.expectEqual(k == 0, find(&ui, .tab_panel, "").?.state.busy);
    }
}

test "widgets: File › About opens a dialog; Close closes it" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{};
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, find(&ui, .menuitem, "File").?.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    click(&w3, (find(&ui, .menuitem, "About…") orelse return error.NoMenu).bounds);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(app.about_open);
    try testing.expect(find(&ui, .dialog, "About") != null);
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    click(&w4, find(&ui, .button, "Close").?.bounds);
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expect(!app.about_open);
    // Closed in the frame that drew it: the frame shown has no dialog
    // (no dimmed window left until the next event).
    const bg = zui.Theme.dark.colors.background;
    try testing.expectEqual(@as(u32, 0xff000000) | @as(u32, bg.r) << 16 | @as(u32, bg.g) << 8 | bg.b, w4.bitmap().pixels[0]);
}

test "widgets: the Notes tab is a text area; typing and Ctrl+Z" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{ .tab = 3, .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const area = (find(&ui, .text_input, "Write a note") orelse return error.NoTextArea).bounds;
    try testing.expect(find(&ui, .text_input, "Write a note").?.state.multiline);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, area);
    w2.inject(.{ .text = .init("first") });
    w2.inject(.{ .key = .{ .key = .enter, .code = 0, .pressed = true } });
    w2.inject(.{ .text = .init("second") });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqualStrings("first\nsecond", app.notes.items);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    w3.inject(.{ .key = .{ .key = .z, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqualStrings("first\n", app.notes.items);
}

test "widgets: the Settings tab: an expander opens, the accordion keeps one section open" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{ .tab = 5 };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const advanced = find(&ui, .button, "Advanced").?;
    try testing.expect(advanced.state.expandable and !advanced.state.expanded);
    try testing.expect(find(&ui, .checkbox, "Show hidden files") == null); // closed: not built
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, advanced.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(app.advanced);
    try testing.expect(find(&ui, .checkbox, "Show hidden files") != null);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    click(&w3, find(&ui, .button, "Keys").?.bounds);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqual([3]bool{ false, false, true }, app.sections);
}

test "widgets: the popup's items fit inside it, at any scale" {
    const gpa = testing.allocator;
    for ([_]f32{ 1, 2 }) |scale| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        var sans = try zui.Font.parse(zui.fonts.sans);
        var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
        ui.faces = &faces;
        var app: App = .{ .menu_open = true };
        var w: zui.headless.Window = try .open(gpa, 720, 480, scale);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        const menu = find(&ui, .group, "Insert") orelse return error.NoPopup;
        const anchor = find(&ui, .button, "Insert…").?.bounds;
        try testing.expect(menu.bounds.w >= anchor.w);
        for ([_][]const u8{ "A table", "An image", "A link" }) |item| {
            const b = find(&ui, .button, item).?.bounds;
            try testing.expect(b.y >= menu.bounds.y and b.y + b.h <= menu.bounds.y + menu.bounds.h);
        }
    }
}

test "widgets: the Files tab is a tree; clicks and keys open and close folders" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{ .tab = 2 };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    // src and ui open, widgets closed: src, ui, widgets, editor, build.zig.
    var items: usize = 0;
    for (ui.semantics) |n| items += @intFromBool(n.role == .treeitem);
    try testing.expectEqual(5, items);
    // "widgets" (row 2): a click selects it, Enter opens it.
    const label = find(&ui, .label, "widgets").?.bounds;
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, label);
    w2.inject(.{ .key = .{ .key = .enter, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(2, app.file);
    try testing.expect(app.open[2]);
    try testing.expect(find(&ui, .label, "list.zig") != null);
    // Left on it closes it again.
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    w3.inject(.{ .key = .{ .key = .left, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(!app.open[2]);
    // Left again, on a closed folder: up to its parent, "ui".
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    w4.inject(.{ .key = .{ .key = .left, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expectEqual(1, app.file);
    // Right on an open folder: into its first child.
    var w5: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w5.close();
    w5.inject(.{ .key = .{ .key = .right, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expectEqual(2, app.file);
    // Enter opens "widgets" and Down, in the same frame, selects the row
    // after it then: "editor", which stays selected as rows move under it.
    var w6: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w6.close();
    w6.inject(.{ .key = .{ .key = .enter, .code = 0, .pressed = true } });
    w6.inject(.{ .key = .{ .key = .down, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w6, &app, App.build);
    try testing.expect(app.open[2]);
    try testing.expectEqualStrings("editor", files[app.file].name);
    try testing.expect(find(&ui, .label, "editor") != null);
}

test "widgets: the Table tab: a grid; a click on Size sorts the rows by it" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{ .tab = 4, .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(find(&ui, .grid, "Files") != null);
    try testing.expect(find(&ui, .label, "file 0") != null);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, find(&ui, .columnheader, "Size").?.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqualStrings("ascending", find(&ui, .columnheader, "Size").?.value);
    try testing.expect(find(&ui, .label, "0 KB") != null); // file 0, the smallest
    try testing.expect(find(&ui, .label, "file 1") == null); // 7919 KB, far down now
}

test "widgets: groups hold their widgets; the tab shown controls its panel" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{};
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const nodes = ui.semantics;
    // The Controls panel: the buttons, checkbox, switch, radios, slider
    // and progress bar are its children.
    const controls = for (nodes, 0..) |n, i| {
        if (n.role == .group and std.mem.eql(u8, n.label, "Controls")) break i;
    } else return error.NoControls;
    for ([_]zui.semantics.Role{ .button, .checkbox, .@"switch", .radio_group, .toolbar, .slider, .progressbar }) |role| {
        const n = find(&ui, role, if (role == .button) "Press me" else "").?;
        try testing.expectEqual(@as(?u32, @intCast(controls)), n.parent);
    }
    // The radios are in their group.
    const group = for (nodes, 0..) |n, i| {
        if (n.role == .radio_group) break i;
    } else return error.NoGroup;
    try testing.expectEqual(@as(?u32, @intCast(group)), find(&ui, .radio, "").?.parent);
    // The tab shown controls the tab panel, which holds the view.
    const tab = for (nodes) |n| {
        if (n.role == .tab and n.state.selected) break n;
    } else return error.NoTab;
    const panel = for (nodes, 0..) |n, i| {
        if (n.role == .tab_panel) break i;
    } else return error.NoPanel;
    try testing.expect(tab.controls != .none);
    try testing.expectEqual(nodes[panel].id, tab.controls);
    const text = for (nodes) |n| {
        if (n.role == .label and std.mem.startsWith(u8, n.label, "Pressed")) break n;
    } else return error.NoText;
    try testing.expectEqual(@as(?u32, @intCast(panel)), text.parent);
}

test "widgets: Clear, a destructive button, is red and disabled until there are presses, then zeroes them; the sidebar has a tone of its own" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{ .clicks = 2 };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const clear = find(&ui, .button, "Clear") orelse return error.NoClear;
    try testing.expect(!clear.state.disabled);
    // Its middle is red (more red than green or blue, as no other
    // control is).
    const px = w.bitmap().pixels[@as(usize, @intFromFloat(clear.bounds.y + 3)) * 720 + @as(usize, @intFromFloat(clear.bounds.x + 6))];
    const r: u8 = @truncate(px >> 16);
    const g: u8 = @truncate(px >> 8);
    try testing.expect(r > g + 60);
    // The sidebar isn't the theme's surface.
    const side = for (ui.semantics) |n| {
        if (n.role == .group and std.mem.eql(u8, n.label, "Controls")) break n.bounds;
    } else return error.NoControls;
    const edge = w.bitmap().pixels[@as(usize, @intFromFloat(side.y + side.h - 4)) * 720 + @as(usize, @intFromFloat(side.x + 4))];
    const s = zui.Theme.dark.colors.surface;
    try testing.expect(edge != (@as(u32, 0xff000000) | @as(u32, s.r) << 16 | @as(u32, s.g) << 8 | s.b));
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, clear.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(0, app.clicks);
    try testing.expect(find(&ui, .button, "Clear").?.state.disabled);
}
