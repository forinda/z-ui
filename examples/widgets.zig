// SPDX-License-Identifier: MIT

//! A tour of zui's widgets in one window: a sidebar of controls in a
//! tone of its own (a style) (a toolbar of actions, buttons (one
//! destructive, red by a style), a checkbox, a switch, radios, a segmented control, a color button, a
//! toggle group, a toggle button with a badge, a slider) beside a panel
//! showing what they set, with a menu bar, a dialog, a context menu, a
//! tooltip, tabs, document tabs that close and move, a popup menu, a progress bar and ring, a spinner, a tree, a text area, code with colored spans, a gutter (line numbers, a breakpoint, change bars, fold chevrons) and a find bar (Ctrl+F, Ctrl+H), a
//! sortable table, preference rows (a switch row, a combo row, an expander row), an about dialog, an info bar (change a setting), and a status bar. Drag the divider, press Tab to walk the focus, switch
//! theme with the switch.
//!
//! Laid out with `zui.layout`, a layout a region: a container widget
//! (the split, a panel, the dialog, the popup) gives the rect inside it
//! once it's drawn, so what goes in it is laid out after.
//!
//! `zig build widgets` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");
const Rect = zui.DrawList.Rect;

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

const Size = enum { small, medium, large };

/// The app's state; `build` draws a frame from it. Public so zui's
/// benchmarks (tools/bench) build its frames.
pub const App = struct {
    sidebar: f32 = 0.4,
    tab: usize = 0,
    wrap: bool = true,
    light: bool = false,
    /// View › Menu Bar off (#1043): the bar hidden until F10, Alt or
    /// Alt+letter shows it for a moment.
    menu_hidden: bool = false,
    /// Settings › Count shortcut (#1044): recorded by a shortcut field,
    /// the Count action's from then on.
    count_keys: zui.widgets.ShortcutChord = .of(.ctrl(.k)),
    size: Size = .medium,
    /// The segmented control: how the preview's text is aligned.
    text_align: usize = 0,
    /// The toggle group: bold, italic and underline, each on or off.
    style: [3]bool = .{ false, false, false },
    /// The toggle button with a badge: the inbox shown or not.
    inbox: bool = false,
    volume: f32 = 30,
    /// The color button: a color picked in a popup, with its opacity.
    ink: zui.Color = .hex(0x3584e4),
    /// What the view shown says, for the status bar (this frame's).
    status_text: []const u8 = "",
    due: ?zui.time.PlainDate = .{ .year = 2026, .month = 12, .day = 18 },
    at: zui.time.PlainTime = .{ .hour = 9, .minute = 30 },
    /// When the window first drew: the Settings tab's "Opened" time label.
    opened: ?zui.time.Instant = null,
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
    /// The Code tab's text, read only.
    code: std.ArrayList(u8) = .empty,
    /// The Code tab's breakpoint: a line, toggled by a click in the
    /// gutter's margin or on it.
    breakpoint: ?usize = 2,
    /// A line number clicked: the line to select in the next build.
    select_line: ?usize = null,
    /// The Code tab's folded blocks, by header line (a bit each): the
    /// second function's starts folded.
    folded: u64 = 1 << 5,
    /// The Code tab's find bar (Ctrl+F; Ctrl+H with the replace row) and
    /// the match it's at.
    find_bar: zui.widgets.Find = .{},
    match: usize = 0,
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
    /// The Preferences dialog (File › Preferences, Ctrl+,): open, its
    /// page and search.
    prefs_open: bool = false,
    /// File › Open Image…'s dialog (#883), until it answers; the
    /// picture it opened, shown in a dialog of its own.
    open_dialog: ?u32 = null,
    image_open: bool = false,
    /// File › Print… (Ctrl+P): the print dialog until it answers, then
    /// the job until it's done (#812). File › Export as PDF…
    /// (Ctrl+Shift+E): the save dialog until it answers (#813). Both
    /// put the Code tab's text on pages (`codePages`).
    print_dialog: ?u32 = null,
    print_job: ?u32 = null,
    export_dialog: ?u32 = null,
    /// What printing and exporting say: unavailable, failed, saved.
    toasts: zui.widgets.Toasts = .{},
    prefs: zui.widgets.Preferences = .{},
    /// Its Files page: the expander row and its switch row, and the
    /// Network sub-page's switch.
    advanced: bool = false,
    hidden: bool = false,
    proxy: bool = false,
    /// A setting changed: the Files page's info bar asks to restart.
    restart: bool = false,
    /// The Preview's document tabs, in their order: closed by their x,
    /// a middle click or Ctrl+W, dragged to new places.
    docs: [6][]const u8 = .{ "README.md", "main.zig", "build.zig", "Ui.zig", "CHANGELOG.md", "LICENSE" },
    doc_count: usize = 6,
    doc: usize = 0,

    /// Frees what the app holds.
    pub fn deinit(app: *App) void {
        app.notes.deinit(app.gpa);
        app.code.deinit(app.gpa);
        app.find_bar.deinit(app.gpa);
        app.prefs.deinit(app.gpa);
        if (app.history) |*h| h.deinit();
        if (app.order) |o| app.gpa.free(o);
    }

    const Ui = zui.builder.Ui(App);
    pub const Msg = union(enum) { action: []const u8, press, clear, help, website };

    pub fn update(app: *App, f: *zui.Ui.Frame, msg: Msg) void {
        switch (msg) {
            .action => |name| {
                const is = struct {
                    fn is(a: []const u8, b: []const u8) bool {
                        return std.mem.eql(u8, a, b);
                    }
                }.is;
                if (is(name, "count")) app.clicks += 1;
                if (is(name, "wrap")) app.wrap = !app.wrap;
                if (is(name, "light")) app.light = !app.light;
                if (is(name, "menu_bar")) app.menu_hidden = !app.menu_hidden;
                if (is(name, "about")) app.about_open = true;
                if (is(name, "reset")) app.clicks = 0;
                if (is(name, "zoom_in")) f.setZoom(@round(f.zoom * 10 + 1) / 10);
                if (is(name, "zoom_out")) f.setZoom(@round(f.zoom * 10 - 1) / 10);
                if (is(name, "zoom_reset")) f.setZoom(1);
                if (is(name, "preferences")) app.prefs_open = true;
                // The file chosen becomes the asset "opened" (#883).
                // Each of these three asks once at a time: their actions
                // are disabled meanwhile, but two presses in one frame
                // are both heard before the frame built after them.
                if (is(name, "open_image") and app.open_dialog == null) app.open_dialog = f.openMedia("opened", .{ .title = "Open Image" }) catch |e| blk: {
                    std.log.info("no file dialog: {t}", .{e});
                    break :blk null;
                };
                if (is(name, "print") and app.print_dialog == null and app.print_job == null) app.print_dialog = f.print(.{ .title = "Print Code" }) catch |e| blk: {
                    std.log.info("no print dialog: {t}", .{e});
                    _ = app.toasts.show("Printing isn't available", .{});
                    break :blk null;
                };
                if (is(name, "export_pdf") and app.export_dialog == null) app.export_dialog = f.exportPdf(.{ .title = "Export as PDF", .current_name = "code.pdf" }) catch |e| blk: {
                    std.log.info("no file dialog: {t}", .{e});
                    _ = app.toasts.show("Exporting isn't available", .{});
                    break :blk null;
                };
            },
            .press => app.clicks += 1,
            .clear => app.clicks = 0,
            .help => app.about_open = true,
            .website => _ = f.openUri(website) catch |e| std.log.info("can't open the link: {t}", .{e}),
        }
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "widgets";
        // When the window first drew, for the Settings tab's "Opened".
        if (app.opened == null) app.opened = f.now();
        // File › Open Image…'s answer: its file is the asset "opened".
        for (f.chosen) |c| if (c.id == app.open_dialog) {
            app.open_dialog = null;
            app.image_open = c.result == .chosen;
        };
        try printAndExport(app, f);
        // The theme is the frame's, for every widget built in it. The
        // switch changes it after it was used: zui builds a frame that
        // took input again before showing it, so it shows at once.
        f.theme = if (app.light) &zui.Theme.light else &zui.Theme.dark;
        // Preferences: a modal dialog over the window, on widget
        // functions (its sub-page, the builder's dialog doesn't build).
        try preferences(app, f);
        try zui.builder.render(f, app, screen);
    }

    /// The window: a menu bar, the panes (the controls beside the
    /// views), a status bar.
    fn screen(app: *const App, ui: *Ui) void {
        const f = ui.f;
        // Zoom (Ctrl+Plus, Ctrl+Minus, Ctrl+0): the window's content
        // built at a bigger scale, sharp; the keypad's and Ctrl+Shift+=
        // (a plus on most layouts) too. Preferences: File › Preferences
        // or Ctrl+,. Every action the toolbar, the menus and the
        // shortcuts fire reaches `update` by name.
        const acts = f.arena.dupe(zui.Action, &.{
            .{ .name = "count", .label = "Count", .shortcut = if (app.count_keys.len == 1) app.count_keys.keys[0] else null },
            .{ .name = "wrap", .label = "Wrap", .checked = app.wrap },
            .{ .name = "light", .label = "Light", .checked = app.light },
            .{ .name = "about", .label = "About…" },
            .{ .name = "reset", .label = "Reset", .enabled = app.clicks > 0 },
            .{ .name = "zoom_in", .label = "Zoom In", .shortcut = .ctrl(.equal), .enabled = f.zoom < zui.Ui.max_zoom },
            .{ .name = "zoom_out", .label = "Zoom Out", .shortcut = .ctrl(.minus), .enabled = f.zoom > zui.Ui.min_zoom },
            .{ .name = "zoom_reset", .label = "Reset Zoom", .shortcut = .ctrl(.@"0"), .enabled = f.zoom != 1 },
            .{ .name = "zoom_in", .label = "Zoom In", .shortcut = .ctrl(.kp_add) },
            .{ .name = "zoom_out", .label = "Zoom Out", .shortcut = .ctrl(.kp_subtract) },
            .{ .name = "zoom_in", .label = "Zoom In", .shortcut = .{ .key = .equal, .mods = .{ .ctrl = true, .shift = true } } },
            .{ .name = "preferences", .label = "Preferences…", .shortcut = .ctrl(.comma) },
            .{ .name = "open_image", .label = "Open Image…", .shortcut = .ctrl(.o), .enabled = app.open_dialog == null },
            .{ .name = "print", .label = "Print…", .shortcut = .ctrl(.p), .enabled = app.print_dialog == null and app.print_job == null },
            .{ .name = "export_pdf", .label = "Export as PDF…", .shortcut = .{ .key = .e, .mods = .{ .ctrl = true, .shift = true } }, .enabled = app.export_dialog == null },
            .{ .name = "menu_bar", .label = "Menu Bar", .checked = !app.menu_hidden },
            // The menus' own words for the toolbar's actions: not heard
            // apart (`acts[..16]` is), fired by the same names.
            .{ .name = "light", .label = "Light theme", .checked = app.light },
            .{ .name = "wrap", .label = "Wrap text", .checked = app.wrap },
        }) catch return;
        ui.actions(acts[0..16]);
        const dark = f.theme.scheme == .dark;
        // In its own tone: a style on the panel holds for every widget
        // in it (Catppuccin's crust on dark; on light a paler surface).
        const tone: zui.Color = if (dark) .hex(0x11111b) else .hex(0xfafafc);
        // A destructive button: a primary one in red (a style), drawn as
        // an outline, disabled while there's nothing to clear.
        const red: zui.Color = if (dark) .hex(0xf38ba8) else .hex(0xa00c2c);
        const h = zui.widgets.controlHeight(f) / f.scale;
        const row_h: zui.layout.Size = .fixed(h);
        _ = ui.root().mount(.{
            ui.menuBar(&.{
                .{ .label = "File", .items = &.{ .{ .action = &acts[12] }, .{ .action = &acts[13] }, .{ .action = &acts[14] }, .{ .separator = true }, .{ .action = &acts[11] }, .{ .action = &acts[3] } } },
                .{ .label = "View", .items = &.{ .{ .action = &acts[16] }, .{ .action = &acts[17] }, .{ .action = &acts[15] }, .{ .separator = true }, .{ .action = &acts[5] }, .{ .action = &acts[6] }, .{ .action = &acts[7] } } },
            }).set(.label, "Menu").set(.hidden, app.menu_hidden).set(.width, .grow).set(.height, row_h),
            // Sidebar and main area, with a divider to drag. The panes
            // may shrink past what they hold, so the status bar stays in
            // the window.
            ui.split(.sidebar).set(.min_a, 200).set(.min_b, 240).set(.label, "Sidebar").set(.width, .grow).set(.height, shrinks).mount(.{
                ui.column().set(.width, .grow).set(.height, .grow).set(.padding, .all(.px(f.theme.spacing.lg / 2))).mount(.{
                    // A panel holds the widgets built in it: a screen
                    // reader finds them there.
                    ui.panel("Controls").set(.style, .{ .colors = .{ .surface = tone } }).set(.gap, .sm).set(.width, .grow).set(.height, .grow).mount(.{
                        // A toolbar of actions: what doesn't fit goes into
                        // its "…" menu (drag the divider). Checkable
                        // actions are toggle buttons.
                        ui.toolbar(&.{ .{ .action = &acts[0] }, .{ .action = &acts[1] }, .{ .action = &acts[2] }, .separator, .{ .action = &acts[3] }, .{ .action = &acts[4] } })
                            .set(.label, "Tools").set(.width, .grow).set(.height, row_h),
                        ui.row().set(.width, .grow).set(.gap, .sm).mount(.{
                            ui.button("Press me").set(.width, .grow).set(.height, row_h).set(.tooltip, "Counts the presses").on(.click, .press),
                            ui.button("Clear").set(.kind, .primary).set(.variant, .outline).set(.disabled, app.clicks == 0)
                                .set(.style, .{ .colors = .{ .accent = red } }).set(.width, .grow).set(.height, row_h).on(.click, .clear),
                            // A flat button: no fill until hovered.
                            ui.button("Help").set(.variant, .flat).set(.width, .grow).set(.height, row_h).on(.click, .help),
                        }),
                        ui.checkbox("Wrap text", .wrap).set(.width, .grow).set(.height, row_h),
                        ui.switch_("Light theme", .light).set(.width, .grow).set(.height, row_h),
                        // One Tab stop; the arrows choose.
                        ui.radioGroup(&.{ "Small", "Medium", "Large" }, .size).set(.label, "Size").set(.width, .grow),
                        // One of n on one bar: a radio group drawn as segments.
                        ui.segmented(&.{ "Left", "Center", "Right" }, .text_align).set(.label, "Align").set(.width, .grow).set(.height, row_h),
                        // n of n: a toolbar of toggle buttons, the arrows
                        // move, Space toggles.
                        ui.toggleGroup(&.{ "Bold", "Italic", "Underline" }, .style).set(.label, "Text style").set(.width, .grow).set(.height, row_h),
                        // A badge over its widget's end is read with it.
                        ui.toggleButton("Inbox", .inbox).set(.width, .grow).set(.height, row_h)
                            .set(.badge, if (app.clicks > 0) .{ .count = app.clicks } else null).set(.badge_label, "presses"),
                        ui.slider("Volume", .volume).set(.min, 0).set(.max, 100).set(.step, 1).set(.width, .grow).set(.height, row_h),
                        ui.progress(app.volume / 100).set(.label, "Volume").set(.width, .grow).set(.height, .fixed(6)),
                        // A labelled row: "Ink" beside its color button,
                        // whose picker opens in a popup.
                        ui.row().set(.width, .grow).set(.gap, .sm).set(.cross_align, .center).mount(.{
                            ui.label("Ink").set(.height, row_h),
                            ui.colorButton("Ink", .ink).set(.alpha, true).set(.swatches, &.{
                                .{ .color = .hex(0xe01b24), .name = "Red" },
                                .{ .color = .hex(0x33d17a), .name = "Green" },
                                .{ .color = .hex(0x3584e4), .name = "Blue" },
                                .{ .color = .hex(0xf6d32d), .name = "Yellow" },
                            }).set(.width, .grow).set(.height, row_h).set(.tooltip, "The ink's color: Escape in the picker puts it back"),
                        }),
                    }),
                }),
                // The views: tabs over a panel, each a function of its own
                // (the text areas, find bar and gutter stay on widget
                // functions).
                ui.custom(@constCast(app), views).set(.width, .grow).set(.height, .grow),
            }),
            ui.custom(@constCast(app), status).set(.width, .grow).set(.height, .fixed(@round(f.theme.text_sizes.caption * 2))),
            // The about dialog (a modal dialog: the rest of the window
            // waits until it closes): its pages hold the credits and the
            // licenses, zui's own notices included. The website is a link
            // the app opens when it's followed.
            // The picture File › Open Image… opened: loading, shown,
            // or why it can't be (`picture`'s fallback icon, the reason
            // its description).
            ui.dialog("Opened Image", .image_open).set(.width, .fixed(480)).set(.height, .fixed(360)).mount(.{
                ui.picture("opened").set(.label, "The opened image").set(.width, .grow).set(.height, .grow),
            }),
            ui.toasts(.toasts),
            ui.aboutDialog(.{
                .name = "widgets",
                .icon = zui.icons.lucide.layout_grid,
                .version = "0.3.0",
                .developer = "The zui authors",
                .website = website,
                .copyright = "© 2026 the zui authors",
                .license = "MIT",
                .license_text = "Permission is hereby granted, free of charge, to any person obtaining a copy of this software, to deal in it without restriction, provided the copyright notice and this permission notice are kept. The software is provided \"as is\", without warranty of any kind. The full text is in LICENSE.",
                .developers = &.{"The zui authors"},
                .release_notes = "Every widget zui has, in one window: now with preference rows and this dialog.",
            }, .about_open).on(.website, .website),
        });
    }

    /// The main area: tabs over a panel, a margin around both. The tab
    /// shown controls the panel below: a tab panel, by its id.
    fn views(app: *App, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const pad = @round(f.theme.spacing.lg * s);
        const gap = @round(f.theme.spacing.sm * s);
        var ml: L.Layout = .init(f.arena);
        const main_area = try ml.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .padding = .all(pad / 2), .gap = gap });
        const strip = try ml.node(main_area, .{ .width = .grow, .height = .fixed(w.controlHeight(f)) });
        const view_panel = try ml.node(main_area, .{ .width = .grow, .height = shrinks });
        ml.solve(rect);
        const shown_id = f.id(@src(), 0);
        _ = try w.tabs(f, @src(), ml.rect(strip), &.{ "Preview", "About", "Files", "Notes", "Table", "Settings", "Code" }, &app.tab, .{ .label = "Views", .panel = shown_id });
        const shown_panel = try w.beginPanel(f, ml.rect(view_panel), .{ .id = shown_id, .role = .tab_panel });
        const body = shown_panel.rect;
        app.status_text = switch (app.tab) {
            2 => try tree(app, f, body),
            4 => try table(app, f, body),
            3 => try notes(app, f, body),
            5 => try settings(app, f, body),
            6 => try code(app, f, body),
            else => try preview(app, f, body, shown_id),
        };
        shown_panel.end();
    }

    /// The status bar: what the view shown says, and the theme.
    fn status(app: *App, f: *zui.Ui.Frame, r: zui.DrawList.Rect) !void {
        try zui.widgets.statusBar(f, r, &.{ "zui widgets", app.status_text }, &.{if (app.light) "Light" else "Dark"});
    }
};

