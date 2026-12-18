// SPDX-License-Identifier: MIT

//! An issue tracker for one person, on zui: the website's Tasks
//! tutorial builds it step by step (https://zui.forinda.org/tutorials/tasks).
//!
//! - A first run that asks who you are, centred under the app's mark
//!   (`zui.Form`: name, email, a key like ZUI that numbers the issues
//!   ZUI-1, ZUI-2...), kept in the app's config file (`zui.Settings`).
//! - A sidebar (the mark, the pages, who's using it) beside the issues
//!   as cards (`widgets.beginList`): status pills, priority, when each
//!   is due and was updated ("2 hours ago": `widgets.timeLabel`);
//!   filtered by tabs (All, Open, Done), searched and sorted.
//! - An issue's form in a drawer sliding in beside them: title, a long
//!   description, status, priority and a due date typed as words ("next
//!   fri") or picked (`widgets.dateField`); rules per field and a check
//!   across fields (the due date can't come before the issue was made:
//!   `zui.time`).
//! - Issues saved as JSON in the app's data directory, written whole to
//!   a new file and renamed over the old (never half written); a file
//!   that doesn't read is kept aside, not overwritten.
//! - Preferences (Ctrl+,): the style (follow the desktop, light, dark),
//!   high contrast, reduced motion, and the profile again; the window's
//!   size remembered (`zui.WindowState`).
//!
//! `zig build tasks` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");
const time = zui.time;

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

/// The app's id: its directories' name and the desktop's name for it.
const app_id = "org.zui.Tasks";
/// The config file (profile, appearance, window) and the issues' file.
const config_name = "settings.toml";
const issues_name = "issues.json";

const Text = std.ArrayList(u8);

pub const Status = enum { todo, in_progress, done };
const status_names = [_][]const u8{ "To do", "In progress", "Done" };
pub const Priority = enum { low, medium, high };
const priority_names = [_][]const u8{ "Low", "Medium", "High" };

// ---------------------------------------------------------------------
// The data: issues, and the file they're kept in.

/// One issue, as kept and saved.
pub const Issue = struct {
    number: u32,
    title: []const u8,
    description: []const u8 = "",
    status: Status = .todo,
    priority: Priority = .medium,
    /// The due date as ISO 8601 ("2026-12-18"), empty for none.
    due: []const u8 = "",
    /// When it was made and last changed, in seconds since 1970.
    created: i64,
    updated: i64,
};

/// What the file holds.
const Saved = struct {
    version: u32 = 1,
    next_number: u32 = 1,
    issues: []const Issue = &.{},
};

/// The issues, each one's text owned (allocated with `gpa`).
pub const Store = struct {
    gpa: std.mem.Allocator,
    issues: std.ArrayList(Issue) = .empty,
    next_number: u32 = 1,

    /// The most a file may be: far past any one person's issues.
    const max_bytes = 16 << 20;

    pub fn deinit(s: *Store) void {
        for (s.issues.items) |*it| free(s.gpa, it);
        s.issues.deinit(s.gpa);
    }

    fn free(gpa: std.mem.Allocator, it: *Issue) void {
        gpa.free(it.title);
        gpa.free(it.description);
        gpa.free(it.due);
    }

    /// `it` with its text copied into `gpa`.
    fn dupe(gpa: std.mem.Allocator, it: Issue) !Issue {
        var out = it;
        out.title = try gpa.dupe(u8, it.title);
        errdefer gpa.free(out.title);
        out.description = try gpa.dupe(u8, it.description);
        errdefer gpa.free(out.description);
        out.due = try gpa.dupe(u8, it.due);
        return out;
    }

    /// The issues in `dir`/`issues_name`: none when there's no file.
    /// A file that doesn't read is `error.Malformed`.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) !Store {
        var s: Store = .{ .gpa = gpa };
        errdefer s.deinit();
        var d = std.Io.Dir.cwd().openDir(io, dir, .{}) catch |e| switch (e) {
            error.FileNotFound => return s,
            else => return e,
        };
        defer d.close(io);
        const bytes = d.readFileAlloc(io, issues_name, gpa, .limited(max_bytes)) catch |e| switch (e) {
            error.FileNotFound => return s,
            error.StreamTooLong => return error.Malformed,
            else => return e,
        };
        defer gpa.free(bytes);
        // Untrusted: std.json checks it against `Saved`, any field
        // missing or of the wrong type an error.
        const parsed = std.json.parseFromSlice(Saved, gpa, bytes, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
        defer parsed.deinit();
        try s.issues.ensureTotalCapacity(gpa, parsed.value.issues.len);
        for (parsed.value.issues) |it| {
            s.issues.appendAssumeCapacity(try dupe(gpa, it));
            s.next_number = @max(s.next_number, it.number +| 1);
        }
        s.next_number = @max(s.next_number, parsed.value.next_number);
        return s;
    }

    /// Writes the issues to `dir`/`issues_name`: a new file, synced, then
    /// renamed over the old one, so a crash leaves one or the other.
    pub fn save(s: *const Store, io: std.Io, dir: []const u8) !void {
        const json = try std.json.Stringify.valueAlloc(s.gpa, Saved{ .next_number = s.next_number, .issues = s.issues.items }, .{ .whitespace = .indent_2 });
        defer s.gpa.free(json);
        var d = try std.Io.Dir.cwd().createDirPathOpen(io, dir, .{ .permissions = zui.paths.private_dir });
        defer d.close(io);
        var file = try d.createFileAtomic(io, issues_name, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, json);
        try file.file.sync(io);
        try file.replace(io);
    }

    /// The index of issue `number`.
    pub fn find(s: *const Store, number: u32) ?usize {
        for (s.issues.items, 0..) |it, k| if (it.number == number) return k;
        return null;
    }

    /// Puts `it` in (its text copied), replacing the issue of its number.
    fn put(s: *Store, it: Issue) !void {
        const copy = try dupe(s.gpa, it);
        if (s.find(it.number)) |k| {
            free(s.gpa, &s.issues.items[k]);
            s.issues.items[k] = copy;
        } else {
            var c = copy;
            errdefer free(s.gpa, &c);
            try s.issues.append(s.gpa, c);
        }
    }
};

// ---------------------------------------------------------------------
// The forms: the profile, and an issue being edited.

/// The person using the app.
pub const Profile = struct {
    name: Text = .empty,
    email: Text = .empty,
    /// The issues' prefix: 2 to 5 capital letters.
    key: Text = .empty,
};
const P = zui.Form(Profile);

/// A key is 2 to 5 capital letters (ZUI, WEB).
fn isKey(_: ?*const anyopaque, v: []const u8) bool {
    if (v.len < 2 or v.len > 5) return false;
    for (v) |c| if (!std.ascii.isUpper(c)) return false;
    return true;
}

const profile_rules = [_]P.PathRules{
    P.rule("name", &.{ .required, .maxLen(60) }),
    P.rule("email", &.{ .required, .maxLen(254), .email }),
    P.rule("key", &.{ .required, .custom(.{ .check = isKey }, "Use 2 to 5 capital letters, like ZUI.") }),
};

/// An issue as its form edits it.
pub const Draft = struct {
    title: Text = .empty,
    description: Text = .empty,
    status: Status = .todo,
    priority: Priority = .medium,
    /// ISO 8601, empty for none: what the date field reads and writes.
    due: Text = .empty,
    /// The day it was made (days since 1970), for the check below.
    created_day: i32 = 0,
};
const D = zui.Form(Draft);

/// A description's limit, in characters: room for notes, steps and
/// links.
const max_description = 10_000;

const draft_rules = [_]D.PathRules{
    D.rule("title", &.{ .required, .minLen(3), .maxLen(120) }),
    D.rule("description", &.{.maxLen(max_description)}),
    D.rule("due", &.{.date(null, null)}),
};

/// A check across fields: the due date can't come before the issue was
/// made.
fn dueAfterCreated(v: *const Draft, issues: *D.Issues) void {
    const due = time.iso.parseDate(v.due.items) catch return; // the rule speaks
    if (due.epochDays() < v.created_day) issues.fail("due", .{}, "Can't be before the issue was made.");
}

// ---------------------------------------------------------------------
// The app.

