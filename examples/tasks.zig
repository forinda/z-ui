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
const builtin = @import("builtin");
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
    /// A file that doesn't read, or names an issue twice, is
    /// `error.Malformed`.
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
        // Two of one number: a row's issue couldn't be told apart.
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(gpa);
        for (parsed.value.issues) |it| {
            if ((try seen.getOrPut(gpa, it.number)).found_existing) return error.Malformed;
            s.issues.appendAssumeCapacity(try dupe(gpa, it));
            s.next_number = @max(s.next_number, it.number +| 1);
        }
        s.next_number = @max(s.next_number, parsed.value.next_number);
        return s;
    }

    /// Writes the issues to `dir`/`issues_name`: a new file, synced, then
    /// renamed over the old one, so a crash leaves one or the other.
    /// More than `load` reads back is `error.TooLarge`, the file left.
    pub fn save(s: *const Store, io: std.Io, dir: []const u8) !void {
        const json = try std.json.Stringify.valueAlloc(s.gpa, Saved{ .next_number = s.next_number, .issues = s.issues.items }, .{ .whitespace = .indent_2 });
        defer s.gpa.free(json);
        if (json.len > max_bytes) return error.TooLarge;
        var d = try std.Io.Dir.cwd().createDirPathOpen(io, dir, .{ .permissions = zui.paths.private_dir });
        defer d.close(io);
        var file = try d.createFileAtomic(io, issues_name, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, json);
        try file.file.sync(io);
        try file.replace(io);
        // The rename lasts once the directory is synced too (POSIX: a
        // file's sync doesn't cover its name). Windows can't sync one.
        // ponytail: a data directory made by this save isn't synced in
        // its parent; a crash then may lose the first save.
        if (builtin.os.tag != .windows) {
            // A handle that can be synced (`d`'s may be a path only).
            var sd = d.openDir(io, ".", .{ .iterate = true }) catch return;
            defer sd.close(io);
            (std.Io.File{ .handle = sd.handle, .flags = .{ .nonblocking = false } }).sync(io) catch {};
        }
    }

    /// The index of issue `number`.
    pub fn find(s: *const Store, number: u32) ?usize {
        for (s.issues.items, 0..) |it, k| if (it.number == number) return k;
        return null;
    }

    /// Takes issue `number` out, if it's there.
    fn remove(s: *Store, number: u32) void {
        var it = s.issues.orderedRemove(s.find(number) orelse return);
        free(s.gpa, &it);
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
/// The rules count characters; the fields hold bytes: room for each
/// character's UTF-8, so text past a limit is refused, not cut.
// ponytail: a character (a grapheme) of more than 4 bytes counts as more.
const max_utf8 = 4;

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
    try f.add(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface, .radius = .all(rect.h / 2) } });
    try f.add(.{ .rect = .{ .bounds = rect, .color = color.fade(0.16), .radius = .all(rect.h / 2) } });
    const d = @round(8 * s);
    const pad = @round(10 * s);
    try f.add(.{ .rect = .{ .bounds = .{ .x = rect.x + pad, .y = @round(rect.y + (rect.h - d) / 2), .w = d, .h = d }, .color = color, .radius = .all(d / 2) } });
    const x = rect.x + pad + d + @round(6 * s);
    try zui.widgets.label(f, .{ .x = x, .y = rect.y, .w = @max(0, rect.x + rect.w - x - pad), .h = rect.h }, text, .{ .role = .caption, .color = f.theme.colors.text });
}

/// The app's mark: a checklist on an accent tile `size` logical pixels
/// a side.
fn logo(f: *zui.Ui.Frame, rect: Rect) !void {
    const c = f.theme.colors;
    try f.add(.{ .rect = .{ .bounds = rect, .color = c.accent, .radius = .all(@round(rect.w * 0.24)) } });
    const inset = @round(rect.w * 0.22);
    try zui.widgets.icon(f, .{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - 2 * inset, .h = rect.h - 2 * inset }, zui.icons.lucide.list_checks, .{ .color = c.on_accent, .size = rect.w - 2 * inset });
}