/// A size that grows into the room there is and may shrink past what
/// its node holds (an explicit min: 0), so its siblings keep theirs.
const shrinks: zui.layout.Size = .{ .kind = .grow, .min = 0 };

const restart_message = "Settings changed. Restart to use them?";

/// zui's docs: the about dialog's website.
const website = "https://zui.forinda.org/";

/// The Preferences dialog's pages, and the rows its search finds.
const pref_pages = [_]zui.widgets.PreferencesPage{
    .{ .name = "appearance", .title = "Appearance", .icon = zui.icons.lucide.palette, .rows = &.{
        .{ .title = "Light theme", .subtitle = "Dark when off" },
        .{ .title = "Text size" },
    } },
    .{ .name = "files", .title = "Files", .icon = zui.icons.lucide.folder, .rows = &.{
        .{ .title = "Advanced", .subtitle = "Rarely changed" },
        .{ .title = "Show hidden files" },
        .{ .title = "Network" },
        .{ .title = "Use a proxy", .sub = .{ .name = "network", .title = "Network" } },
    } },
};

/// The Preferences dialog (libadwaita's): pages in a sidebar with a
/// search over their rows, each page preference groups (a switch row, a
/// combo row with a Reset, an expander row, a row opening a sub-page).
fn preferences(app: *App, f: *zui.Ui.Frame) !void {
    const w = zui.widgets;
    var d = (try w.beginPreferencesDialog(f, @src(), &app.prefs_open, app.gpa, &app.prefs, &pref_pages, .{})) orelse return;
    const gap = @round(f.theme.spacing.xl * f.scale);
    // A row a search picked, in the closed expander: open it.
    if (d.seeking()) |row| if (std.mem.eql(u8, row.title, "Show hidden files")) {
        app.advanced = true;
    };
    while (try d.next()) |p| {
        const body = p.rect;
        var y = body.y;
        if (std.mem.eql(u8, p.name, "appearance")) {
            // The whole switch row is the switch; a click on a combo row
            // opens its choices.
            var g = try w.beginPreferencesGroup(f, @src(), .{ .x = body.x, .y = y, .w = body.w, .h = 0 }, "Appearance", "How this window looks", .{});
            _ = try g.switchRow(@src(), "Light theme", &app.light, .{ .subtitle = "Dark when off" });
            var size: usize = @backingInt(app.size);
            // A Reset at the row's end, before its control (a suffix).
            const reset: w.PreferenceRowSuffix = .{ .icon = zui.icons.lucide.rotate_ccw, .label = "Reset", .tooltip = "Reset to Medium" };
            if (try g.comboRow(@src(), "Text size", &.{ "Small", "Medium", "Large" }, &size, .{ .suffix = reset })) app.size = @fromBackingInt(@intCast(size));
            if (g.suffixPressed()) app.size = .medium;
            _ = try g.end();
        } else if (std.mem.eql(u8, p.name, "files")) {
            // Placed by hand, one under the other: an expander row's
            // height moves while it opens. An info bar over the rest while
            // a setting waits for a restart: it slides in and out, and
            // what's below moves with it.
            const acts = [_]zui.Action{ .{ .name = "restart", .label = "Restart" }, .{ .name = "later", .label = "Later" } };
            const bar = try w.infoBar(f, @src(), body, restart_message, &app.restart, .{ .severity = .question, .actions = &acts, .closable = false });
            if (bar.pressed.len > 0) app.restart = false; // either answer: gone
            y += if (bar.height > 0) bar.height + gap else 0;
            // The expander row's sub-row is built only while open; the
            // Network row opens a sub-page (a back button, Escape back).
            var g = try w.beginPreferencesGroup(f, @src(), .{ .x = body.x, .y = y, .w = body.w, .h = 0 }, "Files", "", .{});
            const advanced = try g.beginExpanderRow(@src(), "Advanced", &app.advanced, 1, .{ .subtitle = "Rarely changed" });
            if (advanced.open and try g.switchRow(@src(), "Show hidden files", &app.hidden, .{})) app.restart = true;
            try advanced.end();
            if (try g.actionRow(@src(), "Network", .{ .icon = zui.icons.lucide.network, .end_icon = zui.icons.lucide.chevron_right })) try app.prefs.push(f, "network", "Network");
            _ = try g.end();
        } else if (std.mem.eql(u8, p.name, "network")) {
            var g = try w.beginPreferencesGroup(f, @src(), .{ .x = body.x, .y = y, .w = body.w, .h = 0 }, "", "", .{});
            _ = try g.switchRow(@src(), "Use a proxy", &app.proxy, .{});
            _ = try g.end();
        }
    }
    try d.end();
}