/// The preferences dialog's pages, and the rows its search finds.
const pref_pages = [_]zui.widgets.PreferencesPage{
    .{ .name = "appearance", .title = "Appearance", .icon = zui.icons.lucide.palette, .rows = &.{
        .{ .title = "Style", .subtitle = "Follow the desktop, light or dark" },
        .{ .title = "High contrast" },
        .{ .title = "Reduce motion" },
    } },
    .{ .name = "profile", .title = "Profile", .icon = zui.icons.lucide.user, .rows = &.{
        .{ .title = "Name" },
        .{ .title = "Email" },
        .{ .title = "Key", .subtitle = "The issues' prefix" },
    } },
};
const style_names = [_][]const u8{ "Follow the desktop", "Light", "Dark" };
const filter_names = [_][]const u8{ "All", "Open", "Done" };
const sort_names = [_][]const u8{ "Newest first", "Title", "Priority", "Due date", "Last updated" };
/// The sidebar's pages: Issues, and Preferences (a dialog).
const nav_names = [_][]const u8{ "Issues", "Preferences" };
const nav_icons = [_]zui.icons.Icon{ zui.icons.lucide.list_todo, zui.icons.lucide.settings };

const Rect = zui.DrawList.Rect;

/// A control's height: 36 logical pixels, as web forms have them, over
/// zui's denser default (the text's line and a little).
// ponytail: widgets that size themselves (the date field) keep zui's;
// a theme token for it is #841.
fn controlH(f: *const zui.Ui.Frame) f32 {
    return @max(zui.widgets.controlHeight(f), @round(36 * f.scale));
}

/// A status's color: the dot in its pill (a mark, not text).
fn statusColor(f: *const zui.Ui.Frame, st: Status) zui.Color {
    const c = f.theme.colors;
    return switch (st) {
        .todo => c.text_muted,
        .in_progress => c.accent,
        // GNOME's green.
        .done => if (f.theme.scheme == .dark) .hex(0x57e389) else .hex(0x26a269),
    };
}

/// A pill: a dot of `color` and `text`, on the background tinted by it.
fn pill(f: *zui.Ui.Frame, rect: Rect, color: zui.Color, text: []const u8) !void {
    const s = f.scale;
    // Tinted over the surface, not over what's behind (a selected
    // row's fill): the text reads the same on any row.
    try f.add(.{ .rect = .{ .rect = rect, .color = f.theme.colors.surface, .radius = .all(rect.h / 2) } });
    try f.add(.{ .rect = .{ .rect = rect, .color = color.fade(0.16), .radius = .all(rect.h / 2) } });
    const d = @round(8 * s);
    const pad = @round(10 * s);
    try f.add(.{ .rect = .{ .rect = .{ .x = rect.x + pad, .y = @round(rect.y + (rect.h - d) / 2), .w = d, .h = d }, .color = color, .radius = .all(d / 2) } });
    const x = rect.x + pad + d + @round(6 * s);
    try zui.widgets.label(f, .{ .x = x, .y = rect.y, .w = @max(0, rect.x + rect.w - x - pad), .h = rect.h }, text, .{ .role = .caption, .color = f.theme.colors.text });
}

/// The app's mark: a checklist on an accent tile `size` logical pixels
/// a side.
fn logo(f: *zui.Ui.Frame, rect: Rect) !void {
    const c = f.theme.colors;
    try f.add(.{ .rect = .{ .rect = rect, .color = c.accent, .radius = .all(@round(rect.w * 0.24)) } });
    const inset = @round(rect.w * 0.22);
    try zui.widgets.icon(f, .{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - 2 * inset, .h = rect.h - 2 * inset }, zui.icons.lucide.list_checks, .{ .color = c.on_accent, .size = rect.w - 2 * inset });
}

/// A card: a soft shadow, the surface, a hairline edge.
fn card(f: *zui.Ui.Frame, rect: Rect) !void {
    const c = f.theme.colors;
    const r = f.theme.radii.lg * f.scale;
    try f.add(.{ .shadow = .{ .rect = .{ .x = rect.x, .y = rect.y + @round(4 * f.scale), .w = rect.w, .h = rect.h }, .color = zui.Color.hexa(0x00000030), .blur = @round(16 * f.scale), .radius = .all(r) } });
    try f.add(.{ .rect = .{ .rect = rect, .color = c.surface, .radius = .all(r) } });
    try f.add(.{ .border = .{ .rect = rect, .color = c.border.fade(0.6), .width = @max(1, @round(f.scale)), .radius = .all(r) } });
}