/// A card: a soft shadow, the surface, a hairline edge.
fn card(f: *zui.Ui.Frame, rect: Rect) !void {
    const c = f.theme.colors;
    const r = f.theme.radii.lg * f.scale;
    try f.add(.{ .shadow = .{ .bounds = .{ .x = rect.x, .y = rect.y + @round(4 * f.scale), .w = rect.w, .h = rect.h }, .color = zui.Color.hexa(0x00000030), .blur = @round(16 * f.scale), .radius = .all(r) } });
    try f.add(.{ .rect = .{ .bounds = rect, .color = c.surface, .radius = .all(r) } });
    try f.add(.{ .border = .{ .bounds = rect, .color = c.border.fade(0.6), .width = @max(1, @round(f.scale)), .radius = .all(r) } });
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
    /// What went wrong with the files; shown in a bar.
    problem: ?Problem = null,
    problem_shown: bool = false,
    /// The name a file that didn't read was kept as.
    kept_buf: [64]u8 = undefined,
    kept_len: usize = 0,
    /// A file that didn't read and couldn't be kept aside: never
    /// written over.
    read_only: bool = false,
    config_read_only: bool = false,

    profile: P,
    has_profile: bool,
    draft: D,
    /// The issue being edited: none, a new one, or one by its number.
    editing: union(enum) { none, new, issue: u32 } = .none,

    search: Text = .empty,
    filter: usize = 0,
    /// The issue selected in the list, by number (0: none), and the
    /// order rows are in (`sort_names`).
    selected: u32 = 0,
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

    /// What went wrong with the files.
    const Problem = enum { config_unread, issues_unread, config_unsaved, issues_unsaved, undo_failed };

    /// Reads the config and the issues from their directories. A file
    /// that doesn't read is kept aside (so saving doesn't overwrite
    /// what may be put right by hand) and the app starts without it;
    /// one that can't be kept aside is never written over.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, config_dir: []const u8, data_dir: []const u8) !App {
        var problem: ?Problem = null;
        var kept_buf: [64]u8 = undefined;
        var kept: ?[]const u8 = null;
        var config_read_only = false;
        var config = zui.Settings.load(gpa, io, config_dir, config_name) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => broken: {
                problem = .config_unread;
                kept = keepAside(io, config_dir, config_name, &kept_buf) catch null;
                config_read_only = kept == null;
                break :broken try zui.Settings.init(gpa, io, config_dir, config_name);
            },
        };
        errdefer config.deinit();
        var read_only = false;
        var store = Store.load(gpa, io, data_dir) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => broken: {
                problem = .issues_unread;
                kept = keepAside(io, data_dir, issues_name, &kept_buf) catch null;
                read_only = kept == null;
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
        var app: App = .{
            .gpa = gpa,
            .io = io,
            .config_dir = config_dir,
            .data_dir = data_dir,
            .config = config,
            .store = store,
            .problem = problem,
            .problem_shown = problem != null,
            .read_only = read_only,
            .config_read_only = config_read_only,
            .profile = profile,
            .has_profile = config.getString("profile.key") != null,
            .draft = draft,
            .style = if (std.mem.eql(u8, style, "light")) 1 else if (std.mem.eql(u8, style, "dark")) 2 else 0,
            .high_contrast = config.getBool("appearance.high_contrast") orelse false,
            .reduced_motion = config.getBool("appearance.reduced_motion") orelse false,
        };
        if (kept) |k| {
            @memcpy(app.kept_buf[0..k.len], k);
            app.kept_len = k.len;
        }
        return app;
    }

    /// The bar's text for `app.problem`, in `buf`.
    pub fn problemText(app: *const App, buf: []u8) []const u8 {
        const kept = app.kept_buf[0..app.kept_len];
        return switch (app.problem orelse return "") {
            .config_unread => if (app.config_read_only) "The settings couldn't be read, nor kept aside: they won't be saved over. Move " ++ config_name ++ " away and start again." else std.fmt.bufPrint(buf, "The settings couldn't be read. They were kept as {s}; starting afresh.", .{kept}) catch "The settings couldn't be read.",
            .issues_unread => if (app.read_only) "The issues file couldn't be read, nor kept aside: nothing will be saved over it. Move " ++ issues_name ++ " away and start again." else std.fmt.bufPrint(buf, "The issues file couldn't be read. It was kept as {s}; starting empty.", .{kept}) catch "The issues file couldn't be read.",
            .config_unsaved => "The settings couldn't be saved. Check the disk and try again.",
            .issues_unsaved => "The issues couldn't be saved: nothing changed. Check the disk and try again.",
            .undo_failed => "The issue couldn't be put back. Try Undo again.",
        };
    }

    fn report(app: *App, p: Problem) void {
        app.problem = p;
        app.problem_shown = true;
    }

    /// Ends `p`'s warning once what it was about worked; another's stays.
    fn settle(app: *App, p: Problem) void {
        if (app.problem == p) app.problem = null;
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

    /// Saves the issues; false (and a warning) when they couldn't be:
    /// the caller puts back what the file still holds.
    fn persist(app: *App) bool {
        if (app.read_only) return false;
        app.store.save(app.io, app.data_dir) catch {
            app.report(.issues_unsaved);
            return false;
        };
        app.settle(.issues_unsaved);
        return true;
    }

    /// Saves the settings; false (and a warning) when they couldn't be.
    fn saveConfig(app: *App) bool {
        if (app.config_read_only) return false;
        app.config.save() catch {
            app.report(.config_unsaved);
            return false;
        };
        app.settle(.config_unsaved);
        return true;
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "Tasks";
        // Roomier than zui's dense default, as web apps are: every
        // spacing token half again.
        try f.pushStyle(.{ .padding = 12 });
        defer f.popTheme();
        // zui draws only what's built: the window's background first.
        try f.add(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });
        if (!app.has_profile) return app.welcome(f);

        // The issue's shortcuts wait while Preferences, a modal dialog,
        // have the keyboard.
        const actions = [_]zui.Action{
            .{ .name = "new", .label = "New Issue", .shortcut = .ctrl(.n), .enabled = !app.prefs_open },
            .{ .name = "preferences", .label = "Preferences", .shortcut = .ctrl(.comma) },
            .{ .name = "save", .label = "Save Issue", .shortcut = .ctrl(.s), .enabled = app.editing != .none and !app.prefs_open },
        };
        var save_now = false;
        var new_now = false;
        for (try zui.action.dispatch(f, &actions)) |i| switch (i) {
            0 => new_now = true,
            1 => app.prefs_open = true,
            2 => save_now = true,
            else => {},
        };
        // Saved first: a new draft replaces this one only once it is.
        if (new_now and !save_now) try app.startNew(f);

        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const pad = @round(f.theme.spacing.xl * s);
        const gap = @round(f.theme.spacing.sm * s);
        const h = controlH(f);

        const area = try app.problemBar(f, f.content);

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
        try f.add(.{ .rect = .{ .bounds = .{ .x = fb.x, .y = fb.y + fb.h - @max(1, @round(s)), .w = fb.w, .h = @max(1, @round(s)) }, .color = f.theme.colors.border.fade(0.5) } });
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
        if (new_now and save_now and app.editing == .none) try app.startNew(f);

        try app.preferences(f);
        if (try w.toasts(f, @src(), &app.toasts)) |id| if (id == app.undo_toast) try app.undoDelete();
    }

    /// The form's drawer, in logical pixels.
    const drawer_w = 420;

    /// A problem with the files: a bar at the top of `area`. The rest.
    fn problemBar(app: *App, f: *zui.Ui.Frame, area: Rect) !Rect {
        if (app.problem == null) return area;
        var buf: [256]u8 = undefined;
        const msg = try f.arena.dupe(u8, app.problemText(&buf));
        const bar = try zui.widgets.infoBar(f, @src(), area, msg, &app.problem_shown, .{ .severity = .warning });
        if (!app.problem_shown) app.problem = null;
        return .{ .x = area.x, .y = area.y + bar.height, .w = area.w, .h = @max(0, area.h - bar.height) };
    }

    /// The sidebar: the app's mark, its pages, and who's using it.
    fn sidebar(app: *App, f: *zui.Ui.Frame, rect: Rect, open: usize) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const c = f.theme.colors;
        const s = f.scale;
        const pad = @round(f.theme.spacing.lg * s);
        try f.add(.{ .rect = .{ .bounds = rect, .color = c.surface } });
        try f.add(.{ .rect = .{ .bounds = .{ .x = rect.x + rect.w - @max(1, @round(s)), .y = rect.y, .w = @max(1, @round(s)), .h = rect.h }, .color = c.border.fade(0.5) } });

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
        try f.add(.{ .rect = .{ .bounds = a, .color = c.accent, .radius = .all(a.w / 2) } });
        // Each word's first character, whole (É, not half of it).
        var initials: [8]u8 = undefined;
        var n: usize = 0;
        var words = std.mem.tokenizeScalar(u8, name, ' ');
        for (0..2) |_| {
            const word = words.next() orelse break;
            const len = @min(word.len, std.unicode.utf8ByteSequenceLength(word[0]) catch 1);
            const cp = std.unicode.utf8Decode(word[0..len]) catch continue;
            n += std.unicode.utf8Encode(zui.text.case.upper(cp), initials[n..]) catch 0;
        }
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
        const area = try app.problemBar(f, f.content);
        var l: L.Layout = .init(f.arena);
        const page = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .main_align = .center, .cross_align = .center, .padding = .all(pad), .gap = @round(f.theme.spacing.lg * s) });
        const mark = try l.node(page, .{ .width = .fixed(@round(72 * s)), .height = .fixed(@round(72 * s)) });
        const title = try l.node(page, .{ .width = .fixed(width), .content = try w.labelContent(f, "Welcome to Tasks", .{ .role = .title }) });
        const text = try l.node(page, .{ .width = .fixed(width), .content = try w.labelContent(f, intro, .{ .wrap = true, .color = f.theme.colors.text_muted }) });
        const box = try l.node(page, .{ .width = .fixed(width), .height = .fixed(profileHeight(f) + 3 * pad), .padding = .all(pad) });
        const fields = try l.node(box, .{ .width = .grow, .height = .grow });
        l.solve(area);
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
        const saved = app.saveConfig();
        app.profile.finish();
        // Not saved: the values stay to try again, the bar says why.
        if (!saved) return false;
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
        // The selected issue's row; none when it isn't shown.
        const shown = for (rows, 0..) |k, i| {
            if (app.store.issues.items[k].number == app.selected) break i;
        } else null;
        var index = shown orelse 0;
        const today = f.today();
        const pad = @round(f.theme.spacing.lg * s);
        const line = @round(f.theme.text_sizes.body * s * 1.5);
        var list = try w.beginList(f, @src(), rect, rows.len, &index, .{ .label = "Issues", .row_h = 76, .none_selected = shown == null });
        while (try list.next()) |row| {
            const it = app.store.issues.items[rows[row.index]];
            const r = row.inner();
            // Quiet text, but full strength on the selected row's fill.
            const muted = if (row.selected) c.text else c.text_muted;
            // A hairline between cards.
            try f.add(.{ .rect = .{ .bounds = .{ .x = r.x + pad, .y = r.y + r.h - @max(1, @round(s)), .w = @max(0, r.w - 2 * pad), .h = @max(1, @round(s)) }, .color = c.border.fade(0.4) } });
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
                // Turning late at midnight: a frame then.
                if (it.status != .done and !late) f.redrawAt(f.nextLocalMidnight());
            } else |_| {}
            try w.timeLabel(f, @src(), .{ .x = pr.x, .y = second.y, .w = pr.w, .h = line }, time.Instant.fromEpochSeconds(it.updated) catch .{ .ns = 0 }, .{ .key = it.number, .size = f.theme.text_sizes.caption, .color = muted });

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
        if (shown != null or index != 0) app.selected = app.store.issues.items[rows[@min(index, rows.len - 1)]].number;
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
        app.selected = number;
        // Built in the frame's arena: `reset` keeps a copy of its own.
        var v: Draft = .{ .status = it.status, .priority = it.priority, .created_day = dayOf(f, it.created) };
        try v.title.appendSlice(f.arena, it.title);
        try v.description.appendSlice(f.arena, it.description);
        try v.due.appendSlice(f.arena, it.due);
        try app.draft.reset(v);
        app.editing = .{ .issue = number };
    }

    /// The issue's form on a card: a header with its actions, then its
    /// details and planning, scrolling when the drawer is too short.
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
        // Ctrl+S from a field: as Save's click would, it leaves the
        // field, so a date typed is taken (or refused) before saving.
        if (save_now) f.focus(.none);

        // The header: its title, then the actions, at the top, where a
        // toast in the window's corner never covers them.
        var hl: L.Layout = .init(f.arena);
        const head = try hl.node(.none, .{ .width = .grow, .cross_align = .center, .gap = gap });
        const head_label = try hl.node(head, .{ .width = .grow, .content = try w.labelContent(f, heading, .{ .role = .heading }) });
        const delete = if (app.editing == .issue) try hl.node(head, .{ .width = .fixed(@round(80 * s)), .height = .fixed(h) }) else null;
        const save = try hl.node(head, .{ .width = .fixed(@round(80 * s)), .height = .fixed(h) });
        const close = try hl.node(head, .{ .width = .fixed(h), .height = .fixed(h) });
        hl.solve(.{ .x = rect.x + pad, .y = rect.y + pad, .w = rect.w - 2 * pad, .h = h });

        // The fields, laid out from the top of a view under the header.
        const ctl = try w.fixedContent(f, 0, h);
        // Five lines, scrolling past them.
        const desc_content = try D.fieldContent(f, "Description", try w.fixedContent(f, 0, @round(f.theme.text_sizes.body * s * 1.5 * 5) + h / 2), .{});
        var l: L.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .padding = .{ .left = pad, .right = pad, .bottom = pad }, .gap = gap });
        const details = try l.node(col, .{ .content = try w.labelContent(f, "Details", .{ .role = .caption, .weight = .semibold }) });
        const title = try l.node(col, .{ .width = .grow, .content = try D.fieldContent(f, "Title", ctl, .{}) });
        const desc = try l.node(col, .{ .width = .grow, .content = desc_content });
        const planning = try l.node(col, .{ .content = try w.labelContent(f, "Planning", .{ .role = .caption, .weight = .semibold }) });
        const pair = try l.node(col, .{ .width = .grow, .gap = gap });
        const status = try l.node(pair, .{ .width = .grow, .content = try D.fieldContent(f, "Status", ctl, .{}) });
        const priority = try l.node(pair, .{ .width = .grow, .content = try D.fieldContent(f, "Priority", ctl, .{}) });
        const due = try l.node(col, .{ .width = .grow, .content = try D.fieldContent(f, "Due", try w.dateFieldContent(f, .{}), .{ .hint = w.date_field_hint }) });
        l.solve(.{ .x = rect.x, .y = 0, .w = rect.w, .h = 0 });
        const content_h = l.rect(col).h;
        const top = rect.y + pad + h + gap;
        const view: Rect = .{ .x = rect.x, .y = top, .w = rect.w, .h = @max(0, @min(content_h, rect.y + rect.h - top)) };
        // As tall as it is, from the top: the window's bottom corner,
        // where toasts show, stays clear while it fits.
        const box: Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = view.y + view.h - rect.y };
        try card(f, box);
        try f.beginNode(.{ .role = .group, .label = heading, .bounds = box });
        defer f.endNode();

        try w.label(f, hl.rect(head_label), heading, .{ .role = .heading });
        // Delete: a destructive action, an outline in the error color.
        if (delete) |d| if (try w.button(f, @src(), hl.rect(d), "Delete", .{ .kind = .primary, .variant = .outline, .style = .{ .colors = .{ .accent = c.invalid } } })) {
            try app.deleteIssue();
            return;
        };
        const save_pressed = try w.button(f, @src(), hl.rect(save), "Save", .{ .kind = .primary });
        if (try w.iconButton(f, @src(), hl.rect(close), zui.icons.lucide.x, "Close", .{ .variant = .flat })) {
            app.editing = .none;
            return;
        }

        const sid = f.id(@src(), 0);
        const sc = try f.state(zui.Scroll, sid);
        const bar = @round(8 * s);
        const bounds: zui.Scroll.Bounds = .{ .hit = view, .view = view, .content_w = view.w, .content_h = content_h, .step = 3 * h, .bar = bar };
        try sc.update(f, sid, bounds);
        const dy: f32 = view.y - @as(f32, @floatCast(sc.y));
        const at = struct {
            fn at(lay: *const L.Layout, n: L.Node, by: f32) Rect {
                const r = lay.rect(n);
                return .{ .x = r.x, .y = r.y + by, .w = r.w, .h = r.h };
            }
        }.at;
        const regions = if (f.input) |inp| inp.next.items.len else 0;
        try sc.begin(f, view);
        try w.label(f, at(&l, details, dy), "Details", .{ .role = .caption, .weight = .semibold });
        {
            const fld = try form.field(f, "title", .{}, at(&l, title, dy), "Title", .{});
            const typed = try w.textInput(f, @src(), fld.control, form.gpa, fld.value, .{ .max_len = 120 * max_utf8, .placeholder = "What needs doing?" });
            try form.endField(f, fld);
            if (app.focus_title) {
                f.focus(typed.id);
                app.focus_title = false;
            }
        }
        {
            const fld = try form.field(f, "description", .{}, at(&l, desc, dy), "Description", .{});
            _ = try w.textArea(f, @src(), fld.control, form.gpa, fld.value, .{ .label = "Description", .max_len = max_description * max_utf8, .placeholder = "Steps, links, what done looks like…" });
            try form.endField(f, fld);
        }
        // A line between the issue and its planning.
        const pl = at(&l, planning, dy);
        try f.add(.{ .rect = .{ .bounds = .{ .x = pl.x, .y = pl.y - @round(gap / 2), .w = rect.w - 2 * pad, .h = @max(1, @round(s)) }, .color = c.border.fade(0.5) } });
        try w.label(f, pl, "Planning", .{ .role = .caption, .weight = .semibold });
        {
            const fld = try form.field(f, "status", .{}, at(&l, status, dy), "Status", .{});
            var k: usize = @backingInt(fld.value.*);
            if (try w.dropdown(f, @src(), fld.control, &status_names, &k, .{ .label = "Status" })) fld.value.* = @fromBackingInt(@intCast(k));
            try form.endField(f, fld);
        }
        {
            const fld = try form.field(f, "priority", .{}, at(&l, priority, dy), "Priority", .{});
            var k: usize = @backingInt(fld.value.*);
            if (try w.dropdown(f, @src(), fld.control, &priority_names, &k, .{ .label = "Priority" })) fld.value.* = @fromBackingInt(@intCast(k));
            try form.endField(f, fld);
        }
        {
            // The date field reads typed words and the calendar; the
            // form keeps the date as ISO 8601 text.
            var fld = try form.field(f, "due", .{}, at(&l, due, dy), "Due", .{ .hint = w.date_field_hint });
            var date: ?time.PlainDate = time.iso.parseDate(fld.value.items) catch null;
            if ((try w.dateField(f, @src(), fld.control, &date, .{ .label = "Due", .field = &fld.field })).changed) {
                fld.value.clearRetainingCapacity();
                if (date) |d| try fld.value.print(form.gpa, "{f}", .{d});
            }
            try form.endField(f, fld);
        }
        try sc.end(f);
        // What's scrolled out takes no pointer (input isn't clipped with
        // drawing); a field the focus comes to is scrolled into view.
        if (f.input) |inp| for (inp.next.items[@min(regions, inp.next.items.len)..]) |*r| {
            if (r.id == inp.focused) {
                const up: f64 = r.rect.y - view.y;
                const below: f64 = r.rect.y + r.rect.h - (view.y + view.h);
                const y = if (up < 0) sc.y + up else if (below > 0) sc.y + @min(below, up) else sc.y;
                if (y != sc.y) {
                    sc.y = std.math.clamp(y, 0, @max(0, content_h - view.h));
                    f.redraw = true;
                }
            }
            const x0 = @max(r.rect.x, view.x);
            const y0 = @max(r.rect.y, view.y);
            r.rect = .{ .x = x0, .y = y0, .w = @max(0, @min(r.rect.x + r.rect.w, view.x + view.w) - x0), .h = @max(0, @min(r.rect.y + r.rect.h, view.y + view.h) - y0) };
        };
        try sc.bars(f, sid, bounds, f.theme.scrollbar());
        // Saved once its fields have taken this frame's input.
        if (save_pressed or save_now) try app.saveIssue(f);
    }

    /// Checks the form and, when it passes, saves the issue; one the
    /// disk didn't take stays in the form, the store as the file is.
    fn saveIssue(app: *App, f: *zui.Ui.Frame) !void {
        const form = &app.draft;
        const v = &form.values;
        // Checked as it will be stored: the title trimmed.
        const t = std.mem.trim(u8, v.title.items, " ");
        std.mem.copyForwards(u8, v.title.items, t);
        v.title.items.len = t.len;
        // A new issue is made the day it's saved, not opened.
        if (app.editing == .new) v.created_day = f.today().epochDays();
        // Every rule and check; the first field to fix gets the focus.
        if (!try form.submit(f)) return;
        defer form.finish();
        const now = f.now().epochSeconds();
        const number, const created = switch (app.editing) {
            .issue => |n| .{ n, app.store.issues.items[app.store.find(n) orelse return].created },
            else => .{ app.store.next_number, now },
        };
        // What the file holds now, to put back if it doesn't take this.
        var old: ?Issue = if (app.store.find(number)) |k| try Store.dupe(app.gpa, app.store.issues.items[k]) else null;
        defer if (old) |*o| Store.free(app.gpa, o);
        try app.store.put(.{
            .number = number,
            .title = v.title.items,
            .description = v.description.items,
            .status = v.status,
            .priority = v.priority,
            .due = v.due.items,
            .created = created,
            .updated = now,
        });
        if (app.editing == .new) app.store.next_number += 1;
        if (!app.persist()) {
            if (old) |o| try app.store.put(o) else app.store.remove(number);
            if (app.editing == .new) app.store.next_number -= 1;
            return;
        }
        // Saved: the drawer closes, the toast says so.
        app.editing = .none;
        var buf: [64]u8 = undefined;
        _ = app.toasts.show(std.fmt.bufPrint(&buf, "Saved {s}-{d}", .{ app.key(), number }) catch "Saved", .{});
    }

    /// Deletes the issue being edited; a toast offers Undo (the latest
    /// delete's only). One the disk didn't take stays.
    fn deleteIssue(app: *App) !void {
        const n = switch (app.editing) {
            .issue => |n| n,
            else => return,
        };
        const k = app.store.find(n) orelse return;
        const it = app.store.issues.orderedRemove(k);
        if (!app.persist()) {
            app.store.issues.insertAssumeCapacity(k, it);
            return;
        }
        if (app.deleted) |*old| Store.free(app.gpa, old);
        app.toasts.dismiss(app.undo_toast);
        app.deleted = it;
        app.editing = .none;
        var buf: [64]u8 = undefined;
        app.undo_toast = app.toasts.show(std.fmt.bufPrint(&buf, "Deleted {s}-{d}", .{ app.key(), n }) catch "Deleted", .{ .action = "Undo" });
    }

    /// Puts the issue last deleted back. One that couldn't be (no
    /// memory, the disk) is kept, Undo offered again.
    fn undoDelete(app: *App) !void {
        const it = app.deleted orelse return;
        put: {
            app.store.put(it) catch break :put;
            if (!app.persist()) {
                app.store.remove(it.number);
                break :put;
            }
            app.settle(.undo_failed);
            Store.free(app.gpa, &app.deleted.?);
            app.deleted = null;
            return;
        }
        if (app.problem != .issues_unsaved) app.report(.undo_failed);
        app.undo_toast = app.toasts.show("Couldn't put it back", .{ .action = "Undo" });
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
                    _ = app.saveConfig();
                    app.restyle();
                }
                if (try g.switchRow(@src(), "High contrast", &app.high_contrast, .{})) {
                    try app.config.setBool("appearance.high_contrast", app.high_contrast);
                    _ = app.saveConfig();
                    app.restyle();
                }
                if (try g.switchRow(@src(), "Reduce motion", &app.reduced_motion, .{})) {
                    try app.config.setBool("appearance.reduced_motion", app.reduced_motion);
                    _ = app.saveConfig();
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

/// The local day (days since 1970) of a time in seconds since 1970: as
/// `today` counts it, so an issue's day doesn't move when it's edited.
fn dayOf(f: *const zui.Ui.Frame, seconds: i64) i32 {
    const at: time.ZonedDateTime = .{ .instant = time.Instant.fromEpochSeconds(seconds) catch .{ .ns = 0 }, .zone = f.zone() };
    return at.local().date.epochDays();
}

/// How many files that didn't read are kept, each under a name of its
/// own: `issues.json.broken`, then `.broken-2`...
const max_kept_aside = 9;

/// Renames `name` in `dir`, a file that doesn't read, to the first of
/// its `.broken` names not taken (never over an earlier one): that name,
/// in `buf`. Every name taken is `error.PathAlreadyExists`.
fn keepAside(io: std.Io, dir: []const u8, name: []const u8, buf: []u8) ![]const u8 {
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    for (1..max_kept_aside + 1) |k| {
        const to = if (k == 1) try std.fmt.bufPrint(buf, "{s}.broken", .{name}) else try std.fmt.bufPrint(buf, "{s}.broken-{d}", .{ name, k });
        std.Io.Dir.renamePreserve(d, name, d, to, io) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return e,
        };
        return to;
    }
    return error.PathAlreadyExists;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    // One Tasks a session: a second launch brings the first to the
    // front, so two never save over each other's issues.
    // ponytail: two sessions (or users) on one data directory still can.
    if (try ui.singleInstance(init.environ_map, app_id, &.{}) == .handed_off) return;

    var dirs = try zui.paths.dirs(gpa, init.environ_map, app_id);
    defer dirs.deinit(gpa);
    var app = try App.init(gpa, io, dirs.config, dirs.data);
    defer app.deinit();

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
    _ = app.saveConfig();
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
    /// Each step's window's size.
    size: [2]i32 = .{ 1280, 800 },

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
        h.w = try .open(testing.allocator, h.size[0], h.size[1], 1);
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
        // Two issues of one number: neither row could be told apart.
        "{\"issues\": [{\"number\": 1, \"title\": \"x\", \"created\": 0, \"updated\": 0}, {\"number\": 1, \"title\": \"y\", \"created\": 0, \"updated\": 0}]}",
    };
    for (bad) |bytes| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/" ++ issues_name, .data = bytes });
        try testing.expectError(error.Malformed, Store.load(testing.allocator, testing.io, data));
    }
}