/// The Settings tab: rows opening the Preferences dialog and About, a
/// date field and a time field, and when the window opened. Returns what
/// the status bar says.
fn settings(app: *App, f: *zui.Ui.Frame, body: Rect) ![]const u8 {
    const w = zui.widgets;
    const gap = @round(f.theme.spacing.xl * f.scale);
    var y = body.y;
    var rows = try w.beginPreferencesGroup(f, @src(), .{ .x = body.x, .y = y, .w = body.w, .h = 0 }, "", "", .{});
    if (try rows.actionRow(@src(), "Preferences", .{ .icon = zui.icons.lucide.settings, .subtitle = "Ctrl+,", .end_icon = zui.icons.lucide.chevron_right })) app.prefs_open = true;
    if (try rows.actionRow(@src(), "About this example", .{ .icon = zui.icons.lucide.info, .end_icon = zui.icons.lucide.chevron_right })) app.about_open = true;
    y += try rows.end() + gap;
    // Two fields in a row, labels above them: a date field (its
    // calendar in a popup dialog) and a time field, each as wide as its
    // text.
    const L = zui.layout;
    const due_c = try w.fieldContent(f, "Due", try w.dateFieldContent(f, .{}), .{ .hint = w.date_field_hint });
    const at_c = try w.fieldContent(f, "Time", try w.timeFieldContent(f, .{}), .{});
    var dl: L.Layout = .init(f.arena);
    const row = try dl.node(.none, .{ .width = .grow, .gap = @round(f.theme.spacing.md * f.scale) });
    const due = try dl.node(row, .{ .content = due_c });
    const at = try dl.node(row, .{ .content = at_c });
    dl.solve(.{ .x = body.x, .y = y, .w = body.w, .h = @max(0, body.y + body.h - y) });
    // Today fixed, so the screenshots and benchmarks stay the same; an
    // app passes its own (zui keeps no clock).
    const today: zui.time.PlainDate = .{ .year = 2026, .month = 12, .day = 9 };
    // Typed dates ("tomorrow", "next fri") are read back on the field's
    // message line, in words.
    var df = try w.beginField(f, @src(), dl.rect(due), "Due", .{ .hint = w.date_field_hint });
    _ = try w.dateField(f, @src(), df.control, &app.due, .{ .label = "Due", .today = today, .min = today, .max = .{ .year = 2027, .month = 12, .day = 31 }, .field = &df });
    try df.end();
    const tf = try w.beginField(f, @src(), dl.rect(at), "Time", .{});
    _ = try w.timeField(f, @src(), tf.control, &app.at, .{ .label = "Time" });
    try tf.end();
    // When the window opened, as a time label: "now", then "1 minute
    // ago" and on, its text changing only when it must; focused (Tab)
    // or hovered it shows the date and time in full.
    const opened = app.opened orelse f.now();
    var ol: L.Layout = .init(f.arena);
    const orow = try ol.node(.none, .{ .gap = @round(f.theme.spacing.sm * f.scale) });
    const oname = try ol.node(orow, .{ .content = try w.labelContent(f, "Opened", .{}) });
    const owhen = try ol.node(orow, .{ .content = try w.timeLabelContent(f, opened, .{}) });
    const top = @max(dl.rect(due).y + dl.rect(due).h, dl.rect(at).y + dl.rect(at).h) + gap;
    ol.solve(.{ .x = body.x, .y = top, .w = body.w, .h = @max(0, body.y + body.h - top) });
    // "Opened" labels the time (a screen reader reads it with it), so
    // its node has an id for the time's `labelled_by`.
    const name_id = f.id(@src(), 0);
    try f.describe(.{ .id = name_id, .role = .label, .label = "Opened", .bounds = ol.rect(oname) });
    try w.labelDraw(f, ol.rect(oname), "Opened", .{});
    const when_src = @src();
    try w.timeLabel(f, when_src, ol.rect(owhen), opened, .{ .focusable = true });
    f.relate(f.id(when_src, 0), .labelled_by, name_id);
    // A shortcut field (#1044): click it (or Enter) and press keys;
    // Enter keeps them, Escape puts back the last. Count's from then on.
    const sy = ol.rect(oname).y + ol.rect(oname).h + gap;
    const kc = try w.fieldContent(f, "Count shortcut", try w.fixedContent(f, 220 * f.scale, w.controlHeight(f)), .{});
    var kl: L.Layout = .init(f.arena);
    const krow = try kl.node(.none, .{ .content = kc });
    kl.solve(.{ .x = body.x, .y = sy, .w = body.w, .h = @max(0, body.y + body.h - sy) });
    var kf = try w.beginField(f, @src(), kl.rect(krow), "Count shortcut", .{});
    _ = try w.shortcutField(f, @src(), kf.control, &app.count_keys, .{ .label = "Count shortcut" });
    try kf.end();
    return if (app.prefs_open) "Preferences open" else "Settings";
}

/// The Notes tab: a text area, wrapped lines, undo with Ctrl+Z. Returns
/// what the status bar says.
fn notes(app: *App, f: *zui.Ui.Frame, body: Rect) ![]const u8 {
    if (app.history == null) app.history = .init(app.gpa);
    _ = try zui.widgets.textArea(f, @src(), body, app.gpa, &app.notes, .{ .placeholder = "Write a note", .history = &app.history.? });
    return std.fmt.allocPrint(f.arena, "{d} bytes", .{app.notes.items.len});
}

/// File › Print…'s and Export as PDF…'s answers: the Code tab's text
/// on pages of the size the print dialog chose (A4 for a file), printed
/// or saved; what goes wrong a toast.
fn printAndExport(app: *App, f: *zui.Ui.Frame) !void {
    const text = if (app.code.items.len > 0) app.code.items else code_text;
    for (f.print_setups) |p| if (p.id == app.print_dialog) {
        app.print_dialog = null;
        switch (p.result) {
            .cancelled => {},
            .failed => _ = app.toasts.show("Printing failed", .{}),
            .prepared => app.print_job = f.printPages(p.token, "Code", try codePages(f, p.page_setup, text)) catch |e| blk: {
                std.log.info("can't print: {t}", .{e});
                _ = app.toasts.show("Printing failed", .{});
                break :blk null;
            },
        }
    };
    for (f.printed) |p| if (p.id == app.print_job) {
        app.print_job = null;
        if (p.result == .failed) _ = app.toasts.show("Printing failed", .{});
    };
    for (f.chosen) |c| if (c.id == app.export_dialog) {
        app.export_dialog = null;
        switch (c.result) {
            .chosen => {},
            .cancelled => continue,
            .failed => {
                _ = app.toasts.show("Couldn't save the PDF", .{});
                continue;
            },
        }
        const at = c.paths[0];
        f.savePdf(at, try codePages(f, .{}, text), .{}) catch |e| {
            std.log.info("can't save the PDF: {t}", .{e});
            _ = app.toasts.show(saveProblem(e), .{});
            continue;
        };
        _ = app.toasts.show(try std.fmt.allocPrint(f.arena, "Saved {s}", .{std.fs.path.basename(at)}), .{});
    };
}

/// What a toast says when an export can't be saved: why, where it's
/// something the user can do about.
fn saveProblem(err: zui.Ui.SavePdfError) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "Couldn't save the PDF: the folder can't be written to",
        error.NoSpaceLeft, error.DiskQuota => "Couldn't save the PDF: the disk is full",
        error.FileNotFound, error.NotDir => "Couldn't save the PDF: the folder isn't there",
        else => "Couldn't save the PDF",
    };
}