/// The app's state; `build` draws a frame from it.
pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Where the config and the issues are kept (borrowed).
    config_dir: []const u8,
    data_dir: []const u8,
    config: zui.Settings,
    /// The Ui drawing it, for the theme a preference changes (set once
    /// both exist).
    ui: ?*zui.Ui = null,
    store: Store,
    /// Why the issues file couldn't be read or saved; shown in a bar.
    problem: ?[]const u8 = null,
    problem_shown: bool = false,

    profile: P,
    has_profile: bool,
    draft: D,
    /// The issue being edited: none, a new one, or one by its number.
    editing: union(enum) { none, new, issue: u32 } = .none,

    search: Text = .empty,
    filter: usize = 0,
    /// The issue row selected in the list, and the order rows are in
    /// (`sort_names`).
    selected: usize = 0,
    sort: usize = 0,
    /// The sidebar's selected page (only Issues is one: Preferences is
    /// a dialog).
    nav: usize = 0,

    prefs_open: bool = false,
    prefs: zui.widgets.Preferences = .{},
    style: usize = 0,
    high_contrast: bool = false,
    reduced_motion: bool = false,

    /// A new issue's title takes the focus in its first frame.
    focus_title: bool = false,

    toasts: zui.widgets.Toasts = .{},
    /// The issue last deleted, for Undo, and its toast.
    deleted: ?Issue = null,
    undo_toast: u32 = 0,

    /// Reads the config and the issues from their directories.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, config_dir: []const u8, data_dir: []const u8) !App {
        var config = zui.Settings.load(gpa, io, config_dir, config_name) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try zui.Settings.init(gpa, io, config_dir, config_name),
        };
        errdefer config.deinit();
        var problem: ?[]const u8 = null;
        var store = Store.load(gpa, io, data_dir) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => broken: {
                // Kept aside, so saving doesn't overwrite what may be
                // put right by hand.
                keepAside(io, data_dir) catch {};
                problem = "The issues file couldn't be read. It was kept as issues.json.broken; starting empty.";
                break :broken Store{ .gpa = gpa };
            },
        };
        errdefer store.deinit();

        var profile_values: Profile = .{};
        defer {
            profile_values.name.deinit(gpa);
            profile_values.email.deinit(gpa);
            profile_values.key.deinit(gpa);
        }
        try profile_values.name.appendSlice(gpa, config.getString("profile.name") orelse "");
        try profile_values.email.appendSlice(gpa, config.getString("profile.email") orelse "");
        try profile_values.key.appendSlice(gpa, config.getString("profile.key") orelse "");
        var profile: P = try .init(gpa, profile_values, .{ .rules = &profile_rules });
        errdefer profile.deinit();
        const draft: D = try .init(gpa, .{}, .{ .rules = &draft_rules, .checks = &.{dueAfterCreated} });

        const style = config.getString("appearance.style") orelse "system";
        return .{
            .gpa = gpa,
            .io = io,
            .config_dir = config_dir,
            .data_dir = data_dir,
            .config = config,
            .store = store,
            .problem = problem,
            .problem_shown = problem != null,
            .profile = profile,
            .has_profile = config.getString("profile.key") != null,
            .draft = draft,
            .style = if (std.mem.eql(u8, style, "light")) 1 else if (std.mem.eql(u8, style, "dark")) 2 else 0,
            .high_contrast = config.getBool("appearance.high_contrast") orelse false,
            .reduced_motion = config.getBool("appearance.reduced_motion") orelse false,
        };
    }

    pub fn deinit(app: *App) void {
        if (app.deleted) |*it| Store.free(app.gpa, it);
        app.search.deinit(app.gpa);
        app.draft.deinit();
        app.profile.deinit();
        app.store.deinit();
        app.config.deinit();
    }

    /// The style and the switches into `ui`: the theme drawn with.
    pub fn applyAppearance(app: *const App, ui: *zui.Ui) void {
        ui.follow_system = app.style == 0;
        ui.theme = switch (app.style) {
            1 => .light,
            2 => .dark,
            // The desktop's: dark or light, with its accent.
            else => t: {
                var t: zui.Theme = if (ui.system.color_scheme == .light) .light else .dark;
                if (ui.system.accent) |a| t = t.withAccent(a);
                break :t t;
            },
        };
        // Not set: the desktop's choice.
        ui.high_contrast = app.config.getBool("appearance.high_contrast");
        ui.reduced_motion = app.config.getBool("appearance.reduced_motion");
    }

    fn restyle(app: *const App) void {
        if (app.ui) |ui| app.applyAppearance(ui);
    }

    /// The profile's key ("ZUI"), the issues' prefix.
    fn key(app: *const App) []const u8 {
        return app.config.getString("profile.key") orelse "";
    }

    /// Saves the issues; a failure shows in the bar, the issues kept.
    fn persist(app: *App) void {
        app.store.save(app.io, app.data_dir) catch {
            app.problem = "The issues couldn't be saved. They're kept while the app runs; check the disk and try again.";
            app.problem_shown = true;
            return;
        };
    }

    fn saveConfig(app: *App) void {
        app.config.save() catch {
            app.problem = "The settings couldn't be saved.";
            app.problem_shown = true;
        };
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "Tasks";
        // Roomier than zui's dense default, as web apps are: every
        // spacing token half again.
        try f.pushStyle(.{ .padding = 12 });
        defer f.popTheme();
        // zui draws only what's built: the window's background first.
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });
        if (!app.has_profile) return app.welcome(f);

        const actions = [_]zui.Action{
            .{ .name = "new", .label = "New Issue", .shortcut = .ctrl(.n) },
            .{ .name = "preferences", .label = "Preferences", .shortcut = .ctrl(.comma) },
            .{ .name = "save", .label = "Save Issue", .shortcut = .ctrl(.s), .enabled = app.editing != .none },
        };
        var save_now = false;
        for (try zui.action.dispatch(f, &actions)) |i| switch (i) {
            0 => try app.startNew(f),
            1 => app.prefs_open = true,
            2 => save_now = true,
            else => {},
        };

        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const pad = @round(f.theme.spacing.xl * s);
        const gap = @round(f.theme.spacing.sm * s);
        const h = controlH(f);

        // A problem with the files: a bar over the rest.
        var area = f.content;
        if (app.problem) |msg| {
            const bar = try w.infoBar(f, @src(), area, msg, &app.problem_shown, .{ .severity = .warning });
            area.y += bar.height;
            area.h = @max(0, area.h - bar.height);
            if (!app.problem_shown) app.problem = null;
        }

        var open: usize = 0;
        for (app.store.issues.items) |it| open += @intFromBool(it.status != .done);
        const counts = try std.fmt.allocPrint(f.arena, "{d} open · {d} done", .{ open, app.store.issues.items.len - open });

        // The issue's form slides in from the right while one is edited.
        const drawer_t: f32 = if (app.editing == .none) 0 else try f.animateFrom(f.id(@src(), 0), 0, 1, zui.animate.transition);

        // A sidebar; beside it a header, a bar of filters, and the issues
        // with the form's drawer.
        var l: L.Layout = .init(f.arena);
        const window = try l.node(.none, .{ .width = .grow, .height = .grow });
        const side = try l.node(window, .{ .width = .fixed(@round(232 * s)), .height = .grow });
        const page = try l.node(window, .{ .dir = .column, .width = .grow, .height = .grow, .padding = .all(pad), .gap = @round(f.theme.spacing.lg * s) });
        const header = try l.node(page, .{ .width = .grow, .gap = gap, .cross_align = .center });
        const heading = try l.node(header, .{ .dir = .column, .width = .grow });
        const title = try l.node(heading, .{ .content = try w.labelContent(f, "Issues", .{ .role = .title }) });
        const sub = try l.node(heading, .{ .content = try w.labelContent(f, counts, .{ .role = .caption }) });
        const search = try l.node(header, .{ .width = .fixed(@round(280 * s)), .height = .fixed(h) });
        const new = try l.node(header, .{ .width = .fixed(@round(120 * s)), .height = .fixed(h) });
        const bar = try l.node(page, .{ .width = .grow, .gap = gap, .cross_align = .center });
        const filter = try l.node(bar, .{ .width = .fixed(@round(240 * s)), .height = .fixed(@round(h * 1.4)) });
        _ = try l.node(bar, .{ .width = .grow });
        const sort_label = try l.node(bar, .{ .content = try w.labelContent(f, "Sort by", .{ .role = .caption }) });
        const sort = try l.node(bar, .{ .width = .fixed(@round(160 * s)), .height = .fixed(h) });
        const body = try l.node(page, .{ .width = .grow, .height = .{ .kind = .grow, .min = 0 }, .gap = if (drawer_t > 0) pad else 0 });
        const list = try l.node(body, .{ .width = .grow, .height = .grow });
        const drawer = if (drawer_t > 0) try l.node(body, .{ .width = .fixed(@round(drawer_w * s * drawer_t)), .height = .grow }) else null;
        l.solve(area);

        try app.sidebar(f, l.rect(side), open);
        try w.label(f, l.rect(title), "Issues", .{ .role = .title });
        try w.label(f, l.rect(sub), counts, .{ .role = .caption });
        _ = try w.searchField(f, @src(), l.rect(search), app.gpa, &app.search, .{ .label = "Search issues", .placeholder = "Search issues" });
        if (try w.button(f, @src(), l.rect(new), "New Issue", .{ .kind = .primary })) try app.startNew(f);
        // The filter as tabs over the issues: a line under the bar, the
        // chosen tab's underline sliding along it.
        const fb = l.rect(bar);
        try f.add(.{ .rect = .{ .rect = .{ .x = fb.x, .y = fb.y + fb.h - @max(1, @round(s)), .w = fb.w, .h = @max(1, @round(s)) }, .color = f.theme.colors.border.fade(0.5) } });
        _ = try w.tabs(f, @src(), l.rect(filter), &filter_names, &app.filter, .{ .label = "Show" });
        try w.label(f, l.rect(sort_label), "Sort by", .{ .role = .caption });
        _ = try w.dropdown(f, @src(), l.rect(sort), &sort_names, &app.sort, .{ .label = "Sort by" });

        try app.issueList(f, l.rect(list));
        if (drawer) |d| {
            // Laid out at its full width from its left edge, cut to what
            // has slid in.
            const r = l.rect(d);
            try f.add(.{ .push_clip = .{ .x = r.x, .y = r.y - pad, .w = r.w + pad, .h = r.h + 2 * pad } });
            try app.issueForm(f, .{ .x = r.x, .y = r.y, .w = @round(drawer_w * s), .h = r.h }, save_now);
            try f.add(.pop_clip);
        }

        try app.preferences(f);
        if (try w.toasts(f, @src(), &app.toasts)) |id| if (id == app.undo_toast) try app.undoDelete();
    }

    /// The form's drawer, in logical pixels.
    const drawer_w = 420;

    /// The sidebar: the app's mark, its pages, and who's using it.
    fn sidebar(app: *App, f: *zui.Ui.Frame, rect: Rect, open: usize) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const c = f.theme.colors;
        const s = f.scale;
        const pad = @round(f.theme.spacing.lg * s);
        try f.add(.{ .rect = .{ .rect = rect, .color = c.surface } });
        try f.add(.{ .rect = .{ .rect = .{ .x = rect.x + rect.w - @max(1, @round(s)), .y = rect.y, .w = @max(1, @round(s)), .h = rect.h }, .color = c.border.fade(0.5) } });

        const name = app.config.getString("profile.name") orelse "";
        const email = app.config.getString("profile.email") orelse "";
        var l: L.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .padding = .all(pad), .gap = pad });
        const brand = try l.node(col, .{ .width = .grow, .gap = @round(f.theme.spacing.md * s), .cross_align = .center });
        const mark = try l.node(brand, .{ .width = .fixed(@round(32 * s)), .height = .fixed(@round(32 * s)) });
        const app_name = try l.node(brand, .{ .content = try w.labelContent(f, "Tasks", .{ .role = .heading }) });
        const nav = try l.node(col, .{ .width = .grow, .height = .fixed(@round(nav_names.len * 40 * s)) });
        _ = try l.node(col, .{ .height = .grow });
        const me = try l.node(col, .{ .width = .grow, .gap = @round(f.theme.spacing.md * s), .cross_align = .center });
        const avatar = try l.node(me, .{ .width = .fixed(@round(36 * s)), .height = .fixed(@round(36 * s)) });
        const who = try l.node(me, .{ .dir = .column, .width = .{ .kind = .grow, .min = 0 } });
        const who_name = try l.node(who, .{ .width = .grow, .content = try w.labelContent(f, name, .{ .weight = .semibold }) });
        const who_email = try l.node(who, .{ .width = .grow, .content = try w.labelContent(f, email, .{ .role = .caption }) });
        l.solve(rect);

        try logo(f, l.rect(mark));
        try w.label(f, l.rect(app_name), "Tasks", .{ .role = .heading });

        // The pages; the selection stays on Issues.
        var list = try w.beginList(f, @src(), l.rect(nav), nav_names.len, &app.nav, .{ .label = "Pages", .row_h = 40 });
        while (try list.next()) |row| {
            const r = row.inner();
            const ip = @round(10 * s);
            const isz = @round(18 * s);
            const ic: Rect = .{ .x = r.x + ip, .y = @round(r.y + (r.h - isz) / 2), .w = isz, .h = isz };
            try w.icon(f, ic, nav_icons[row.index], .{ .size = isz });
            const tx = ic.x + isz + ip;
            try w.label(f, .{ .x = tx, .y = r.y, .w = r.x + r.w - tx - ip, .h = r.h }, nav_names[row.index], .{});
            if (row.index == 0) try w.label(f, .{ .x = tx, .y = r.y, .w = r.x + r.w - tx - ip, .h = r.h }, try std.fmt.allocPrint(f.arena, "{d}", .{open}), .{ .role = .caption, .@"align" = .end });
        }
        const res = try list.end();
        if (res.pressed orelse res.activated) |k| if (k == 1) {
            app.prefs_open = true;
            app.nav = 0;
        };

        // Who's using it: initials on an accent disc.
        const a = l.rect(avatar);
        try f.add(.{ .rect = .{ .rect = a, .color = c.accent, .radius = .all(a.w / 2) } });
        var initials: [2]u8 = undefined;
        var n: usize = 0;
        var words = std.mem.tokenizeScalar(u8, name, ' ');
        while (words.next()) |word| if (n < 2) {
            initials[n] = std.ascii.toUpper(word[0]);
            n += 1;
        };
        try w.label(f, a, initials[0..n], .{ .role = .caption, .color = c.on_accent, .weight = .semibold, .@"align" = .center });
        try w.label(f, l.rect(who_name), name, .{ .weight = .semibold });
        try w.label(f, l.rect(who_email), email, .{ .role = .caption });
    }

    // -- The first run: the profile. ----------------------------------

    /// The first run: the app's mark, a welcome, and the profile on a
    /// card, all in the middle of the window.
    fn welcome(app: *App, f: *zui.Ui.Frame) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const pad = @round(f.theme.spacing.xl * s);
        const width = @round(420 * s);
        const intro = "Set up your profile to start. Your key numbers your issues: ZUI-1, ZUI-2 and on.";
        var l: L.Layout = .init(f.arena);
        const page = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .main_align = .center, .cross_align = .center, .padding = .all(pad), .gap = @round(f.theme.spacing.lg * s) });
        const mark = try l.node(page, .{ .width = .fixed(@round(72 * s)), .height = .fixed(@round(72 * s)) });
        const title = try l.node(page, .{ .width = .fixed(width), .content = try w.labelContent(f, "Welcome to Tasks", .{ .role = .title }) });
        const text = try l.node(page, .{ .width = .fixed(width), .content = try w.labelContent(f, intro, .{ .wrap = true, .color = f.theme.colors.text_muted }) });
        const box = try l.node(page, .{ .width = .fixed(width), .height = .fixed(profileHeight(f) + 3 * pad), .padding = .all(pad) });
        const fields = try l.node(box, .{ .width = .grow, .height = .grow });
        l.solve(f.content);
        try logo(f, l.rect(mark));
        try w.label(f, l.rect(title), "Welcome to Tasks", .{ .role = .title, .@"align" = .center });
        try w.label(f, l.rect(text), intro, .{ .wrap = true, .@"align" = .center, .color = f.theme.colors.text_muted });
        try card(f, l.rect(box));
        if (try app.profileFields(f, l.rect(fields), "Get Started", true)) app.has_profile = true;
    }

    fn profileHeight(f: *const zui.Ui.Frame) f32 {
        // Three fields of a label, a control and a message line, then
        // the button.
        const h = controlH(f);
        return 3 * (h * 2.4) + h + 2 * @round(f.theme.spacing.md * f.scale);
    }

    /// The profile's fields and a button saying `action` (as wide as
    /// they are when `wide`); true once they're saved.
    fn profileFields(app: *App, f: *zui.Ui.Frame, rect: Rect, action: []const u8, wide: bool) !bool {
        const w = zui.widgets;
        const L = zui.layout;
        const form = &app.profile;
        const h = controlH(f);
        const ctl = try w.fixedContent(f, 0, h);
        const Row = struct { path: []const u8, label: []const u8, hint: []const u8 = "", placeholder: []const u8 = "" };
        const rows = [_]Row{
            .{ .path = "name", .label = "Name", .placeholder = "Ada Lovelace" },
            .{ .path = "email", .label = "Email", .placeholder = "ada@example.org" },
            .{ .path = "key", .label = "Key", .hint = "2 to 5 capital letters, like ZUI.", .placeholder = "ZUI" },
        };
        var l: L.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .gap = @round(f.theme.spacing.sm * f.scale) });
        var nodes: [rows.len]L.Node = undefined;
        for (rows, &nodes) |r, *n| n.* = try l.node(col, .{ .width = .grow, .content = try P.fieldContent(f, r.label, ctl, .{ .hint = r.hint }) });
        // Room above the button as between fields, whose message lines
        // keep some below them.
        _ = try l.node(col, .{ .height = .fixed(@round(f.theme.spacing.md * f.scale)) });
        const button = try l.node(col, .{ .width = if (wide) .grow else .fixed(@round(140 * f.scale)), .height = .fixed(h) });
        l.solve(rect);
        inline for (rows, nodes, 0..) |r, n, k| {
            const fld = try form.field(f, r.path, .{}, l.rect(n), r.label, .{ .hint = r.hint });
            const typed = try w.textInput(f, @src(), fld.control, form.gpa, fld.value, .{ .key = k, .max_len = 254, .placeholder = r.placeholder });
            try form.endField(f, fld);
            if (typed.submitted) return app.saveProfile(f);
        }
        if (try w.button(f, @src(), l.rect(button), action, .{ .kind = .primary })) return app.saveProfile(f);
        return false;
    }

    fn saveProfile(app: *App, f: *zui.Ui.Frame) !bool {
        if (!try app.profile.submit(f)) return false;
        const v = &app.profile.values;
        try app.config.setString("profile.name", std.mem.trim(u8, v.name.items, " "));
        try app.config.setString("profile.email", std.mem.trim(u8, v.email.items, " "));
        try app.config.setString("profile.key", v.key.items);
        app.saveConfig();
        app.profile.finish();
        try app.profile.reset(v.*); // saved: nothing changed since
        _ = app.toasts.show("Profile saved", .{});
        return true;
    }

    // -- The issues. ----------------------------------------------------

    /// The issues the search and filter let through, sorted: indexes
    /// into the store.
    fn visible(app: *const App, arena: std.mem.Allocator) ![]usize {
        var out: std.ArrayList(usize) = .empty;
        const query = std.mem.trim(u8, app.search.items, " ");
        for (app.store.issues.items, 0..) |it, k| {
            const shown = switch (app.filter) {
                1 => it.status != .done,
                2 => it.status == .done,
                else => true,
            };
            if (!shown) continue;
            if (query.len > 0 and std.ascii.findIgnoreCase(it.title, query) == null) continue;
            try out.append(arena, k);
        }
        const By = struct {
            issues: []const Issue,
            sort: usize,
            fn less(by: @This(), a: usize, b: usize) bool {
                const x = by.issues[a];
                const y = by.issues[b];
                const order: std.math.Order = switch (by.sort) {
                    1 => std.ascii.orderIgnoreCase(x.title, y.title),
                    // Highest first.
                    2 => std.math.order(@backingInt(y.priority), @backingInt(x.priority)),
                    // Soonest first, none last; ISO dates sort as text.
                    3 => if (x.due.len == 0 or y.due.len == 0) std.math.order(@intFromBool(x.due.len == 0), @intFromBool(y.due.len == 0)) else std.mem.order(u8, x.due, y.due),
                    // Most recent first.
                    4 => std.math.order(y.updated, x.updated),
                    else => .eq,
                };
                // Ties, and Newest first: the newest first.
                return if (order == .eq) x.number > y.number else order == .lt;
            }
        };
        std.sort.pdq(usize, out.items, By{ .issues = app.store.issues.items, .sort = app.sort }, By.less);
        return out.items;
    }

    /// The issues as cards: key and title, the description's first line,
    /// status, priority, when it's due and when it last changed.
    fn issueList(app: *App, f: *zui.Ui.Frame, rect: Rect) !void {
        const w = zui.widgets;
        const c = f.theme.colors;
        const s = f.scale;
        const rows = try app.visible(f.arena);
        if (rows.len == 0) return app.empty(f, rect);
        app.selected = @min(app.selected, rows.len - 1);
        const today = f.today();
        const pad = @round(f.theme.spacing.lg * s);
        const line = @round(f.theme.text.body * s * 1.5);
        var list = try w.beginList(f, @src(), rect, rows.len, &app.selected, .{ .label = "Issues", .row_h = 76 });
        while (try list.next()) |row| {
            const it = app.store.issues.items[rows[row.index]];
            const r = row.inner();
            // Quiet text, but full strength on the selected row's fill.
            const muted = if (row.selected) c.text else c.text_muted;
            // A hairline between cards.
            try f.add(.{ .rect = .{ .rect = .{ .x = r.x + pad, .y = r.y + r.h - @max(1, @round(s)), .w = @max(0, r.w - 2 * pad), .h = @max(1, @round(s)) }, .color = c.border.fade(0.4) } });
            const top = @round(r.y + (r.h - 2 * line) / 2);
            // Right: status and priority, then due and updated.
            const right_w = @round(250 * s);
            const rx = r.x + r.w - pad - right_w;
            const pill_w = @round(118 * s);
            try pill(f, .{ .x = rx, .y = top + @round(2 * s), .w = pill_w, .h = line - @round(4 * s) }, statusColor(f, it.status), status_names[@backingInt(it.status)]);
            const pr: Rect = .{ .x = rx + pill_w + @round(12 * s), .y = top, .w = right_w - pill_w - @round(12 * s), .h = line };
            const isz = @round(16 * s);
            try w.icon(f, .{ .x = pr.x, .y = @round(pr.y + (line - isz) / 2), .w = isz, .h = isz }, switch (it.priority) {
                .high => zui.icons.lucide.chevrons_up,
                .medium => zui.icons.lucide.equal,
                .low => zui.icons.lucide.chevron_down,
            }, .{ .size = isz, .color = if (it.priority == .high) c.invalid else c.text_muted });
            try w.label(f, .{ .x = pr.x + isz + @round(6 * s), .y = pr.y, .w = @max(0, pr.w - isz - @round(6 * s)), .h = line }, priority_names[@backingInt(it.priority)], .{ .role = .caption, .color = c.text });
            const second: Rect = .{ .x = rx, .y = top + line, .w = pill_w, .h = line };
            if (time.iso.parseDate(it.due)) |due| {
                // Overdue, unless done: in the error color.
                const late = it.status != .done and due.epochDays() < today.epochDays();
                var buf: [64]u8 = undefined;
                var out: std.Io.Writer = .fixed(&buf);
                try out.writeAll("Due ");
                try time.format(&out, due, .{ .date = .medium });
                try w.label(f, second, try f.arena.dupe(u8, out.buffered()), .{ .role = .caption, .color = if (late and !row.selected) c.invalid else muted });
            } else |_| {}
            try w.timeLabel(f, @src(), .{ .x = pr.x, .y = second.y, .w = pr.w, .h = line }, time.Instant.fromEpochSeconds(it.updated) catch .{ .ns = 0 }, .{ .key = it.number, .size = f.theme.text.small, .color = muted });

            // Left: key and title, the description's first line.
            const lx = r.x + pad;
            const lw = @max(0, rx - lx - pad);
            const key_w = @round(64 * s);
            try w.label(f, .{ .x = lx, .y = top, .w = key_w, .h = line }, try std.fmt.allocPrint(f.arena, "{s}-{d}", .{ app.key(), it.number }), .{ .role = .caption, .color = muted });
            try w.label(f, .{ .x = lx + key_w, .y = top, .w = @max(0, lw - key_w), .h = line }, it.title, .{ .weight = .semibold });
            const first = std.mem.sliceTo(it.description, '\n');
            if (first.len > 0) try w.label(f, .{ .x = lx + key_w, .y = top + line, .w = @max(0, lw - key_w), .h = line }, first, .{ .role = .caption, .color = muted });
        }
        const res = try list.end();
        if (res.pressed orelse res.activated) |k| if (k < rows.len) try app.openIssue(f, app.store.issues.items[rows[k]].number);
    }

    /// No issues, or none the search and filter let through.
    fn empty(app: *App, f: *zui.Ui.Frame, rect: Rect) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const none = app.store.issues.items.len == 0;
        const head = if (none) "No issues yet" else "No issues match.";
        const text = if (none) "Track what needs doing: New Issue (Ctrl+N) makes one." else "Try other words, or show all issues.";
        var l: L.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .main_align = .center, .cross_align = .center, .gap = @round(f.theme.spacing.md * s) });
        const ic = try l.node(col, .{ .width = .fixed(@round(48 * s)), .height = .fixed(@round(48 * s)) });
        const a = try l.node(col, .{ .content = try w.labelContent(f, head, .{ .role = .heading }) });
        const b = try l.node(col, .{ .content = try w.labelContent(f, text, .{}) });
        const btn = if (none) try l.node(col, .{ .width = .fixed(@round(140 * s)), .height = .fixed(controlH(f)) }) else null;
        l.solve(rect);
        try w.icon(f, l.rect(ic), zui.icons.lucide.inbox, .{ .size = @round(48 * s), .color = f.theme.colors.text_muted });
        try w.label(f, l.rect(a), head, .{ .role = .heading, .@"align" = .center });
        try w.label(f, l.rect(b), text, .{ .color = f.theme.colors.text_muted, .@"align" = .center });
        if (btn) |n| if (try w.button(f, @src(), l.rect(n), "New Issue", .{ .key = 1 })) try app.startNew(f);
    }

    // -- An issue's form. -----------------------------------------------

    fn startNew(app: *App, f: *zui.Ui.Frame) !void {
        try app.draft.reset(.{ .created_day = f.today().epochDays() });
        app.editing = .new;
        app.focus_title = true;
    }

    fn openIssue(app: *App, f: *zui.Ui.Frame, number: u32) !void {
        const k = app.store.find(number) orelse return;
        const it = app.store.issues.items[k];
        // Built in the frame's arena: `reset` keeps a copy of its own.
        var v: Draft = .{ .status = it.status, .priority = it.priority, .created_day = dayOf(it.created) };
        try v.title.appendSlice(f.arena, it.title);
        try v.description.appendSlice(f.arena, it.description);
        try v.due.appendSlice(f.arena, it.due);
        try app.draft.reset(v);
        app.editing = .{ .issue = number };
    }

    /// The issue's form on a card: a header with its actions, then its
    /// details and planning.
    fn issueForm(app: *App, f: *zui.Ui.Frame, rect: Rect, save_now: bool) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const form = &app.draft;
        const c = f.theme.colors;
        const s = f.scale;
        const h = controlH(f);
        const gap = @round(f.theme.spacing.md * s);
        const pad = @round(f.theme.spacing.xl * s);
        const heading = switch (app.editing) {
            .issue => |n| try std.fmt.allocPrint(f.arena, "Edit {s}-{d}", .{ app.key(), n }),
            else => "New Issue",
        };
        const ctl = try w.fixedContent(f, 0, h);
        // Five lines, scrolling past them.
        const desc_content = try D.fieldContent(f, "Description", try w.fixedContent(f, 0, @round(f.theme.text.body * s * 1.5 * 5) + h / 2), .{});
        var l: L.Layout = .init(f.arena);
        // As tall as it is, from the top: the window's bottom corner,
        // where toasts show, stays clear.
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .padding = .all(pad), .gap = gap });
        const head = try l.node(col, .{ .width = .grow, .cross_align = .center, .gap = gap });
        const head_label = try l.node(head, .{ .width = .grow, .content = try w.labelContent(f, heading, .{ .role = .heading }) });
        // The actions at the top: a toast in the window's corner never
        // covers them.
        const delete = if (app.editing == .issue) try l.node(head, .{ .width = .fixed(@round(80 * s)), .height = .fixed(h) }) else null;
        const save = try l.node(head, .{ .width = .fixed(@round(80 * s)), .height = .fixed(h) });
        const close = try l.node(head, .{ .width = .fixed(h), .height = .fixed(h) });
        const details = try l.node(col, .{ .content = try w.labelContent(f, "Details", .{ .role = .caption, .weight = .semibold }) });
        const title = try l.node(col, .{ .width = .grow, .content = try D.fieldContent(f, "Title", ctl, .{}) });
        const desc = try l.node(col, .{ .width = .grow, .content = desc_content });
        const planning = try l.node(col, .{ .content = try w.labelContent(f, "Planning", .{ .role = .caption, .weight = .semibold }) });
        const pair = try l.node(col, .{ .width = .grow, .gap = gap });
        const status = try l.node(pair, .{ .width = .grow, .content = try D.fieldContent(f, "Status", ctl, .{}) });
        const priority = try l.node(pair, .{ .width = .grow, .content = try D.fieldContent(f, "Priority", ctl, .{}) });
        const due = try l.node(col, .{ .width = .grow, .content = try D.fieldContent(f, "Due", try w.dateFieldContent(f, .{}), .{ .hint = w.date_field_hint }) });
        l.solve(rect);
        const box = l.rect(col);
        try card(f, box);
        try f.beginNode(.{ .role = .group, .label = heading, .bounds = box });
        defer f.endNode();

        try w.label(f, l.rect(head_label), heading, .{ .role = .heading });
        // Delete: a destructive action, an outline in the error color.
        if (delete) |d| if (try w.button(f, @src(), l.rect(d), "Delete", .{ .kind = .primary, .variant = .outline, .style = .{ .colors = .{ .accent = c.invalid } } })) {
            try app.deleteIssue();
            return;
        };
        const save_pressed = try w.button(f, @src(), l.rect(save), "Save", .{ .kind = .primary });
        if (try w.iconButton(f, @src(), l.rect(close), zui.icons.lucide.x, "Close", .{ .variant = .flat })) {
            app.editing = .none;
            return;
        }
        try w.label(f, l.rect(details), "Details", .{ .role = .caption, .weight = .semibold });
        {
            const fld = try form.field(f, "title", .{}, l.rect(title), "Title", .{});
            const typed = try w.textInput(f, @src(), fld.control, form.gpa, fld.value, .{ .max_len = 120, .placeholder = "What needs doing?" });
            try form.endField(f, fld);
            if (app.focus_title) {
                f.focus(typed.id);
                app.focus_title = false;
            }
        }
        {
            const fld = try form.field(f, "description", .{}, l.rect(desc), "Description", .{});
            _ = try w.textArea(f, @src(), fld.control, form.gpa, fld.value, .{ .label = "Description", .max_len = max_description, .placeholder = "Steps, links, what done looks like…" });
            try form.endField(f, fld);
        }
        // A line between the issue and its planning.
        const pl = l.rect(planning);
        try f.add(.{ .rect = .{ .rect = .{ .x = pl.x, .y = pl.y - @round(gap / 2), .w = l.rect(col).w - 2 * pad, .h = @max(1, @round(s)) }, .color = c.border.fade(0.5) } });
        try w.label(f, pl, "Planning", .{ .role = .caption, .weight = .semibold });
        {
            const fld = try form.field(f, "status", .{}, l.rect(status), "Status", .{});
            var k: usize = @backingInt(fld.value.*);
            if (try w.dropdown(f, @src(), fld.control, &status_names, &k, .{ .label = "Status" })) fld.value.* = @fromBackingInt(@intCast(k));
            try form.endField(f, fld);
        }
        {
            const fld = try form.field(f, "priority", .{}, l.rect(priority), "Priority", .{});
            var k: usize = @backingInt(fld.value.*);
            if (try w.dropdown(f, @src(), fld.control, &priority_names, &k, .{ .label = "Priority" })) fld.value.* = @fromBackingInt(@intCast(k));
            try form.endField(f, fld);
        }
        {
            // The date field reads typed words and the calendar; the
            // form keeps the date as ISO 8601 text.
            var fld = try form.field(f, "due", .{}, l.rect(due), "Due", .{ .hint = w.date_field_hint });
            var date: ?time.PlainDate = time.iso.parseDate(fld.value.items) catch null;
            if ((try w.dateField(f, @src(), fld.control, &date, .{ .label = "Due", .field = &fld.field })).changed) {
                fld.value.clearRetainingCapacity();
                if (date) |d| try fld.value.print(form.gpa, "{f}", .{d});
            }
            try form.endField(f, fld);
        }
        // Saved once its fields have taken this frame's input.
        if (save_pressed or save_now) try app.saveIssue(f);
    }

    /// Checks the form and, when it passes, saves the issue.
    fn saveIssue(app: *App, f: *zui.Ui.Frame) !void {
        const form = &app.draft;
        // Every rule and check; the first field to fix gets the focus.
        if (!try form.submit(f)) return;
        const v = &form.values;
        const now = f.now().epochSeconds();
        const number, const created = switch (app.editing) {
            .issue => |n| .{ n, app.store.issues.items[app.store.find(n) orelse return].created },
            else => .{ app.store.next_number, now },
        };
        try app.store.put(.{
            .number = number,
            .title = std.mem.trim(u8, v.title.items, " "),
            .description = v.description.items,
            .status = v.status,
            .priority = v.priority,
            .due = v.due.items,
            .created = created,
            .updated = now,
        });
        if (app.editing == .new) app.store.next_number += 1;
        app.persist();
        form.finish();
        // Saved: the drawer closes, the toast says so.
        app.editing = .none;
        var buf: [64]u8 = undefined;
        _ = app.toasts.show(std.fmt.bufPrint(&buf, "Saved {s}-{d}", .{ app.key(), number }) catch "Saved", .{});
    }

    /// Deletes the issue being edited; a toast offers Undo.
    fn deleteIssue(app: *App) !void {
        const n = switch (app.editing) {
            .issue => |n| n,
            else => return,
        };
        const k = app.store.find(n) orelse return;
        if (app.deleted) |*old| Store.free(app.gpa, old);
        app.deleted = app.store.issues.orderedRemove(k);
        app.editing = .none;
        app.persist();
        var buf: [64]u8 = undefined;
        app.undo_toast = app.toasts.show(std.fmt.bufPrint(&buf, "Deleted {s}-{d}", .{ app.key(), n }) catch "Deleted", .{ .action = "Undo" });
    }

    fn undoDelete(app: *App) !void {
        var it = app.deleted orelse return;
        app.deleted = null;
        defer Store.free(app.gpa, &it);
        try app.store.put(it);
        app.persist();
    }

    // -- Preferences. ---------------------------------------------------

    fn preferences(app: *App, f: *zui.Ui.Frame) !void {
        const w = zui.widgets;
        var d = (try w.beginPreferencesDialog(f, @src(), &app.prefs_open, app.gpa, &app.prefs, &pref_pages, .{})) orelse return;
        while (try d.next()) |p| {
            const body = p.rect;
            if (std.mem.eql(u8, p.name, "appearance")) {
                var g = try w.beginPreferencesGroup(f, @src(), .{ .x = body.x, .y = body.y, .w = body.w, .h = 0 }, "", "How the window looks", .{});
                if (try g.comboRow(@src(), "Style", &style_names, &app.style, .{ .subtitle = "Follow the desktop, light or dark" })) {
                    try app.config.setString("appearance.style", switch (app.style) {
                        1 => "light",
                        2 => "dark",
                        else => "system",
                    });
                    app.saveConfig();
                    app.restyle();
                }
                if (try g.switchRow(@src(), "High contrast", &app.high_contrast, .{})) {
                    try app.config.setBool("appearance.high_contrast", app.high_contrast);
                    app.saveConfig();
                    app.restyle();
                }
                if (try g.switchRow(@src(), "Reduce motion", &app.reduced_motion, .{})) {
                    try app.config.setBool("appearance.reduced_motion", app.reduced_motion);
                    app.saveConfig();
                    app.restyle();
                }
                _ = try g.end();
            } else if (std.mem.eql(u8, p.name, "profile")) {
                _ = try app.profileFields(f, .{ .x = body.x, .y = body.y, .w = body.w, .h = profileHeight(f) }, "Save Profile", false);
            }
        }
        try w.endPreferencesDialog(f, &d);
    }
};