/// A tmp dir's path from where the tests run.
fn tmpPath(buf: []u8, tmp: *const testing.TmpDir, sub: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, sub });
}

test "tasks: issues too big to read back aren't saved over the file" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const data = try tmpPath(&buf, &tmp, "data");
    try tmp.dir.createDirPath(testing.io, "data");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/" ++ issues_name, .data = "{\"issues\": []}" });
    const long: [max_description]u8 = @splat('a');
    var s: Store = .{ .gpa = gpa };
    defer s.issues.deinit(gpa); // the text is borrowed
    for (0..Store.max_bytes / max_description + 1) |k|
        try s.issues.append(gpa, .{ .number = @intCast(k + 1), .title = "t", .description = &long, .created = 0, .updated = 0 });
    try testing.expectError(error.TooLarge, s.save(testing.io, data));
    const kept = try tmp.dir.readFileAlloc(testing.io, "data/" ++ issues_name, gpa, .limited(100));
    defer gpa.free(kept);
    try testing.expectEqualStrings("{\"issues\": []}", kept);
}

test "tasks: a damaged config is kept aside too, never written over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "config");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config/" ++ config_name, .data = "= not settings" });
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    var app = try App.init(testing.allocator, testing.io, try tmpPath(&b1, &tmp, "config"), try tmpPath(&b2, &tmp, "data"));
    defer app.deinit();
    try testing.expect(app.problem != null);
    const kept = try tmp.dir.readFileAlloc(testing.io, "config/" ++ config_name ++ ".broken", testing.allocator, .limited(100));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("= not settings", kept);
}