/// `text` on pages of `setup`'s size: a line a row within its
/// printable area (a page is drawn in the light theme: dark on white); a line too long for
/// the width cut with an ellipsis. In the frame's arena.
// ponytail: long lines are cut, not wrapped, and tabs aren't expanded;
// an app printing documents wraps them (`label`'s `wrap`) and breaks
// pages by the wrapped lines.
fn codePages(f: *zui.Ui.Frame, setup: zui.portal.print.PageSetup, text: []const u8) ![]zui.pdf_writer.Page {
    const size = 11; // 8¼ pt at 96 to the inch
    const row = @ceil(zui.text.lineMetricsFor(f.faces, "", size).height);
    const area = setup.printable();
    const size_px = setup.pageSize();
    const rows: usize = @max(1, @as(usize, @intFromFloat(@floor(area.h / row))));
    var pages: std.ArrayList(zui.pdf_writer.Page) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var next = lines.next();
    while (next != null) {
        var page = try f.beginPage(size_px.width, size_px.height);
        var i: usize = 0;
        while (i < rows) : (i += 1) {
            const line = next orelse break;
            const y = area.y + @as(f32, @floatFromInt(i)) * row;
            try zui.widgets.label(f, .{ .x = area.x, .y = y, .w = area.w, .h = row }, line, .{ .size = size });
            next = lines.next();
        }
        try pages.append(f.arena, try page.end());
    }
    return pages.items;
}

const code_text =
    \\fn area(w: f32, h: f32) f32 {
    \\    // width times height
    \\    return w * h;
    \\}
    \\
    \\fn perimeter(w: f32, h: f32) f32 {
    \\    return 2 * (w + h);
    \\}
    \\
    \\const total = area(3, 4) + undefined_name;
;

/// The Code tab: a read-only text area drawing spans an app gives each
/// frame: colors from the theme's syntax styles, a diagnostic's wavy
/// underline, and a find bar's matches (Ctrl+F; Ctrl+H to replace).
/// Returns what the status bar says.
fn code(app: *App, f: *zui.Ui.Frame, body: Rect) ![]const u8 {
    const w = zui.widgets;
    if (app.code.items.len == 0) try app.code.appendSlice(app.gpa, code_text);
    // A find bar over the text: the search is the app's, a plain
    // substring here (case and whole word honoured).
    const fb = &app.find_bar;
    var hits = try findAll(f.arena, app.code.items, fb.query.items, fb);
    const problem = if (fb.regex) "Regex isn't supported in this example" else "";
    app.match = @min(app.match, hits.len -| 1);
    const count: w.FindCount = .{ .current = if (hits.len > 0) app.match else null, .total = hits.len };
    const bar = try w.findBar(f, @src(), body, app.gpa, fb, .{ .count = count, .problem = problem });
    // What the bar asked, in order: search again, step, replace.
    var go = false;
    for (bar.changes) |c| switch (c) {
        .query, .options => {
            hits = try findAll(f.arena, app.code.items, fb.query.items, fb);
            app.match = 0;
            go = true;
        },
        .next, .previous => if (hits.len > 0) {
            app.match = if (c == .next) (app.match + 1) % hits.len else (app.match + hits.len - 1) % hits.len;
            go = true;
        },
        // The texts the replace was asked with: its matches are those of
        // its query (the field may have changed since, later in the
        // frame; that change comes as its own `.query`).
        .replace => |t| {
            hits = try findAll(f.arena, app.code.items, t.query, fb);
            if (app.match < hits.len) {
                const hit = hits[app.match];
                try app.code.replaceRange(app.gpa, hit.at, hit.len, t.replacement);
                hits = try findAll(f.arena, app.code.items, t.query, fb);
                go = true;
            }
        },
        // Every match selected needs carets the code area's caller can't
        // set yet: one selection is all it takes.
        .select_all => {},
        .replace_all => |t| {
            hits = try findAll(f.arena, app.code.items, t.query, fb);
            var k = hits.len;
            while (k > 0) {
                k -= 1;
                try app.code.replaceRange(app.gpa, hits[k].at, hits[k].len, t.replacement);
            }
            hits = &.{};
        },
        .closed => {},
    };
    // What shows is the matches of the query as it is now.
    hits = try findAll(f.arena, app.code.items, fb.query.items, fb);
    // F3 and Ctrl+G outside the bar step too (in it, the bar takes them);
    // Ctrl+F opens it, Ctrl+H with the replace row. Keys read straight
    // from the frame: the toolbar's `action.dispatch` already ran.
    for (f.events) |e| if (e == .key and e.key.pressed) {
        const m = e.key.mods;
        switch (e.key.sym) {
            .f => if (m.ctrl and !m.shift and !m.alt) fb.show(false),
            .h => if (m.ctrl and !m.shift and !m.alt) fb.show(true),
            .f3, .g => if (fb.revealed and !bar.focused and hits.len > 0 and (e.key.sym == .f3) != m.ctrl) {
                app.match = if (m.shift) (app.match + hits.len - 1) % hits.len else (app.match + 1) % hits.len;
                go = true;
            },
            else => {},
        }
    };
    app.match = @min(app.match, hits.len -| 1);

    const syn = f.theme.syntax;
    const text = app.code.items;
    var spans: std.ArrayList(w.TextAreaSpan) = .empty;
    for ([_]struct { []const u8, zui.Theme.Syntax }{
        .{ "fn", .keyword },     .{ "area", .function }, .{ "f32", .type }, .{ "// width times height", .comment },
        .{ "return", .keyword }, .{ "const", .keyword }, .{ "3", .number }, .{ "4", .number },
    }) |tok| if (std.mem.indexOf(u8, text, tok[0])) |at| {
        const style = syn.get(tok[1]);
        try spans.append(f.arena, .{ .start = at, .end = at + tok[0].len, .color = style.color, .bold = style.bold, .italic = style.italic });
    };
    if (std.mem.indexOf(u8, text, "undefined_name")) |at| {
        try spans.append(f.arena, .{ .start = at, .end = at + "undefined_name".len, .underline = .{ .kind = .wavy, .color = f.theme.colors.invalid } });
    }
    // Matches behind the text (after the colors: their backgrounds
    // win), the current one stronger.
    for (hits, 0..) |hit, k| {
        try spans.append(f.arena, .{ .start = hit.at, .end = hit.at + hit.len, .background = f.theme.colors.accent.fade(if (k == app.match) 0.6 else 0.25) });
    }
    // A gutter left of the text: numbers (a click selects the line), a
    // breakpoint (a click in the margin sets or clears it) and change
    // bars. The text area says which lines it shows; the gutter follows.
    const lines = std.mem.count(u8, text, "\n") + 1;
    var markers: std.ArrayList(w.GutterMarker) = .empty;
    try markers.appendSlice(f.arena, &.{
        .{ .line = 1, .mark = .{ .bar = .changed } },
        .{ .line = 5, .mark = .{ .bar = .added }, .color = .hex(0x40a02b) },
    });
    if (app.breakpoint) |bp| {
        try markers.append(f.arena, .{ .line = bp, .mark = .{ .icon = zui.icons.lucide.circle }, .color = f.theme.colors.invalid, .label = try std.fmt.allocPrint(f.arena, "Breakpoint on line {d}", .{bp + 1}) });
    }
    // Blocks fold: a chevron on each header, the folded ones' lines
    // hidden. Which are folded is the app's; the area asks to open one
    // (a click on its placeholder, a match inside), the keys to toggle.
    const blocks = try blocksOf(f.arena, text);
    const first_fold = markers.items.len;
    var folds: std.ArrayList(w.TextAreaFold) = .empty;
    for (blocks) |b| {
        const folded = app.folded & bit(b.line) != 0;
        if (folded) try folds.append(f.arena, b);
        const verb = if (folded) "Unfold" else "Fold";
        const name = if (b.end == b.line + 1)
            try std.fmt.allocPrint(f.arena, "{s} line {d}", .{ verb, b.end + 1 })
        else
            try std.fmt.allocPrint(f.arena, "{s} lines {d} to {d}", .{ verb, b.line + 2, b.end + 1 });
        try markers.append(f.arena, .{ .line = b.line, .mark = .{ .fold = folded }, .label = name });
    }
    const gopts: w.GutterOptions = .{ .label = "Breakpoints and folds", .markers = markers.items, .folds = true };
    const gw = w.gutterWidth(f, lines, gopts);
    // The current match selected (and scrolled to) when the bar moved;
    // a line number clicked selects its line.
    var select: ?w.TextAreaSelection = if (app.select_line) |line| lineRange(text, line) else null;
    if (go and hits.len > 0) select = .{ .anchor = hits[app.match].at, .caret = hits[app.match].at + hits[app.match].len };
    app.select_line = null;
    // Below the bar: it slides in, and the text with it.
    const top = if (bar.height > 0) bar.height + @round(f.theme.spacing.sm * f.scale) else 0;
    const rest: Rect = .{ .x = body.x, .y = body.y + top, .w = body.w, .h = @max(0, body.h - top) };
    const area = try w.textArea(f, @src(), .{ .x = rest.x + gw, .y = rest.y, .w = rest.w - gw, .h = rest.h }, app.gpa, &app.code, .{ .label = "Code", .read_only = true, .spans = spans.items, .select = select, .folds = folds.items });
    for (area.unfold) |k| app.folded &= ~bit(folds.items[k].line);
    for (area.fold_toggles) |t| {
        // The innermost block holding the caret's line (a header holds
        // its own line).
        var at: ?w.TextAreaFold = null;
        for (blocks) |b| if (b.line <= t.line and t.line <= b.end) {
            at = b;
        };
        if (at) |b| {
            if (t.fold) app.folded |= bit(b.line) else app.folded &= ~bit(b.line);
        }
    }
    const g = try w.gutter(f, @src(), .{ .x = rest.x, .y = rest.y, .w = gw, .h = rest.h }, area.visible, gopts);
    for (g.clicks) |c| switch (c.on) {
        .number => {
            app.select_line = c.line;
            f.focus(area.id);
        },
        .marker => |k| if (k >= first_fold) {
            app.folded ^= bit(c.line);
        } else {
            app.breakpoint = if (app.breakpoint == c.line) null else c.line;
        },
        .margin => app.breakpoint = if (app.breakpoint == c.line) null else c.line,
    };
    if (fb.revealed) return std.fmt.allocPrint(f.arena, "{d} matches", .{hits.len});
    return if (app.breakpoint != null) "1 problem, 1 breakpoint" else "1 problem";
}

/// A match: where it starts and how long it is (bytes).
const Hit = struct { at: usize, len: usize };

