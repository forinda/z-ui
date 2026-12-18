// SPDX-License-Identifier: MIT

//! An issue tracker for one person, on zui: the website's Tasks
//! tutorial builds it step by step (https://zui.forinda.org/tutorials/tasks).
//!
//! - A profile set up on the first run (`zui.Form`: name, email, a key
//!   like ZUI that numbers the issues ZUI-1, ZUI-2...), kept in the
//!   app's config file (`zui.Settings`).
//! - A table of issues (`widgets.beginTable`): sorted by a click on a
//!   column, filtered (All, Open, Done) and searched; when each was
//!   updated as "2 hours ago" (`widgets.timeLabel`).
//! - An issue's form beside it: title, description, status, priority
//!   and a due date typed as words ("next fri") or picked
//!   (`widgets.dateField`); rules per field and a check across fields
//!   (the due date can't come before the issue was made: `zui.time`).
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

const draft_rules = [_]D.PathRules{
    D.rule("title", &.{ .required, .minLen(3), .maxLen(120) }),
    D.rule("description", &.{.maxLen(4000)}),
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
    selection: zui.widgets.Selection = .{},
    sort: ?zui.widgets.Sort = null,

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
        const pad = @round(f.theme.spacing.lg * s);
        const gap = @round(f.theme.spacing.sm * s);
        const h = w.controlHeight(f);

        // A problem with the files: a bar over the rest.
        var area = f.content;
        if (app.problem) |msg| {
            const bar = try w.infoBar(f, @src(), area, msg, &app.problem_shown, .{ .severity = .warning });
            area.y += bar.height;
            area.h = @max(0, area.h - bar.height);
            if (!app.problem_shown) app.problem = null;
        }

        // A header, the table with the issue's form beside it, a status
        // bar.
        var l: L.Layout = .init(f.arena);
        const window = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow });
        const header = try l.node(window, .{ .width = .grow, .padding = .all(pad), .gap = gap, .cross_align = .center });
        const title = try l.node(header, .{ .content = try w.labelContent(f, "Issues", .{ .role = .title }) });
        const search = try l.node(header, .{ .width = .{ .kind = .grow, .min = @round(120 * s) }, .height = .fixed(h) });
        const filter = try l.node(header, .{ .width = .fixed(@round(220 * s)), .height = .fixed(h) });
        const new = try l.node(header, .{ .width = .fixed(@round(110 * s)), .height = .fixed(h) });
        const prefs = try l.node(header, .{ .width = .fixed(@round(120 * s)), .height = .fixed(h) });
        const body = try l.node(window, .{ .width = .grow, .height = .{ .kind = .grow, .min = 0 }, .padding = .{ .left = pad, .right = pad, .bottom = pad }, .gap = pad });
        const table = try l.node(body, .{ .width = .grow, .height = .grow });
        const panel = if (app.editing != .none) try l.node(body, .{ .width = .fixed(@round(380 * s)), .height = .grow }) else null;
        const status = try l.node(window, .{ .width = .grow, .height = .fixed(@round(f.theme.text.small * s * 2)) });
        l.solve(area);

        try w.label(f, l.rect(title), "Issues", .{ .role = .title });
        _ = try w.searchField(f, @src(), l.rect(search), app.gpa, &app.search, .{ .label = "Search issues", .placeholder = "Search issues" });
        _ = try w.segmented(f, @src(), l.rect(filter), &filter_names, &app.filter, .{ .label = "Show" });
        if (try w.button(f, @src(), l.rect(new), "New Issue", .{ .kind = .primary })) try app.startNew(f);
        if (try w.button(f, @src(), l.rect(prefs), "Preferences", .{})) app.prefs_open = true;

        try app.issueTable(f, l.rect(table));
        if (panel) |p| try app.issueForm(f, l.rect(p), save_now);

        var open: usize = 0;
        for (app.store.issues.items) |it| open += @intFromBool(it.status != .done);
        const counts = try std.fmt.allocPrint(f.arena, "{d} open, {d} done", .{ open, app.store.issues.items.len - open });
        try w.statusBar(f, l.rect(status), &.{counts}, &.{app.config.getString("profile.name") orelse ""});

        try app.preferences(f);
        if (try w.toasts(f, @src(), &app.toasts)) |id| if (id == app.undo_toast) try app.undoDelete();
    }

    // -- The first run: the profile. ----------------------------------

    fn welcome(app: *App, f: *zui.Ui.Frame) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const pad = @round(f.theme.spacing.xl * s);
        var l: L.Layout = .init(f.arena);
        const page = try l.node(.none, .{ .width = .grow, .height = .grow, .main_align = .center, .padding = .all(pad) });
        const col = try l.node(page, .{ .dir = .column, .width = .{ .kind = .grow, .max = @round(440 * s) }, .gap = @round(f.theme.spacing.md * s) });
        const title = try l.node(col, .{ .content = try w.labelContent(f, "Welcome to Tasks", .{ .role = .title }) });
        const intro = "Set up your profile. Your key numbers your issues: ZUI-1, ZUI-2 and on.";
        const text = try l.node(col, .{ .width = .grow, .content = try w.labelContent(f, intro, .{ .wrap = true }) });
        const fields = try l.node(col, .{ .width = .grow, .height = .fixed(profileHeight(f)) });
        l.solve(f.content);
        try w.label(f, l.rect(title), "Welcome to Tasks", .{ .role = .title });
        try w.label(f, l.rect(text), intro, .{ .wrap = true });
        if (try app.profileFields(f, l.rect(fields), "Start")) app.has_profile = true;
    }

    fn profileHeight(f: *const zui.Ui.Frame) f32 {
        // Three fields of a label, a control and a message line, then
        // the button.
        const h = zui.widgets.controlHeight(f);
        return 3 * (h * 2.4) + h + @round(f.theme.spacing.md * f.scale);
    }

    /// The profile's fields and a button saying `action`; true once
    /// they're saved.
    fn profileFields(app: *App, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, action: []const u8) !bool {
        const w = zui.widgets;
        const L = zui.layout;
        const form = &app.profile;
        const h = w.controlHeight(f);
        const ctl = try w.fixedContent(f, 0, h);
        const Row = struct { path: []const u8, label: []const u8, hint: []const u8 = "" };
        const rows = [_]Row{
            .{ .path = "name", .label = "Name" },
            .{ .path = "email", .label = "Email" },
            .{ .path = "key", .label = "Key", .hint = "2 to 5 capital letters, like ZUI." },
        };
        var l: L.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .gap = @round(f.theme.spacing.sm * f.scale) });
        var nodes: [rows.len]L.Node = undefined;
        for (rows, &nodes) |r, *n| n.* = try l.node(col, .{ .width = .grow, .content = try P.fieldContent(f, r.label, ctl, .{ .hint = r.hint }) });
        const button = try l.node(col, .{ .width = .fixed(@round(140 * f.scale)), .height = .fixed(h) });
        l.solve(rect);
        inline for (rows, nodes, 0..) |r, n, k| {
            const fld = try form.field(f, r.path, .{}, l.rect(n), r.label, .{ .hint = r.hint });
            const typed = try w.textInput(f, @src(), fld.control, form.gpa, fld.value, .{ .key = k, .max_len = 254 });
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

    // -- The table. -----------------------------------------------------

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
            sort: ?zui.widgets.Sort,
            fn less(by: @This(), a: usize, b: usize) bool {
                const x = by.issues[a];
                const y = by.issues[b];
                const s = by.sort orelse return x.number > y.number; // newest first
                const order: std.math.Order = switch (s.column) {
                    1 => std.ascii.orderIgnoreCase(x.title, y.title),
                    2 => std.math.order(@backingInt(x.status), @backingInt(y.status)),
                    3 => std.math.order(@backingInt(x.priority), @backingInt(y.priority)),
                    // No due date goes last; ISO dates sort as text.
                    4 => if (x.due.len == 0 or y.due.len == 0) std.math.order(@intFromBool(x.due.len == 0), @intFromBool(y.due.len == 0)) else std.mem.order(u8, x.due, y.due),
                    5 => std.math.order(x.updated, y.updated),
                    else => std.math.order(x.number, y.number),
                };
                const o = if (order == .eq) std.math.order(x.number, y.number) else order;
                return if (s.descending) o == .gt else o == .lt;
            }
        };
        std.sort.pdq(usize, out.items, By{ .issues = app.store.issues.items, .sort = app.sort }, By.less);
        return out.items;
    }

    fn issueTable(app: *App, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
        const w = zui.widgets;
        const rows = try app.visible(f.arena);
        if (rows.len == 0) {
            const msg = if (app.store.issues.items.len == 0) "No issues yet. New Issue (Ctrl+N) makes one." else "No issues match.";
            try w.label(f, rect, msg, .{ .color = f.theme.colors.text_muted, .@"align" = .center });
            return;
        }
        const columns = [_]w.Column{
            .{ .label = "Key", .width = .{ .fixed = 80 } },
            .{ .label = "Title", .width = .{ .grow = 1 }, .min = 120 },
            .{ .label = "Status", .width = .{ .fixed = 110 } },
            .{ .label = "Priority", .width = .{ .fixed = 90 } },
            .{ .label = "Due", .width = .{ .fixed = 110 } },
            .{ .label = "Updated", .width = .{ .fixed = 120 } },
        };
        app.selection.at = @min(app.selection.at, rows.len - 1);
        app.selection.anchor = app.selection.at;
        const today = f.today();
        var t = try w.beginTable(f, @src(), rect, &columns, rows.len, &app.selection, &app.sort, .{ .label = "Issues" });
        while (try t.next()) |row| {
            const it = app.store.issues.items[rows[row.index]];
            try w.label(f, try row.cell(0), try std.fmt.allocPrint(f.arena, "{s}-{d}", .{ app.key(), it.number }), .{});
            try w.label(f, try row.cell(1), it.title, .{});
            try w.label(f, try row.cell(2), status_names[@backingInt(it.status)], .{});
            try w.label(f, try row.cell(3), priority_names[@backingInt(it.priority)], .{});
            if (time.iso.parseDate(it.due)) |due| {
                // Overdue, unless done: in the error color.
                const late = it.status != .done and due.epochDays() < today.epochDays();
                var buf: [64]u8 = undefined;
                var out: std.Io.Writer = .fixed(&buf);
                try time.format(&out, due, .{ .date = .medium });
                try w.label(f, try row.cell(4), try f.arena.dupe(u8, out.buffered()), .{ .color = if (late) f.theme.colors.invalid else null });
            } else |_| _ = try row.cell(4);
            try w.timeLabel(f, @src(), try row.cell(5), time.Instant.fromEpochSeconds(it.updated) catch .{ .ns = 0 }, .{ .key = it.number });
        }
        const r = try t.end();
        if (r.pressed orelse r.activated) |k| if (k < rows.len) try app.openIssue(f, app.store.issues.items[rows[k]].number);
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

    fn issueForm(app: *App, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, save_now: bool) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const form = &app.draft;
        const s = f.scale;
        const h = w.controlHeight(f);
        const gap = @round(f.theme.spacing.sm * s);
        const heading = switch (app.editing) {
            .issue => |n| try std.fmt.allocPrint(f.arena, "{s}-{d}", .{ app.key(), n }),
            else => "New Issue",
        };
        const inner = try w.beginPanel(f, rect, .{ .title = heading });
        defer w.endPanel(f);
        const ctl = try w.fixedContent(f, 0, h);
        var l: L.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .gap = gap });
        const title = try l.node(col, .{ .width = .grow, .content = try D.fieldContent(f, "Title", ctl, .{}) });
        const desc = try l.node(col, .{ .width = .grow, .content = try D.fieldContent(f, "Description", try w.fixedContent(f, 0, h * 3), .{}) });
        const pair = try l.node(col, .{ .width = .grow, .gap = gap });
        const status = try l.node(pair, .{ .width = .grow, .content = try D.fieldContent(f, "Status", ctl, .{}) });
        const priority = try l.node(pair, .{ .width = .grow, .content = try D.fieldContent(f, "Priority", ctl, .{}) });
        const due = try l.node(col, .{ .width = .grow, .content = try D.fieldContent(f, "Due", try w.dateFieldContent(f, .{}), .{ .hint = w.date_field_hint }) });
        const buttons = try l.node(col, .{ .width = .grow, .gap = gap, .main_align = .end });
        const delete = if (app.editing == .issue) try l.node(buttons, .{ .width = .fixed(@round(80 * s)), .height = .fixed(h) }) else null;
        const cancel = try l.node(buttons, .{ .width = .fixed(@round(80 * s)), .height = .fixed(h) });
        const save = try l.node(buttons, .{ .width = .fixed(@round(80 * s)), .height = .fixed(h) });
        l.solve(inner);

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
            _ = try w.textArea(f, @src(), fld.control, form.gpa, fld.value, .{ .label = "Description", .max_len = 4000 });
            try form.endField(f, fld);
        }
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
        if (delete) |d| if (try w.button(f, @src(), l.rect(d), "Delete", .{ .variant = .outline })) {
            try app.deleteIssue();
            return;
        };
        if (try w.button(f, @src(), l.rect(cancel), "Cancel", .{})) app.editing = .none;
        if (try w.button(f, @src(), l.rect(save), "Save", .{ .kind = .primary }) or save_now) try app.saveIssue(f);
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
        try form.reset(v.*); // saved: nothing changed since
        app.editing = .{ .issue = number };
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
                _ = try app.profileFields(f, .{ .x = body.x, .y = body.y, .w = body.w, .h = profileHeight(f) }, "Save Profile");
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
        h.w = try .open(testing.allocator, 1100, 700, 1);
        h.w.?.wall_ns = h.wall;
        return &h.w.?;
    }

    /// Builds frames until nothing more is due.
    fn run(h: *Harness) !void {
        if (h.w == null) _ = try h.window();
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
    try testing.expect(h.has(.{ .role = .button, .label = "Start" }));
    var audit = try zui.testing.audit(testing.allocator, .fromUi(&h.ui, h.w.?.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});

    // Nothing typed: each field says what it needs.
    try h.click(.{ .role = .button, .label = "Start" });
    try testing.expect(!h.app.has_profile);
    try testing.expectEqual(3, try h.count(.{ .role = .alert, .label = "This is required." }));

    try h.fill(.{ .role = .text_input, .label = "Name" }, "Ada Lovelace");
    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada at example");
    try h.fill(.{ .role = .text_input, .label = "Key" }, "zui");
    try h.click(.{ .role = .button, .label = "Start" });
    try testing.expect(h.has(.{ .role = .alert, .label = "Enter an email address, like name@example.org." }));

    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada@example.org");
    try h.click(.{ .role = .button, .label = "Start" });
    try testing.expect(!h.app.has_profile);
    try testing.expect(h.has(.{ .role = .alert, .label = "Use 2 to 5 capital letters, like ZUI." }));

    try h.fill(.{ .role = .text_input, .label = "Key" }, "ZUI");
    try h.click(.{ .role = .button, .label = "Start" });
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
    try h.fill(.{ .role = .text_input, .label = "Title" }, "ab");
    try h.press(.s, .{ .ctrl = true });
    try testing.expect(h.has(.{ .role = .alert, .label = "At least 3 characters." }));
    try testing.expectEqualStrings("Write the tutorial", h.app.store.issues.items[0].title);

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
    try h.click(.{ .role = .radio, .label = "Open" });
    try testing.expect(h.has(.{ .role = .label, .label = "ZUI-1" }));
    try testing.expect(!h.has(.{ .role = .label, .label = "ZUI-2" }));
    try h.click(.{ .role = .radio, .label = "Done" });
    try testing.expect(!h.has(.{ .role = .label, .label = "ZUI-1" }));
    try testing.expect(h.has(.{ .role = .label, .label = "ZUI-2" }));

    try h.click(.{ .role = .radio, .label = "All" });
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