/// The day (days since 1970, UTC) of a time in seconds since 1970.
fn dayOf(seconds: i64) i32 {
    return @intCast(std.math.clamp(@divFloor(seconds, std.time.s_per_day), std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Renames a file that doesn't read to `issues.json.broken`.
fn keepAside(io: std.Io, dir: []const u8) !void {
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    try std.Io.Dir.rename(d, issues_name, d, issues_name ++ ".broken", io);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var dirs = try zui.paths.dirs(gpa, init.environ_map, app_id);
    defer dirs.deinit(gpa);
    var app = try App.init(gpa, io, dirs.config, dirs.data);
    defer app.deinit();

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "Tasks", null);
    defer window.close();
    try window.setAppId(app_id);
    // The size it had last time, and the desktop's style.
    if (zui.WindowState.load(&app.config)) |ws| ws.apply(&window) catch {};
    try ui.connectDesktop(init.environ_map);
    app.ui = &ui;
    app.applyAppearance(&ui);

    try ui.run(io, &window, &app, App.build);

    zui.WindowState.of(&window).save(&app.config) catch {};
    app.config.save() catch {};
}

// ---------------------------------------------------------------------
// Tests: the app on a headless window, driven through its accessibility
// tree as a person (or a screen reader) would.

const testing = std.testing;
const Headless = zui.headless.Window;
const Finder = zui.testing.Finder;

/// An app on its own config and data directories, and a window per step
/// (a headless window's run ends once nothing more is due).
const Harness = struct {
    tmp: testing.TmpDir,
    config_dir: [256]u8 = undefined,
    data_dir: [256]u8 = undefined,
    config_len: usize = 0,
    data_len: usize = 0,
    ui: zui.Ui,
    sans: zui.fonts.Sans = undefined,
    app: App = undefined,
    w: ?Headless = null,
    /// The wall clock each step's window starts at.
    wall: i96 = noon,

    /// 9 December 2026 at noon, UTC: the wall clock in every step.
    const noon: i96 = (@as(i96, 20796) * std.time.s_per_day + 12 * std.time.s_per_hour) * std.time.ns_per_s;

    fn create(profile: bool) !*Harness {
        const h = try testing.allocator.create(Harness);
        errdefer testing.allocator.destroy(h);
        h.* = .{ .tmp = testing.tmpDir(.{}), .ui = zui.Ui.init(testing.allocator) };
        h.config_len = (try std.fmt.bufPrint(&h.config_dir, ".zig-cache/tmp/{s}/config", .{h.tmp.sub_path})).len;
        h.data_len = (try std.fmt.bufPrint(&h.data_dir, ".zig-cache/tmp/{s}/data", .{h.tmp.sub_path})).len;
        try h.sans.init(&h.ui);
        if (profile) {
            var s = try zui.Settings.init(testing.allocator, testing.io, h.configDir(), config_name);
            defer s.deinit();
            try s.setString("profile.name", "Ada Lovelace");
            try s.setString("profile.email", "ada@example.org");
            try s.setString("profile.key", "ZUI");
            try s.save();
        }
        h.app = try .init(testing.allocator, testing.io, h.configDir(), h.dataDir());
        h.app.ui = &h.ui;
        h.app.applyAppearance(&h.ui);
        return h;
    }

    fn destroy(h: *Harness) void {
        if (h.w) |*w| w.close();
        h.app.deinit();
        h.ui.deinit();
        h.tmp.cleanup();
        testing.allocator.destroy(h);
    }

    fn configDir(h: *const Harness) []const u8 {
        return h.config_dir[0..h.config_len];
    }
    fn dataDir(h: *const Harness) []const u8 {
        return h.data_dir[0..h.data_len];
    }

    /// A fresh window for the next step's input.
    fn window(h: *Harness) !*Headless {
        if (h.w) |*w| w.close();
        h.w = try .open(testing.allocator, 1280, 800, 1);
        h.w.?.wall_ns = h.wall;
        return &h.w.?;
    }

    /// Builds frames until nothing more is due.
    fn run(h: *Harness) !void {
        if (h.w == null) _ = try h.window();
        try h.ui.run(testing.io, &h.w.?, &h.app, App.build);
        // What slides or fades in (the form's drawer, a bar) settles.
        h.w.?.advance(400);
        try h.ui.run(testing.io, &h.w.?, &h.app, App.build);
    }

    fn one(h: *Harness, q: zui.testing.Query) !zui.semantics.Node {
        return Finder.of(&h.ui).one(q);
    }

    /// Clicks the node `q` names (found in the last frame), then runs.
    fn click(h: *Harness, q: zui.testing.Query) !void {
        const n = try h.one(q);
        zui.testing.click(try h.window(), n);
        try h.run();
    }

    /// Clicks into the field `q` names, selects what's there and types
    /// `text` over it.
    fn fill(h: *Harness, q: zui.testing.Query, text: []const u8) !void {
        const n = try h.one(q);
        const w = try h.window();
        zui.testing.click(w, n);
        zui.testing.press(w, .a, .{ .ctrl = true });
        zui.testing.typeText(w, text);
        try h.run();
    }

    fn press(h: *Harness, k: zui.Key, mods: zui.Mods) !void {
        zui.testing.press(try h.window(), k, mods);
        try h.run();
    }

    fn count(h: *Harness, q: zui.testing.Query) !usize {
        const found = try Finder.of(&h.ui).all(testing.allocator, q);
        defer testing.allocator.free(found);
        return found.len;
    }

    fn has(h: *Harness, q: zui.testing.Query) bool {
        _ = h.one(q) catch return false;
        return true;
    }
};

test "tasks: the first run asks for a profile, checks it, and keeps it" {
    const h = try Harness.create(false);
    defer h.destroy();
    try h.run();
    try testing.expect(h.has(.{ .role = .button, .label = "Get Started" }));
    var audit = try zui.testing.audit(testing.allocator, .fromUi(&h.ui, h.w.?.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});

    // Nothing typed: each field says what it needs.
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(!h.app.has_profile);
    try testing.expectEqual(3, try h.count(.{ .role = .alert, .label = "This is required." }));

    try h.fill(.{ .role = .text_input, .label = "Name" }, "Ada Lovelace");
    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada at example");
    try h.fill(.{ .role = .text_input, .label = "Key" }, "zui");
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(h.has(.{ .role = .alert, .label = "Enter an email address, like name@example.org." }));

    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada@example.org");
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(!h.app.has_profile);
    try testing.expect(h.has(.{ .role = .alert, .label = "Use 2 to 5 capital letters, like ZUI." }));

    try h.fill(.{ .role = .text_input, .label = "Key" }, "ZUI");
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(h.app.has_profile);

    // Saved: the next launch has it.
    var s = try zui.Settings.load(testing.allocator, testing.io, h.configDir(), config_name);
    defer s.deinit();
    try testing.expectEqualStrings("ZUI", s.getString("profile.key").?);
    try testing.expectEqualStrings("Ada Lovelace", s.getString("profile.name").?);
}

test "tasks: an issue is checked, saved, numbered by the key, and there at the next launch" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try testing.expect(h.has(.{ .role = .label, .label_contains = "No issues yet" }));

    // Ctrl+N: a new issue's form; Save with no title says so.
    try h.press(.n, .{ .ctrl = true });
    try testing.expect(h.app.editing == .new);
    try h.click(.{ .role = .button, .label = "Save" });
    try testing.expectEqual(0, h.app.store.issues.items.len);
    try testing.expect(h.has(.{ .role = .alert, .label_contains = "required" }));

    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    // A due date before the issue was made: the check across fields.
    try h.fill(.{ .role = .text_input, .label = "Due" }, "yesterday");
    try h.press(.enter, .{});
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(0, h.app.store.issues.items.len);
    try testing.expect(h.has(.{ .role = .alert, .label = "Can't be before the issue was made." }));

    try h.fill(.{ .role = .text_input, .label = "Due" }, "tomorrow");
    try h.press(.enter, .{});
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(1, h.app.store.issues.items.len);
    const it = h.app.store.issues.items[0];
    try testing.expectEqual(1, it.number);
    try testing.expectEqualStrings("Write the tutorial", it.title);
    try testing.expectEqualStrings("2026-12-10", it.due);
    try testing.expect(h.has(.{ .role = .label, .label = "ZUI-1" }));

    var audit = try zui.testing.audit(testing.allocator, .fromUi(&h.ui, h.w.?.bitmap()));
    defer audit.deinit();
    // ponytail: the date field's calendar button is 19 px at scale 1
    // (#840); drop this once it's 24.
    try audit.expectAccessible(.{ .exempt = &.{.{ .rule = .target_size, .label = "Choose Date" }} });

    // The next launch reads it back.
    var again = try Store.load(testing.allocator, testing.io, h.dataDir());
    defer again.deinit();
    try testing.expectEqual(1, again.issues.items.len);
    try testing.expectEqualStrings("Write the tutorial", again.issues.items[0].title);
    try testing.expectEqual(2, again.next_number);
}

test "tasks: a damaged issues file is kept aside, not overwritten, and the app starts empty" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "data");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/" ++ issues_name, .data = "{ not json" });
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/data", .{tmp.sub_path});
    const config = try std.fmt.bufPrint(&cbuf, ".zig-cache/tmp/{s}/config", .{tmp.sub_path});
    var app = try App.init(testing.allocator, testing.io, config, data);
    defer app.deinit();
    try testing.expect(app.problem != null);
    try testing.expectEqual(0, app.store.issues.items.len);
    const kept = try tmp.dir.readFileAlloc(testing.io, "data/" ++ issues_name ++ ".broken", testing.allocator, .limited(100));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("{ not json", kept);
}