test "tasks: a second damaged file is kept beside the first, and one that can't be kept aside is never written over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "data");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/" ++ issues_name ++ ".broken", .data = "first" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/" ++ issues_name, .data = "second" });
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const config = try tmpPath(&b1, &tmp, "config");
    const data = try tmpPath(&b2, &tmp, "data");
    {
        var app = try App.init(testing.allocator, testing.io, config, data);
        defer app.deinit();
        var pb: [256]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, app.problemText(&pb), issues_name ++ ".broken-2") != null);
        try testing.expect(!app.read_only);
    }
    const first = try tmp.dir.readFileAlloc(testing.io, "data/" ++ issues_name ++ ".broken", testing.allocator, .limited(100));
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("first", first);
    const second = try tmp.dir.readFileAlloc(testing.io, "data/" ++ issues_name ++ ".broken-2", testing.allocator, .limited(100));
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("second", second);

    // Every name taken: the file stays where it is, and nothing is
    // saved over it.
    for (3..max_kept_aside + 1) |k| {
        var nb: [64]u8 = undefined;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&nb, "data/" ++ issues_name ++ ".broken-{d}", .{k}), .data = "x" });
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/" ++ issues_name, .data = "third" });
    var app = try App.init(testing.allocator, testing.io, config, data);
    defer app.deinit();
    try testing.expect(app.read_only);
    try testing.expect(!app.persist());
    const third = try tmp.dir.readFileAlloc(testing.io, "data/" ++ issues_name, testing.allocator, .limited(100));
    defer testing.allocator.free(third);
    try testing.expectEqualStrings("third", third);
}