/// Where `q` (a find bar's query) is in `text`, as a plain substring:
/// the matches, in the arena. Case folded to ASCII unless `match_case`;
/// with `whole_word` only matches not inside a word. None for a regex (this
/// example has no engine) or an empty query.
fn findAll(arena: std.mem.Allocator, text: []const u8, q: []const u8, fb: *const zui.widgets.Find) ![]Hit {
    var out: std.ArrayList(Hit) = .empty;
    if (q.len == 0 or fb.regex) return out.items;
    var from: usize = 0;
    while (from + q.len <= text.len) {
        const at = (if (fb.match_case) std.mem.indexOfPos(u8, text, from, q) else std.ascii.findIgnoreCasePos(text, from, q)) orelse break;
        const word = struct {
            fn is(c: u8) bool {
                return std.ascii.isAlphanumeric(c) or c == '_';
            }
        }.is;
        const alone = (at == 0 or !word(text[at - 1])) and (at + q.len == text.len or !word(text[at + q.len]));
        if (!fb.whole_word or alone) try out.append(arena, .{ .at = at, .len = q.len });
        from = at + q.len;
    }
    return out.items;
}

/// The code's blocks, as an app's syntax tree would give them: a line
/// ending in `{` to the line before the next one starting with `}` at
/// its indent (the closing brace stays in view, as VS Code shows it). In
/// the arena; lines past 64 aren't folded (`App.folded`'s bits).
fn blocksOf(arena: std.mem.Allocator, text: []const u8) ![]const zui.widgets.TextAreaFold {
    var starts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| try starts.append(arena, ln);
    const all = starts.items;
    var out: std.ArrayList(zui.widgets.TextAreaFold) = .empty;
    for (all, 0..) |ln, k| {
        if (k >= 64 or !std.mem.endsWith(u8, std.mem.trimEnd(u8, ln, " "), "{")) continue;
        const indent = ln.len - std.mem.trimStart(u8, ln, " ").len;
        for (all[k + 1 ..], k + 1..) |close, c| if (close.len > indent and close[indent] == '}' and std.mem.trimStart(u8, close, " ").len == close.len - indent) {
            if (c - 1 > k) try out.append(arena, .{ .line = k, .end = c - 1 });
            break;
        };
    }
    return out.items;
}

fn bit(line: usize) u64 {
    return if (line < 64) @as(u64, 1) << @intCast(line) else 0;
}

/// Line `line` of `text` with its newline: what a click on its number
/// selects.
fn lineRange(text: []const u8, line: usize) zui.widgets.TextAreaSelection {
    var start: usize = 0;
    for (0..line) |_| start = (std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return .{ .anchor = text.len, .caret = text.len }) + 1;
    const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |i| i + 1 else text.len;
    return .{ .anchor = start, .caret = end };
}

/// The Preview and About tabs: a menu button opening a popup, text, a
/// context menu. Returns what the status bar says.
fn preview(app: *App, f: *zui.Ui.Frame, body: Rect, panel: zui.Id) ![]const u8 {
    const w = zui.widgets;
    const L = zui.layout;
    const s = f.scale;
    const h = w.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * s);
    const text_size: f32 = switch (app.size) {
        .small => f.theme.text_sizes.caption,
        .medium => f.theme.text_sizes.body,
        .large => f.theme.text_sizes.title,
    };
    const text = if (app.tab == 0)
        try std.fmt.allocPrint(f.arena, "Pressed {d} times. Inserted: {s}. This text wraps at the panel's edge when \"Wrap text\" is checked, and ends in an ellipsis when not.", .{ app.clicks, app.picked })
    else
        "Every widget here is a function: it draws into a rectangle and returns what happened. The app keeps the values they change.";
    const text_opts: w.LabelOptions = .{ .wrap = app.wrap, .size = text_size, .@"align" = switch (app.text_align) {
        0 => .start,
        1 => .center,
        else => .end,
    } };

    // A row of controls, centred on one line, over the text. In the
    // row, the menu button, then the volume as a ring; while Working is
    // on, a spinner and a bar of unknown length taking the rest.
    var l: L.Layout = .init(f.arena);
    const column = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .gap = gap });
    const doc_strip = try l.node(column, .{ .width = .grow, .height = .fixed(h) });
    const controls = try l.node(column, .{ .width = .grow, .gap = gap, .cross_align = .center });
    const menu = try l.node(controls, .{ .width = .fixed(@round(110 * s)), .height = .fixed(h) });
    const working = try l.node(controls, .{ .width = .fixed(@round(90 * s)), .height = .fixed(h) });
    const ring = try l.node(controls, .{ .width = .fixed(h), .height = .fixed(h) });
    const spinner = if (app.working) try l.node(controls, .{ .width = .fixed(h), .height = .fixed(h) }) else null;
    const bar = if (app.working) try l.node(controls, .{ .width = .grow, .height = .fixed(@round(6 * s)) }) else null;
    const words = try l.node(column, .{ .width = .grow, .content = try w.labelContent(f, text, text_opts) });
    l.solve(body);

    try documents(app, f, l.rect(doc_strip));
    if (try w.button(f, @src(), l.rect(menu), "Insert…", .{})) app.menu_open = !app.menu_open;
    _ = try w.toggleButton(f, @src(), l.rect(working), "Working", &app.working, .{});
    try w.progressRing(f, l.rect(ring), app.volume / 100, .{ .label = "Volume" });
    // The panel marked busy for screen readers while they show.
    if (spinner) |n| try w.spinner(f, l.rect(n), .{ .label = "Working", .busy = panel });
    if (bar) |n| try w.progress(f, l.rect(n), null, .{ .label = "Working", .busy = panel });
    try w.label(f, l.rect(words), text, text_opts);
    // A right click in the panel inserts too.
    const inserts = [_][]const u8{ "A table", "An image", "A link" };
    const context = [_]w.MenuItem{ .{ .label = inserts[0] }, .{ .label = inserts[1] }, .{ .label = inserts[2] } };
    if (try w.contextMenu(f, @src(), body, &context, .{ .label = "Insert" })) |p| app.picked = inserts[p.item];

    // The popup: built last of the main area, drawn above everything.
    // Its size is the outside: the items plus the popup's padding.
    const popup_pad = @round(f.theme.spacing.sm * s);
    if (try w.beginPopup(f, @src(), &app.menu_open, l.rect(menu), @round(160 * s), 3 * h + 2 * gap + 2 * popup_pad, .{ .label = "Insert" })) |pop| {
        const in = pop.rect;
        // Inside, its items one under the other.
        var il: L.Layout = .init(f.arena);
        const items = try il.node(.none, .{ .dir = .column, .width = .grow, .gap = gap });
        var nodes: [inserts.len]L.Node = undefined;
        for (&nodes) |*n| n.* = try il.node(items, .{ .width = .grow, .height = .fixed(h) });
        il.solve(in);
        for (inserts, nodes, 0..) |item, n, i| if (try w.button(f, @src(), il.rect(n), item, .{ .key = i })) {
            app.picked = item;
            app.menu_open = false;
        };
        try pop.end();
    }

    return std.fmt.allocPrint(f.arena, "{d} presses", .{app.clicks});
}

/// The Preview's document tabs: they scroll when they don't fit, close
/// and move. The strip says what was asked; the app does it.
fn documents(app: *App, f: *zui.Ui.Frame, strip: Rect) !void {
    const w = zui.widgets;
    const r = try w.tabBar(f, @src(), strip, app.docs[0..app.doc_count], &app.doc, .{ .label = "Documents", .closable = true, .reorder = true });
    if (r.moved) |m| {
        const d = app.docs[m.from];
        if (m.from < m.to) {
            std.mem.copyForwards([]const u8, app.docs[m.from..m.to], app.docs[m.from + 1 .. m.to + 1]);
        } else {
            std.mem.copyBackwards([]const u8, app.docs[m.to + 1 .. m.from + 1], app.docs[m.to..m.from]);
        }
        app.docs[m.to] = d;
    }
    // Highest first: the indexes left still name the same tabs.
    var closed: [6]usize = undefined;
    const ks = closed[0..r.closed.len];
    @memcpy(ks, r.closed);
    std.mem.sort(usize, ks, {}, std.sort.desc(usize));
    for (ks) |k| {
        app.doc = w.tabAfterClose(app.doc, k, app.doc_count);
        std.mem.copyForwards([]const u8, app.docs[k .. app.doc_count - 1], app.docs[k + 1 .. app.doc_count]);
        app.doc_count -= 1;
    }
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

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "widgets", null);
    defer window.close();
    // Screen readers (Orca) read the widgets when the accessibility bus is there.
    var a11y = try zui.atspi.Bridge.open(gpa, init.environ_map, "widgets");
    defer if (a11y) |*b| b.deinit();
    ui.accessibility = if (a11y) |*b| b else null;
    // The portals: Open Image's file dialog, the desktop's style.
    try ui.connectDesktop(init.environ_map);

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
    var app: App = .{};

    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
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

test "widgets: Settings › Count shortcut records Ctrl+J; Ctrl+J counts from then on, Ctrl+K doesn't (#1044)" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{ .tab = 5 };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const at = find(&ui, .text_input, "Count shortcut").?;
    try testing.expectEqualStrings("Control+K", at.value);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, at.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    w3.inject(.{ .key = .{ .sym = .j, .code = 0, .pressed = true, .mods = .{ .ctrl = true } } });
    w3.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqual(0, app.clicks); // recorded, not fired
    try testing.expectEqualStrings("Control+J", find(&ui, .text_input, "Count shortcut").?.value);
    // Each shortcut on its own run (review of #1044): Ctrl+J counts,
    // Ctrl+K, the one it replaced, doesn't.
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    w4.inject(.{ .key = .{ .sym = .j, .code = 0, .pressed = true, .mods = .{ .ctrl = true } } });
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expectEqual(1, app.clicks);
    var w5: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w5.close();
    w5.inject(.{ .key = .{ .sym = .k, .code = 0, .pressed = true, .mods = .{ .ctrl = true } } });
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expectEqual(1, app.clicks);
}