test "tasks: the style chosen in Preferences is the theme drawn with, and kept" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.comma, .{ .ctrl = true });
    try testing.expect(h.app.prefs_open);
    try h.click(.{ .role = .combobox, .label = "Style" });
    try h.click(.{ .role = .menuitem, .label = "Light" });
    try testing.expectEqual(1, h.app.style);
    try testing.expect(!h.ui.follow_system);
    try testing.expectEqual(zui.Theme.light, h.ui.theme);
    var s = try zui.Settings.load(testing.allocator, testing.io, h.configDir(), config_name);
    defer s.deinit();
    try testing.expectEqualStrings("light", s.getString("appearance.style").?);
}

/// Two issues saved through the form: "Write the tutorial" (ZUI-1) and
/// "Fix the build" (ZUI-2, done).
fn twoIssues(h: *Harness) !void {
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    try h.press(.s, .{ .ctrl = true });
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Fix the build");
    try h.click(.{ .role = .combobox, .label = "Status" });
    try h.click(.{ .role = .menuitem, .label = "Done" });
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(2, h.app.store.issues.items.len);
}

test "tasks: a title too short is refused; an issue edited keeps its number and when it was made" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    const made = h.app.store.issues.items[0].created;

    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try testing.expect(h.app.editing == .issue and h.app.editing.issue == 1);
    {
        // The row clicked is selected and focused: its text still reads.
        var audit = try zui.testing.audit(testing.allocator, .fromUi(&h.ui, h.w.?.bitmap()));
        defer audit.deinit();
        try audit.expectAccessible(.{ .exempt = &.{.{ .rule = .target_size, .label = "Choose Date" }} });
    }
    try h.fill(.{ .role = .text_input, .label = "Title" }, "ab");
    try h.press(.s, .{ .ctrl = true });
    try testing.expect(h.has(.{ .role = .alert, .label = "At least 3 characters." }));
    try testing.expectEqualStrings("Write the tutorial", h.app.store.issues.items[0].title);
    {
        // The drawer open, an error showing: still accessible.
        var audit = try zui.testing.audit(testing.allocator, .fromUi(&h.ui, h.w.?.bitmap()));
        defer audit.deinit();
        try audit.expectAccessible(.{ .exempt = &.{.{ .rule = .target_size, .label = "Choose Date" }} });
    }

    // The next day: edited, it keeps its number and when it was made.
    h.wall += std.time.ns_per_day;
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the whole tutorial");
    try h.press(.s, .{ .ctrl = true });
    const it = h.app.store.issues.items[h.app.store.find(1).?];
    try testing.expectEqualStrings("Write the whole tutorial", it.title);
    try testing.expectEqual(made, it.created);
    try testing.expect(it.updated > made);
    try testing.expectEqual(2, h.app.store.issues.items.len);
}