test "tasks: a save that fails keeps the form open, takes no number, and the warning goes once it works" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    // A file where the data directory goes: nothing can be saved.
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = h.dataDir(), .data = "" });
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    try h.press(.s, .{ .ctrl = true });
    try testing.expect(h.app.problem != null);
    try testing.expect(h.app.editing == .new);
    try testing.expectEqual(0, h.app.store.issues.items.len);
    try testing.expectEqual(1, h.app.store.next_number);
    try testing.expect(!h.has(.{ .role = .status, .label_contains = "Saved" }));

    try std.Io.Dir.cwd().deleteFile(testing.io, h.dataDir());
    try h.click(.{ .role = .button, .label = "Save" });
    try testing.expect(h.app.problem == null);
    try testing.expect(h.app.editing == .none);
    try testing.expectEqual(1, h.app.store.issues.items[0].number);
}

test "tasks: the issue's shortcuts wait while Preferences are open" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Half written");
    try h.press(.comma, .{ .ctrl = true });
    try h.press(.n, .{ .ctrl = true });
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqualStrings("Half written", h.app.draft.values.title.items);
    try testing.expectEqual(0, h.app.store.issues.items.len);
}

test "tasks: Ctrl+S and Ctrl+N in one frame save the draft, then start the next" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    const w = try h.window();
    zui.testing.press(w, .s, .{ .ctrl = true });
    zui.testing.press(w, .n, .{ .ctrl = true });
    try h.run();
    try testing.expectEqual(1, h.app.store.issues.items.len);
    try testing.expectEqualStrings("Write the tutorial", h.app.store.issues.items[0].title);
    try testing.expect(h.app.editing == .new);
    try testing.expectEqual(0, h.app.draft.values.title.items.len);
}