test "widgets: View › Menu Bar hides the bar; F10 shows it with the keyboard on File, Escape hides it (#1043)" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(find(&ui, .menubar, "Menu") != null);
    // View › Menu Bar, through the menus.
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, find(&ui, .menuitem, "View").?.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    click(&w3, find(&ui, .menuitem, "Menu Bar").?.bounds);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(app.menu_hidden);
    try testing.expect(find(&ui, .menubar, "Menu") == null);
    // F10 shows it with the keyboard on File; Escape hides it again.
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    w4.inject(.{ .key = .{ .sym = .f10, .code = 0, .pressed = true } });
    w4.inject(.{ .key = .{ .sym = .f10, .code = 0, .pressed = false } });
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expect(find(&ui, .menubar, "Menu") != null);
    try testing.expect(find(&ui, .menuitem, "File").?.state.focused);
    var w5: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w5.close();
    w5.inject(.{ .key = .{ .sym = .escape, .code = 0, .pressed = true } });
    w5.inject(.{ .key = .{ .sym = .escape, .code = 0, .pressed = false } });
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expect(find(&ui, .menubar, "Menu") == null);
}

test "widgets: File › Open Image… is in the menu; the picture it opened shows in a dialog, accessible" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, find(&ui, .menuitem, "File").?.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(find(&ui, .menuitem, "Open Image…") != null);
    // As if the file dialog had answered: the asset there, the dialog open.
    try ui.assets.addBytes("opened", "<svg xmlns='http://www.w3.org/2000/svg' width='16' height='16'><rect width='16' height='16' fill='#3a7'/></svg>");
    app.image_open = true;
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(find(&ui, .dialog, "Opened Image") != null);
    try testing.expect(find(&ui, .image, "The opened image") != null);
    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w3.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}