test "tasks: the filter and the search choose the rows" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.click(.{ .role = .tab, .label = "Open" });
    try testing.expect(h.has(.{ .role = .label, .label = "ZUI-1" }));
    try testing.expect(!h.has(.{ .role = .label, .label = "ZUI-2" }));
    try h.click(.{ .role = .tab, .label = "Done" });
    try testing.expect(!h.has(.{ .role = .label, .label = "ZUI-1" }));
    try testing.expect(h.has(.{ .role = .label, .label = "ZUI-2" }));

    try h.click(.{ .role = .tab, .label = "All" });
    try h.fill(.{ .role = .search_input, .label = "Search issues" }, "BUILD");
    try h.press(.enter, .{});
    try testing.expect(!h.has(.{ .role = .label, .label = "ZUI-1" }));
    try testing.expect(h.has(.{ .role = .label, .label = "ZUI-2" }));
    try h.fill(.{ .role = .search_input, .label = "Search issues" }, "nothing like it");
    try h.press(.enter, .{});
    try testing.expect(h.has(.{ .role = .label, .label = "No issues match." }));
}

test "tasks: a deleted issue comes back with Undo, and both are saved" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try h.click(.{ .role = .button, .label = "Delete" });
    try testing.expect(h.app.store.find(1) == null);
    {
        var saved = try Store.load(testing.allocator, testing.io, h.dataDir());
        defer saved.deinit();
        try testing.expect(saved.find(1) == null);
    }
    try h.click(.{ .role = .button, .label = "Undo" });
    try testing.expect(h.app.store.find(1) != null);
    var saved = try Store.load(testing.allocator, testing.io, h.dataDir());
    defer saved.deinit();
    try testing.expectEqualStrings("Write the tutorial", saved.issues.items[saved.find(1).?].title);
    // Numbers aren't given again: the next is still 3.
    try testing.expectEqual(3, saved.next_number);
}