test "tasks: every field of the form is in reach at 800 by 600" {
    const h = try Harness.create(true);
    defer h.destroy();
    h.size = .{ 800, 600 };
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    // Below the drawer's fold: the focus (Tab, a screen reader) brings
    // it into view.
    zui.testing.focus(&h.ui, try h.one(.{ .role = .text_input, .label = "Due" }));
    _ = try h.window();
    try h.run();
    const due = try h.one(.{ .role = .text_input, .label = "Due" });
    try testing.expect(!due.state.clipped);
    try testing.expect(due.bounds.y + due.bounds.h <= 600);
}

test "tasks: initials are whole characters" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.app.config.setString("profile.name", "élodie ünal");
    try h.run();
    try testing.expect(h.has(.{ .role = .label, .label = "ÉÜ" }));
}

test "tasks: a profile that can't be saved says so and stays to try again" {
    const h = try Harness.create(false);
    defer h.destroy();
    try h.run();
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = h.configDir(), .data = "" });
    try h.fill(.{ .role = .text_input, .label = "Name" }, "Ada Lovelace");
    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada@example.org");
    try h.fill(.{ .role = .text_input, .label = "Key" }, "ZUI");
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(!h.app.has_profile);
    try testing.expect(h.has(.{ .role = .alert, .label_contains = "settings couldn't be saved" }));
    try testing.expectEqualStrings("Ada Lovelace", h.app.profile.values.name.items);

    try std.Io.Dir.cwd().deleteFile(testing.io, h.configDir());
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(h.app.has_profile);
}