test "widgets: File › About opens a dialog; Close closes it" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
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
    try testing.expect(find(&ui, .dialog, "About widgets") != null);
    try testing.expect(find(&ui, .button, "Legal") != null);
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
    w2.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    w2.inject(.{ .text = .init("second") });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqualStrings("first\nsecond", app.notes.items);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    w3.inject(.{ .key = .{ .sym = .z, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqualStrings("first\n", app.notes.items);
}

test "widgets: the Code tab is a read-only text area with colored spans and a wavy underline" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{ .tab = 6, .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const area = find(&ui, .text_input, "Code") orelse return error.NoTextArea;
    try testing.expect(area.state.read_only and area.state.multiline);
    try testing.expectEqualStrings(code_text, area.value);
    // The gutter: the breakpoint is a button; a click on it clears it.
    const bp = find(&ui, .button, "Breakpoint on line 3") orelse return error.NoBreakpoint;
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, bp.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(null, app.breakpoint);
    try testing.expect(find(&ui, .button, "Breakpoint on line 3") == null);
    // A click on line 2's number (left of the text, a row down) selects
    // the line, newline and all, in the area, now focused.
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    // Left of the fold and bar columns: on the number.
    click(&w3, .{ .x = area.bounds.x - 28, .y = bp.bounds.y - bp.bounds.h, .w = 1, .h = 1 });
    try ui.run(testing.io, &w3, &app, App.build);
    const sel = find(&ui, .text_input, "Code").?;
    try testing.expect(sel.state.focused);
    const second = lineRange(code_text, 1);
    try testing.expectEqual(second.anchor, sel.caret.?.anchor);
    try testing.expectEqual(second.caret, sel.caret.?.at);
}

test "widgets: the Code tab's Ctrl+F opens a find bar: matches counted and selected, Enter to the next, regex refused, Replace All, Escape back to the code" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true; // the bar shows at once
    var app: App = .{ .tab = 6, .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(find(&ui, .group, "Find") == null);
    // In the code first: where the focus goes back to.
    var w1: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w1.close();
    click(&w1, find(&ui, .text_input, "Code").?.bounds);
    try ui.run(testing.io, &w1, &app, App.build);
    // Ctrl+F: the bar, its field focused; typing searches the code.
    const steps = [_]struct { []const zui.Event, []const u8 }{
        .{ &.{.{ .key = .{ .sym = .f, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } }}, "" },
        .{ &.{.{ .text = .init("area") }}, "1 of 2" },
        .{ &.{.{ .key = .{ .sym = .r, .code = 0, .mods = .{ .alt = true }, .pressed = true } }}, "Regex isn't supported in this example" },
        .{ &.{.{ .key = .{ .sym = .r, .code = 0, .mods = .{ .alt = true }, .pressed = true } }}, "1 of 2" },
        .{ &.{.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } }}, "2 of 2" },
    };
    for (steps) |step| {
        var wk: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer wk.close();
        for (step[0]) |e| wk.inject(e);
        try ui.run(testing.io, &wk, &app, App.build);
        try testing.expectEqualStrings("Find", (find(&ui, .text_input, "Find") orelse return error.NoFindBar).label);
        try testing.expect(find(&ui, .text_input, "Find").?.state.focused);
        try testing.expectEqualStrings(step[1], find(&ui, .status, "").?.label);
    }
    // The current match is selected in the code: the second "area".
    const second = std.mem.lastIndexOf(u8, code_text, "area").?;
    const in_code = find(&ui, .text_input, "Code").?;
    try testing.expectEqual(second, in_code.caret.?.anchor);
    try testing.expectEqual(second + 4, in_code.caret.?.at);
    // Ctrl+H: the replace row; "size" for every "area".
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    w2.inject(.{ .key = .{ .sym = .h, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(testing.io, &w2, &app, App.build);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    click(&w3, (find(&ui, .text_input, "Replace") orelse return error.NoReplace).bounds);
    w3.inject(.{ .text = .init("size") });
    w3.inject(.{ .key = .{ .sym = .enter, .code = 0, .mods = .{ .ctrl = true, .alt = true }, .pressed = true } });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(std.mem.indexOf(u8, app.code.items, "area") == null);
    try testing.expect(std.mem.indexOf(u8, app.code.items, "size(3, 4)") != null);
    try testing.expectEqualStrings("No results", find(&ui, .status, "").?.label);
    // Escape: closed, the focus back in the code.
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    w4.inject(.{ .key = .{ .sym = .escape, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expect(find(&ui, .group, "Find") == null);
    try testing.expect(find(&ui, .text_input, "Code").?.state.focused);
}

test "widgets: a Replace pressed before the find or replace field changes in the same frame replaces what it was pressed for" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{ .tab = 6, .gpa = gpa };
    defer app.deinit();
    const frames = [_][]const zui.Event{
        &.{},
        &.{.{ .key = .{ .sym = .h, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } }},
        &.{.{ .text = .init("area") }},
    };
    for (frames) |events| {
        var wk: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer wk.close();
        for (events) |e| wk.inject(e);
        try ui.run(testing.io, &wk, &app, App.build);
    }
    var w1: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w1.close();
    click(&w1, (find(&ui, .text_input, "Replace") orelse return error.NoReplace).bounds);
    w1.inject(.{ .text = .init("size") });
    try ui.run(testing.io, &w1, &app, App.build);
    // Enter in Replace, then more typed there: "size" goes in, not "sized".
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    w2.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    w2.inject(.{ .text = .init("d") });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(std.mem.startsWith(u8, app.code.items, "fn size(w: f32"));
    // Enter in Replace, then the query made longer: the old match's
    // four bytes go, not five.
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    w3.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    click(&w3, find(&ui, .text_input, "Find").?.bounds);
    w3.inject(.{ .key = .{ .sym = .end, .code = 0, .pressed = true } });
    w3.inject(.{ .text = .init("x") });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqualStrings("areax", app.find_bar.query.items);
    try testing.expect(std.mem.indexOf(u8, app.code.items, "sized(3, 4)") != null);
}

test "widgets: two Replaces, then the query changed, in one frame: both replace what they were pressed for" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{ .tab = 6, .gpa = gpa };
    defer app.deinit();
    const frames = [_][]const zui.Event{
        &.{},
        &.{.{ .key = .{ .sym = .h, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } }},
        &.{.{ .text = .init("area") }},
    };
    for (frames) |events| {
        var wk: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer wk.close();
        for (events) |e| wk.inject(e);
        try ui.run(testing.io, &wk, &app, App.build);
    }
    var w1: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w1.close();
    click(&w1, (find(&ui, .text_input, "Replace") orelse return error.NoReplace).bounds);
    w1.inject(.{ .text = .init("size") });
    try ui.run(testing.io, &w1, &app, App.build);
    const returns = std.mem.count(u8, app.code.items, "return");
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    w2.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    w2.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    click(&w2, find(&ui, .text_input, "Find").?.bounds);
    w2.inject(.{ .key = .{ .sym = .a, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    w2.inject(.{ .text = .init("return") });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqualStrings("return", app.find_bar.query.items);
    try testing.expectEqual(0, std.mem.count(u8, app.code.items, "area"));
    try testing.expectEqual(returns, std.mem.count(u8, app.code.items, "return"));
}

test "widgets: the Code tab folds blocks: the second function starts folded; its chevron opens and closes it; a find match inside opens it" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{ .tab = 6, .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    // Folded: its line isn't drawn; the text is all there for screen
    // readers.
    try testing.expectEqualStrings(code_text, find(&ui, .text_input, "Code").?.value);
    try testing.expect(find(&ui, .button, "Fold lines 2 to 3") != null);
    const unfold = find(&ui, .button, "Unfold line 7") orelse return error.NoFold;
    try testing.expect(unfold.state.expandable and !unfold.state.expanded);
    var w1: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w1.close();
    click(&w1, unfold.bounds);
    try ui.run(testing.io, &w1, &app, App.build);
    try testing.expectEqual(0, app.folded);
    const fold = find(&ui, .button, "Fold line 7") orelse return error.NoFold;
    try testing.expect(fold.state.expanded);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, fold.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(find(&ui, .button, "Unfold line 7") != null);
    // Find a match inside it: it opens, the match selected.
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    w3.inject(.{ .key = .{ .sym = .f, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(testing.io, &w3, &app, App.build);
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    w4.inject(.{ .text = .init("(w + h)") });
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expectEqual(0, app.folded);
    const at = std.mem.indexOf(u8, code_text, "(w + h)").?;
    try testing.expectEqual(at, find(&ui, .text_input, "Code").?.caret.?.anchor);
    try testing.expect(find(&ui, .button, "Fold line 7") != null);
}

test "widgets: the text size row has a Reset at its end, back to Medium" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{ .prefs_open = true, .size = .large, .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const reset = find(&ui, .button, "Reset").?;
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, reset.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(.medium, app.size);
}

test "widgets: the Settings tab's rows open the Preferences dialog and About; a date field and a time field under them" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{ .tab = 5, .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    // #431: a date field and a time field in a row under the rows.
    const due = find(&ui, .text_input, "Due").?;
    try testing.expectEqualStrings("2026-12-18", due.value);
    const at = find(&ui, .group, "Time").?;
    try testing.expectEqual(due.bounds.y, at.bounds.y);
    try testing.expect(due.bounds.y > find(&ui, .button, "About this example").?.bounds.y);
    // Fields with visible labels; a press on one focuses its control.
    const due_label = find(&ui, .label, "Due").?;
    try testing.expect(due_label.bounds.y < due.bounds.y);
    try testing.expect(find(&ui, .label, "Time") != null);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, due_label.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(find(&ui, .text_input, "Due").?.state.focused);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    click(&w3, find(&ui, .button, "About this example").?.bounds);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(app.about_open);
    try testing.expect(find(&ui, .dialog, "About widgets") != null);
    app.about_open = false;
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    try ui.run(testing.io, &w4, &app, App.build); // the dialog's regions gone
    var w5: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w5.close();
    click(&w5, find(&ui, .button, "Preferences").?.bounds);
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expect(app.prefs_open);
    try testing.expect(find(&ui, .dialog, "Preferences") != null);
}

test "widgets (#698): Ctrl+, opens the Preferences dialog: pages in a sidebar, a switch row, a combo row, an expander row, a sub-page, a search across pages" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{ .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    var w1: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w1.close();
    w1.inject(.{ .key = .{ .sym = .comma, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(testing.io, &w1, &app, App.build);
    try testing.expect(app.prefs_open);
    try testing.expect(find(&ui, .list, "Pages") != null);
    try testing.expect(find(&ui, .group, "Appearance") != null);
    // #1038: open, it passes the audit.
    {
        var audit = try zui.testing.audit(gpa, .fromUi(&ui, w1.bitmap()));
        defer audit.deinit();
        try audit.expectAccessible(.{});
    }
    // The whole switch row is the switch.
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, find(&ui, .@"switch", "Light theme").?.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(app.light);
    try testing.expectEqualStrings("Medium", find(&ui, .combobox, "Text size").?.value);
    // The Files page: an expander row, closed.
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    click(&w3, find(&ui, .list_item, "Files").?.bounds);
    try ui.run(testing.io, &w3, &app, App.build);
    const advanced = find(&ui, .button, "Advanced").?;
    try testing.expect(advanced.state.expandable and !advanced.state.expanded);
    try testing.expect(find(&ui, .@"switch", "Show hidden files") == null); // closed: not built
    {
        var audit = try zui.testing.audit(gpa, .fromUi(&ui, w3.bitmap()));
        defer audit.deinit();
        try audit.expectAccessible(.{});
    }
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    click(&w4, advanced.bounds);
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expect(app.advanced);
    try testing.expect(find(&ui, .@"switch", "Show hidden files") != null);
    // Network opens a sub-page, a back button over it.
    var w5: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w5.close();
    click(&w5, find(&ui, .button, "Network").?.bounds);
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expect(find(&ui, .@"switch", "Use a proxy") != null);
    try testing.expect(find(&ui, .button, "Back") != null);
    // Searched, a row on another page: Enter shows it, focused.
    var w6: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w6.close();
    click(&w6, find(&ui, .search_input, "Search Preferences").?.bounds);
    try ui.run(testing.io, &w6, &app, App.build);
    var w7: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w7.close();
    w7.inject(.{ .text = .init("size") });
    try ui.run(testing.io, &w7, &app, App.build);
    try testing.expect(find(&ui, .list_item, "Appearance \u{203a} Text size") != null);
    var w8: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w8.close();
    w8.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w8, &app, App.build);
    try testing.expect(find(&ui, .combobox, "Text size").?.state.focused);
}

test "widgets: a search finds rows that are hidden: one in a closed expander opens it, one on a sub-page pushes it; each focused" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{ .prefs_open = true, .gpa = gpa };
    defer app.deinit();
    for ([_][]const u8{ "hidden files", "proxy" }, [_][]const u8{ "Show hidden files", "Use a proxy" }) |query, row| {
        var w1: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer w1.close();
        try ui.run(testing.io, &w1, &app, App.build);
        var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer w2.close();
        click(&w2, find(&ui, .search_input, "Search Preferences").?.bounds);
        w2.inject(.{ .text = .init(query) });
        try ui.run(testing.io, &w2, &app, App.build);
        var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer w3.close();
        w3.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
        w3.advance(500);
        try ui.run(testing.io, &w3, &app, App.build);
        try testing.expect(find(&ui, .@"switch", row).?.state.focused);
    }
}

test "widgets: changing a setting shows an info bar asking to restart; Restart takes it away" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{ .prefs_open = true, .prefs = .{ .page = 1 }, .advanced = true, .gpa = gpa };
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(find(&ui, .status, restart_message) == null);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, find(&ui, .@"switch", "Show hidden files").?.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    try ui.run(testing.io, &w3, &app, App.build);
    const bar = find(&ui, .status, restart_message) orelse return error.NoInfoBar;
    // What was below moved down under it.
    try testing.expect(find(&ui, .button, "Advanced").?.bounds.y >= bar.bounds.y + bar.bounds.h);
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    click(&w4, find(&ui, .button, "Restart").?.bounds);
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expect(!app.restart);
    var w5: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w5.close();
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expect(find(&ui, .status, restart_message) == null);
}

test "widgets: the popup's items fit inside it, at any scale" {
    const gpa = testing.allocator;
    for ([_]f32{ 1, 2 }) |scale| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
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
    w2.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(2, app.file);
    try testing.expect(app.open[2]);
    try testing.expect(find(&ui, .label, "list.zig") != null);
    // Left on it closes it again.
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    w3.inject(.{ .key = .{ .sym = .left, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(!app.open[2]);
    // Left again, on a closed folder: up to its parent, "ui".
    var w4: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w4.close();
    w4.inject(.{ .key = .{ .sym = .left, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expectEqual(1, app.file);
    // Right on an open folder: into its first child.
    var w5: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w5.close();
    w5.inject(.{ .key = .{ .sym = .right, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expectEqual(2, app.file);
    // Enter opens "widgets" and Down, in the same frame, selects the row
    // after it then: "editor", which stays selected as rows move under it.
    var w6: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w6.close();
    w6.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    w6.inject(.{ .key = .{ .sym = .down, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w6, &app, App.build);
    try testing.expect(app.open[2]);
    try testing.expectEqualStrings("editor", files[app.file].name);
    try testing.expect(find(&ui, .label, "editor") != null);
}

test "widgets: the Table tab: a grid; a click on Size sorts the rows by it" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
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

test "widgets: Clear, a destructive outline button, is red and disabled until there are presses, then zeroes them; the sidebar has a tone of its own" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{ .clicks = 2 };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const clear = find(&ui, .button, "Clear") orelse return error.NoClear;
    try testing.expect(!clear.state.disabled);
    // Its edge is red (more red than green or blue, as no other
    // control is): an outline.
    const px = w.bitmap().pixels[@as(usize, @intFromFloat(clear.bounds.y)) * 720 + @as(usize, @intFromFloat(clear.bounds.x + clear.bounds.w / 2))];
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

test "widgets: laid out at any scale: menu bar on top, status bar at the bottom, controls in their panel, the preview's text under its row" {
    const gpa = testing.allocator;
    for ([_]f32{ 1, 2 }) |scale| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        var app: App = .{ .working = true };
        const width = 720 * scale;
        const height = 480 * scale;
        var w: zui.headless.Window = try .open(gpa, @intFromFloat(width), @intFromFloat(height), scale);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        const menu = find(&ui, .menubar, "Menu").?.bounds;
        const status = find(&ui, .status, "").?.bounds;
        try testing.expectEqual(zui.DrawList.Rect{ .x = 0, .y = 0, .w = width, .h = menu.h }, menu);
        try testing.expectEqual(zui.DrawList.Rect{ .x = 0, .y = height - status.h, .w = width, .h = status.h }, status);
        // Every control of the sidebar inside it, one under the other.
        const controls = for (ui.semantics, 0..) |n, i| {
            if (n.role == .group and std.mem.eql(u8, n.label, "Controls")) break i;
        } else return error.NoControls;
        const side = ui.semantics[controls].bounds;
        try testing.expect(side.y >= menu.y + menu.h and side.y + side.h <= status.y);
        var below: f32 = side.y;
        for (ui.semantics) |n| if (n.parent == @as(u32, @intCast(controls))) {
            try testing.expect(n.bounds.x >= side.x and n.bounds.x + n.bounds.w <= side.x + side.w);
            try testing.expect(n.bounds.y >= below - 1 and n.bounds.y + n.bounds.h <= side.y + side.h);
            below = n.bounds.y;
        };
        // The preview's row: the Insert button, Working, the ring, the
        // spinner and the bar, centred on one line; the text right under
        // it, as high as its lines.
        const insert = find(&ui, .button, "Insert…").?.bounds;
        const working = find(&ui, .toggle_button, "Working").?.bounds;
        const bar = find(&ui, .progressbar, "Working").?.bounds;
        try testing.expectEqual(insert.y, working.y);
        try testing.expect(working.x > insert.x + insert.w);
        try testing.expectApproxEqAbs(insert.y + insert.h / 2, bar.y + bar.h / 2, 1);
        const text = for (ui.semantics) |n| {
            if (n.role == .label and std.mem.startsWith(u8, n.label, "Pressed")) break n.bounds;
        } else return error.NoText;
        try testing.expectEqual(insert.x, text.x);
        try testing.expectEqual(insert.y + insert.h + @round(zui.Theme.dark.spacing.sm * scale), text.y);
        try testing.expect(text.h < 4 * insert.h);
    }

    // Too small for anything: nothing is less than empty.
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{ .working = true, .menu_open = true, .about_open = true };
    var w: zui.headless.Window = try .open(gpa, 60, 40, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    for (ui.semantics) |n| try testing.expect(n.bounds.w >= 0 and n.bounds.h >= 0);
}

test "widgets: the window's own theme, not the desktop's, under the sidebar's and Clear's styles: no contrast warnings" {
    const gpa = testing.allocator;
    // A light desktop with the example's dark choice, and the other way.
    for ([_]bool{ false, true }) |light| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        ui.theme = if (light) zui.Theme.dark else zui.Theme.light; // the desktop's
        var app: App = .{ .clicks = 2, .light = light };
        var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        // Styles laid over the app's theme pass the audit: none warned of.
        try testing.expectEqual(0, ui.contrast_warned.len);
    }
}

test "widgets: the Preview's document tabs close by their x and a middle click, the choice moving to a neighbour" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    app.doc = 1; // main.zig
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(find(&ui, .tab_list, "Documents") != null);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, find(&ui, .button, "Close main.zig").?.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(5, app.doc_count);
    try testing.expectEqualStrings("build.zig", app.docs[app.doc]); // the one after it
    try testing.expect(find(&ui, .tab, "main.zig") == null);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    const readme = find(&ui, .tab, "README.md").?.bounds;
    w3.inject(.{ .pointer_motion = .{ .x = readme.x + 5, .y = readme.y + 5 } });
    w3.inject(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = readme.x + 5, .y = readme.y + 5 } });
    w3.inject(.{ .pointer_button = .{ .button = .middle, .pressed = false, .x = readme.x + 5, .y = readme.y + 5 } });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqual(4, app.doc_count);
    try testing.expectEqualStrings("build.zig", app.docs[app.doc]); // still chosen, now first
    try testing.expectEqual(0, app.doc);
}

test "widgets: \"Opened\" is when the window first drew, even with Settings shown later, and labels its time" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var app: App = .{};
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    w.wall_ns = 1_000 * std.time.ns_per_s;
    try ui.run(testing.io, &w, &app, App.build);
    const first = app.opened orelse return error.TestUnexpectedResult;
    // Settings shown ten minutes on: the time is still the first frame's.
    app.tab = 5;
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    w2.wall_ns = first.ns + 600 * std.time.ns_per_s;
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(first.ns, app.opened.?.ns);
    const opened = find(&ui, .label, "Opened").?;
    const when = find(&ui, .label, "10 minutes ago").?;
    try testing.expect(opened.id != .none);
    try testing.expectEqual(opened.id, when.labelled_by);
}

test "widgets (#639): Ctrl+Plus, Ctrl+Minus and Ctrl+0 zoom the window's content; the View menu says so" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    defer app.deinit();
    const ctrl: zui.Mods = .{ .ctrl = true };
    const cases = [_]struct { key: zui.Key, mods: zui.Mods, zoom: f32 }{
        .{ .key = .equal, .mods = ctrl, .zoom = 1.1 },
        .{ .key = .equal, .mods = .{ .ctrl = true, .shift = true }, .zoom = 1.2 },
        .{ .key = .kp_add, .mods = ctrl, .zoom = 1.3 },
        .{ .key = .minus, .mods = ctrl, .zoom = 1.2 },
        .{ .key = .@"0", .mods = ctrl, .zoom = 1 },
    };
    for (cases) |c| {
        var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
        defer w.close();
        w.inject(.{ .key = .{ .sym = c.key, .code = 0, .mods = c.mods, .pressed = true } });
        try ui.run(testing.io, &w, &app, App.build);
        try testing.expectApproxEqAbs(c.zoom, ui.zoom, 0.001);
    }
}

test "widgets: File › Print… (Ctrl+P) and Export as PDF… (Ctrl+Shift+E); without a desktop each says so in a toast" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    click(&w2, find(&ui, .menuitem, "File").?.bounds);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqualStrings("Ctrl+P", (find(&ui, .menuitem, "Print…") orelse return error.NoPrint).shortcut);
    try testing.expectEqualStrings("Ctrl+Shift+E", (find(&ui, .menuitem, "Export as PDF…") orelse return error.NoExport).shortcut);
    // Both keys in one frame: a toast each (the menu closed first).
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    w3.inject(.{ .key = .{ .sym = .escape, .code = 0, .pressed = true } });
    w3.inject(.{ .key = .{ .sym = .p, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    w3.inject(.{ .key = .{ .sym = .e, .code = 0, .mods = .{ .ctrl = true, .shift = true }, .pressed = true } });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(find(&ui, .status, "Printing isn't available") != null);
    try testing.expect(find(&ui, .status, "Exporting isn't available") != null);
    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w3.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}

test "widgets: the Code tab's text on pages: a line a row within the printable area, as many pages as it takes, readable as text" {
    const gpa = testing.allocator;
    const T = struct {
        got: [2]usize = .{ 0, 0 },
        first: []u8 = &.{},
        last: []u8 = &.{},
        fn build(t: *@This(), f: *zui.Ui.Frame) !void {
            if (t.first.len > 0) return; // the first frame alone
            const one = try codePages(f, .{}, code_text);
            t.got[0] = one.len;
            var long: std.ArrayList(u8) = .empty;
            defer long.deinit(f.arena);
            for (0..200) |i| try long.print(f.arena, "line {d}\n", .{i});
            const many = try codePages(f, .{}, long.items);
            t.got[1] = many.len;
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            try zui.pdf_writer.write(testing.allocator, &out.writer, many, f.glyphs.?, .{});
            var d = try zui.media.pdf.Document.open(testing.allocator, out.written(), .{});
            defer d.deinit();
            t.first = try d.textOf(testing.allocator, 0);
            t.last = try d.textOf(testing.allocator, many.len - 1);
            // Within the printable area of an A4 page.
            const r = (zui.portal.print.PageSetup{}).printable();
            for (many[0].commands) |c| switch (c) {
                .glyph => |g| try testing.expect(g.x >= r.x - 1 and g.x <= r.x + r.w and g.y >= r.y and g.y <= r.y + r.h),
                else => {},
            };
        }
    };
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var t: T = .{};
    defer gpa.free(t.first);
    defer gpa.free(t.last);
    var w: zui.headless.Window = try .open(gpa, 100, 100, 1);
    defer w.close();
    try ui.run(testing.io, &w, &t, T.build);
    try testing.expectEqual(1, t.got[0]);
    try testing.expect(t.got[1] >= 2 and t.got[1] <= 5);
    try testing.expect(std.mem.startsWith(u8, t.first, "line 0\nline 1\n"));
    try testing.expect(std.mem.endsWith(u8, t.last, "line 199"));
}

test "widgets: File › Print…, Export as PDF… and Open Image… do nothing while their dialog or job is under way, and are disabled" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    // A job printing (its dialog answered), an export's and an open's dialog up.
    var app: App = .{ .print_job = 7, .export_dialog = 8, .open_dialog = 9 };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    // Twice each in one frame: without a desktop, one heard would say so in a toast.
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    for (0..2) |_| {
        w2.inject(.{ .key = .{ .sym = .p, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
        w2.inject(.{ .key = .{ .sym = .p, .code = 0, .mods = .{ .ctrl = true }, .pressed = false } });
        w2.inject(.{ .key = .{ .sym = .e, .code = 0, .mods = .{ .ctrl = true, .shift = true }, .pressed = true } });
        w2.inject(.{ .key = .{ .sym = .e, .code = 0, .mods = .{ .ctrl = true, .shift = true }, .pressed = false } });
        w2.inject(.{ .key = .{ .sym = .o, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
        w2.inject(.{ .key = .{ .sym = .o, .code = 0, .mods = .{ .ctrl = true }, .pressed = false } });
    }
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(7, app.print_job);
    try testing.expectEqual(null, app.print_dialog);
    try testing.expectEqual(8, app.export_dialog);
    try testing.expectEqual(9, app.open_dialog);
    try testing.expect(find(&ui, .status, "Printing isn't available") == null);
    try testing.expect(find(&ui, .status, "Exporting isn't available") == null);
    var w3: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w3.close();
    click(&w3, find(&ui, .menuitem, "File").?.bounds);
    try ui.run(testing.io, &w3, &app, App.build);
    for ([_][]const u8{ "Print…", "Export as PDF…", "Open Image…" }) |label|
        try testing.expect((find(&ui, .menuitem, label) orelse return error.NoItem).state.disabled);
}

/// `App.build` hearing `answers` in its first frame, as if the desktop gave them.
const Answered = struct {
    app: *App,
    setups: []const zui.Ui.PrintSetup = &.{},
    chosen: []const zui.Ui.Chosen = &.{},
    done: bool = false,
    fn build(a: *Answered, f: *zui.Ui.Frame) !void {
        if (!a.done) {
            f.print_setups = a.setups;
            f.chosen = a.chosen;
            a.done = true;
        }
        try App.build(a.app, f);
    }
};

test "widgets: a print dialog that failed says printing failed, not that it isn't there" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{ .print_dialog = 7 };
    var a: Answered = .{ .app = &app, .setups = &.{.{ .id = 7, .result = .failed }} };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &a, Answered.build);
    try testing.expectEqual(null, app.print_dialog);
    try testing.expect(find(&ui, .status, "Printing failed") != null);
    try testing.expect(find(&ui, .status, "Printing isn't available") == null);
}

test "widgets: an export dialog that failed says so; one cancelled says nothing" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{ .export_dialog = 8 };
    var a: Answered = .{ .app = &app, .chosen = &.{.{ .id = 8, .result = .failed }} };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &a, Answered.build);
    try testing.expectEqual(null, app.export_dialog);
    try testing.expect(find(&ui, .status, "Couldn't save the PDF") != null);

    var ui2 = zui.Ui.init(gpa);
    defer ui2.deinit();
    var app2: App = .{ .export_dialog = 8 };
    var a2: Answered = .{ .app = &app2, .chosen = &.{.{ .id = 8, .result = .cancelled }} };
    var w2: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w2.close();
    try ui2.run(testing.io, &w2, &a2, Answered.build);
    try testing.expectEqual(null, app2.export_dialog);
    try testing.expect(find(&ui2, .status, "Couldn't save the PDF") == null);
}

test "widgets: an export that can't be saved says why: a folder it can't write to, a full disk" {
    try testing.expectEqualStrings("Couldn't save the PDF: the folder can't be written to", saveProblem(error.AccessDenied));
    try testing.expectEqualStrings("Couldn't save the PDF: the folder can't be written to", saveProblem(error.PermissionDenied));
    try testing.expectEqualStrings("Couldn't save the PDF: the folder can't be written to", saveProblem(error.ReadOnlyFileSystem));
    try testing.expectEqualStrings("Couldn't save the PDF: the disk is full", saveProblem(error.NoSpaceLeft));
    try testing.expectEqualStrings("Couldn't save the PDF: the disk is full", saveProblem(error.DiskQuota));
    try testing.expectEqualStrings("Couldn't save the PDF: the folder isn't there", saveProblem(error.FileNotFound));
    try testing.expectEqualStrings("Couldn't save the PDF", saveProblem(error.OutOfMemory));
    // End to end: a folder that isn't there.
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{ .export_dialog = 8 };
    var a: Answered = .{ .app = &app, .chosen = &.{.{ .id = 8, .result = .chosen, .paths = &.{"/nonexistent-zui-folder/code.pdf"} }} };
    var w: zui.headless.Window = try .open(gpa, 720, 480, 1);
    defer w.close();
    try ui.run(testing.io, &w, &a, Answered.build);
    try testing.expectEqual(null, app.export_dialog);
    try testing.expect(find(&ui, .status, "Couldn't save the PDF: the folder isn't there") != null);
}