test "tasks: the profile's email must be one, and Preferences edit the profile" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.comma, .{ .ctrl = true });
    try h.click(.{ .role = .list_item, .label = "Profile" });
    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada at example");
    try h.click(.{ .role = .button, .label = "Save Profile" });
    try testing.expect(h.has(.{ .role = .alert, .label_contains = "email" }));
    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada@example.com");
    try h.fill(.{ .role = .text_input, .label = "Key" }, "WEB");
    try h.click(.{ .role = .button, .label = "Save Profile" });
    var s = try zui.Settings.load(testing.allocator, testing.io, h.configDir(), config_name);
    defer s.deinit();
    try testing.expectEqualStrings("ada@example.com", s.getString("profile.email").?);
    try testing.expectEqualStrings("WEB", s.getString("profile.key").?);
}

test "tasks: an issues file that isn't the shape the app saves is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "data");
    var buf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/data", .{tmp.sub_path});
    const bad = [_][]const u8{
        "",
        "[]",
        "{\"issues\": [{\"number\": 1}]}",
        "{\"issues\": [{\"number\": -1, \"title\": \"x\", \"created\": 0, \"updated\": 0}]}",
        "{\"issues\": [{\"number\": 1, \"title\": \"x\", \"status\": \"lost\", \"created\": 0, \"updated\": 0}]}",
    };
    for (bad) |bytes| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/" ++ issues_name, .data = bytes });
        try testing.expectError(error.Malformed, Store.load(testing.allocator, testing.io, data));
    }
}