test "tasks: the selected row is the issue's, whatever the filter shows" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    // Newest first: ZUI-2 on the first row.
    try h.click(.{ .role = .label, .label = "ZUI-2" });
    try h.click(.{ .role = .button, .label = "Close" });
    try h.click(.{ .role = .tab, .label = "Open" });
    const list = try h.one(.{ .role = .list, .label = "Issues" });
    const found = try Finder.of(&h.ui).within(list).all(testing.allocator, .{ .state = .{ .selected = true } });
    defer testing.allocator.free(found);
    // ZUI-2 is done, not shown: no row of ZUI-1 is selected for it.
    try testing.expectEqual(0, found.len);
    try testing.expectEqual(2, h.app.selected);
}

test "tasks: a card due tomorrow turns late at midnight" {
    const h = try Harness.create(true);
    defer h.destroy();
    const ten_days_ago = @divFloor(Harness.noon, std.time.ns_per_s) - 10 * std.time.s_per_day;
    try h.app.store.put(.{ .number = 1, .title = "Soon", .due = "2026-12-10", .created = @intCast(ten_days_ago), .updated = @intCast(ten_days_ago) });
    h.app.store.next_number = 2;
    try h.run();
    const midnight: i96 = @as(i96, 20797) * std.time.s_per_day * std.time.ns_per_s;
    try testing.expect(h.w.?.wall_timer.? <= midnight);
}

test "tasks: an issue made late in the evening keeps its day when edited" {
    // Off Linux the local zone is UTC, whatever TZ says.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const h = try Harness.create(true);
    defer h.destroy();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TZ", "EST5");
    try h.ui.loadLocalZone(&env);
    // 23:30 on 9 December in New York: 04:30 on the 10th in UTC.
    h.wall = Harness.noon + (16 * std.time.s_per_hour + 30 * std.time.s_per_min) * std.time.ns_per_s;
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Late one");
    try h.fill(.{ .role = .text_input, .label = "Due" }, "2026-12-09");
    try h.press(.enter, .{});
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(1, h.app.store.issues.items.len);
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Late one, edited");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqualStrings("Late one, edited", h.app.store.issues.items[0].title);
}

test "tasks: a title past its limit in characters is refused, not cut" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    var lb: [121 * 2]u8 = undefined;
    for (0..121) |k| @memcpy(lb[2 * k ..][0..2], "é");
    const long: []const u8 = &lb;
    try h.fill(.{ .role = .text_input, .label = "Title" }, long);
    try testing.expectEqualStrings(long, h.app.draft.values.title.items);
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(0, h.app.store.issues.items.len);
    try testing.expect(h.has(.{ .role = .alert, .label = "At most 120 characters." }));
}

test "tasks: Ctrl+S takes the date typed, or refuses it, without Enter" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    try h.fill(.{ .role = .text_input, .label = "Due" }, "not a date");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(0, h.app.store.issues.items.len);
    try h.fill(.{ .role = .text_input, .label = "Due" }, "tomorrow");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(1, h.app.store.issues.items.len);
    try testing.expectEqualStrings("2026-12-10", h.app.store.issues.items[0].due);
}

test "tasks: a new issue saved after midnight is checked against the day it's saved" {
    const h = try Harness.create(true);
    defer h.destroy();
    h.wall = Harness.noon + (11 * std.time.s_per_hour + 59 * std.time.s_per_min) * std.time.ns_per_s;
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    try h.fill(.{ .role = .text_input, .label = "Due" }, "2026-12-09");
    try h.press(.enter, .{});
    h.wall += 2 * std.time.ns_per_min;
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(0, h.app.store.issues.items.len);
    try testing.expect(h.has(.{ .role = .alert, .label = "Can't be before the issue was made." }));
}

test "tasks: a title is checked as it will be saved, spaces trimmed" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, " ab ");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(0, h.app.store.issues.items.len);
    try testing.expect(h.has(.{ .role = .alert, .label = "At least 3 characters." }));
    try h.fill(.{ .role = .text_input, .label = "Title" }, " abc ");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqualStrings("abc", h.app.store.issues.items[0].title);
}

test "tasks: only the latest delete offers Undo, and an Undo that fails keeps the issue to try again" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try h.click(.{ .role = .button, .label = "Delete" });
    try h.click(.{ .role = .label, .label = "ZUI-2" });
    try h.click(.{ .role = .button, .label = "Delete" });
    try testing.expectEqual(1, try h.count(.{ .role = .button, .label = "Undo" }));

    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    h.app.store.gpa = failing.allocator();
    try h.app.undoDelete();
    h.app.store.gpa = testing.allocator;
    try testing.expect(h.app.deleted != null);
    try testing.expect(h.app.problem != null);
    try h.app.undoDelete();
    try testing.expect(h.app.store.find(2) != null);
}
