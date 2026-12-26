// SPDX-License-Identifier: MIT

//! An issue tracker for one person, on zui: the website's Tasks
//! tutorial builds it step by step (https://zui.forinda.org/tutorials/tasks).
//!
//! - A first run that asks who you are, centred under the app's mark
//!   (`zui.Form`: name, email, a key like ZUI that numbers the issues
//!   ZUI-1, ZUI-2...).
//! - A sidebar (the mark, the pages, who's using it) beside the issues
//!   as cards (`widgets.beginList`): status pills, priority, when each
//!   is due and was updated ("2 hours ago": `widgets.timeLabel`);
//!   filtered by tabs (All, Open, Done), searched and sorted, the rows
//!   and counts worked out again only when what they come from changes
//!   (`zui.State`, `zui.Derived`).
//! - An issue's form in a drawer sliding in beside them: title, a long
//!   description, status, priority and a due date typed as words ("next
//!   fri") or picked (`widgets.dateField`); rules per field and a check
//!   across fields (the due date can't come before the issue was made:
//!   `zui.time`).
//! - Every save, edit and delete a step of `zui.History`: Undo in the
//!   delete's toast, Ctrl+Z and Ctrl+Shift+Z.
//! - The issues and the preferences kept by `zui.Persisted`: versioned
//!   JSON in the app's data and config directories, saved a moment after
//!   a change, off the frame's thread, never half written; a file that
//!   doesn't read kept aside; the first version's `issues.json` (the app's
//!   own format) read and upgraded.
//! - Its looks (cards, the drawer) in `tasks_styles.zon` (`zui.Styles`),
//!   followed live in a Debug run (`zui.LiveStyles`).
//! - Preferences (Ctrl+,): the style (follow the desktop, light, dark),
//!   high contrast, reduced motion, and the profile again; the window's
//!   size remembered (`zui.WindowState`, in a `zui.Settings` file).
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
/// The issues' file (data), the preferences' and the window's (config).
const issues_name = "issues.json";
const prefs_name = "preferences.json";
const window_name = "settings.toml";

/// The looks, and where a Debug run follows them from (the repo's root).
pub const styles_file = @embedFile("tasks_styles.zon");
const styles_path = "examples/tasks_styles.zon";

const Text = std.ArrayList(u8);

pub const Status = enum { todo, in_progress, done };
const status_names = [_][]const u8{ "To do", "In progress", "Done" };
pub const Priority = enum { low, medium, high };
const priority_names = [_][]const u8{ "Low", "Medium", "High" };

// ---------------------------------------------------------------------
// The data: issues and preferences, as `zui.Persisted` keeps them.

/// One issue.
pub const Issue = struct {
    number: u32 = 0,
    title: Text = .empty,
    description: Text = .empty,
    status: Status = .todo,
    priority: Priority = .medium,
    /// The due date as ISO 8601 ("2026-12-18"), empty for none.
    due: Text = .empty,
    /// When it was made and last changed, in seconds since 1970.
    created: i64 = 0,
    updated: i64 = 0,
};

fn dupeIssue(gpa: std.mem.Allocator, it: Issue) !Issue {
    var out = it;
    out.title = try .initCapacity(gpa, it.title.items.len);
    errdefer out.title.deinit(gpa);
    out.description = try .initCapacity(gpa, it.description.items.len);
    errdefer out.description.deinit(gpa);
    out.due = try .initCapacity(gpa, it.due.items.len);
    out.title.appendSliceAssumeCapacity(it.title.items);
    out.description.appendSliceAssumeCapacity(it.description.items);
    out.due.appendSliceAssumeCapacity(it.due.items);
    return out;
}

fn freeIssue(gpa: std.mem.Allocator, it: *Issue) void {
    it.title.deinit(gpa);
    it.description.deinit(gpa);
    it.due.deinit(gpa);
}

/// Version 1: the file the app wrote itself before `zui.Persisted`,
/// `{"version": 1, "next_number": 3, "issues": [...]}`.
const SavedV1 = struct {
    next_number: u32 = 1,
    issues: std.ArrayList(Issue) = .empty,
};

/// What the issues' file holds (version 2).
pub const Saved = struct {
    next_number: u32 = 1,
    issues: std.ArrayList(Issue) = .empty,

    /// The same issues: only the file's envelope changed.
    pub fn upgrade(_: std.mem.Allocator, old: *SavedV1) !Saved {
        defer old.issues = .empty;
        return .{ .next_number = old.next_number, .issues = old.issues };
    }
};
pub const IssuesFile = zui.Persisted(Saved, .{ .versions = &.{SavedV1} });
/// The issues' file's largest: far past any one person's issues.
const max_bytes = 16 << 20;

pub const Style = enum { system, light, dark };

/// Who's using it, and how it looks.
pub const Prefs = struct {
    name: Text = .empty,
    email: Text = .empty,
    /// The issues' prefix: 2 to 5 capital letters.
    key: Text = .empty,
    style: Style = .system,
    /// Null: the desktop's.
    high_contrast: ?bool = null,
    reduced_motion: ?bool = null,
};
pub const PrefsFile = zui.Persisted(Prefs, .{});

/// An undoable change: issue `number` from `before` to `after` (null: not
/// there), and the next number with it.
const Change = struct {
    number: u32,
    before: ?Issue = null,
    after: ?Issue = null,
    next_before: u32,
    next_after: u32,

    pub fn apply(c: *const Change, app: *App) !void {
        try app.setIssue(c.number, if (c.after) |*a| a else null, c.next_after);
    }
    pub fn revert(c: *const Change, app: *App) !void {
        try app.setIssue(c.number, if (c.before) |*b| b else null, c.next_before);
    }
    pub fn deinit(c: *Change, gpa: std.mem.Allocator) void {
        if (c.before) |*b| freeIssue(gpa, b);
        if (c.after) |*a| freeIssue(gpa, a);
    }
};
const History = zui.History(*App, Change);

// ---------------------------------------------------------------------
// The forms: the profile, and an issue being edited.

/// The person using the app, as the form edits it.
pub const Profile = struct {
    name: Text = .empty,
    email: Text = .empty,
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
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface, .radius = .all(rect.h / 2) } });
    try f.draw(.{ .rect = .{ .bounds = rect, .color = color.fade(0.16), .radius = .all(rect.h / 2) } });
    const d = @round(8 * s);
    const pad = @round(10 * s);
    try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x + pad, .y = @round(rect.y + (rect.h - d) / 2), .w = d, .h = d }, .color = color, .radius = .all(d / 2) } });
    const x = rect.x + pad + d + @round(6 * s);
    try zui.widgets.label(f, .{ .x = x, .y = rect.y, .w = @max(0, rect.x + rect.w - x - pad), .h = rect.h }, text, .{ .role = .caption, .color = f.theme.colors.text });
}

/// The app's mark: a checklist on an accent tile.
fn logo(f: *zui.Ui.Frame, rect: Rect) !void {
    const c = f.theme.colors;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.accent, .radius = .all(@round(rect.w * 0.24)) } });
    const inset = @round(rect.w * 0.22);
    try zui.widgets.icon(f, .{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - 2 * inset, .h = rect.h - 2 * inset }, zui.icons.lucide.list_checks, .{ .color = c.on_accent, .size = rect.w - 2 * inset });
}

/// The rows the filter, search and sort let through, and the counts.
const Counts = struct { open: usize = 0, done: usize = 0 };

/// The app's state; `build` draws a frame from it.
pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The issues and the preferences, each in its file.
    issues: IssuesFile,
    prefs_file: PrefsFile,
    /// The window's size (`zui.WindowState`).
    window: zui.Settings,
    history: History,
    /// The Ui drawing it, for the theme a preference changes (set by
    /// `attach`).
    ui: ?*zui.Ui = null,
    /// The frame clock, for the files' saves (`Persisted.changed`).
    now_ms: i64 = 0,

    /// Moved at every change to the issues: what the rows and counts
    /// are worked out from, with the filter, the search and the sort.
    revision: zui.State(u64) = .init(null, 0),
    filter: zui.State(usize) = .init(null, 0),
    searched: zui.State(u64) = .init(null, 0),
    sorted: zui.State(usize) = .init(null, 0),
    rows: zui.Derived([]const usize) = .{},
    rows_buf: std.ArrayList(usize) = .empty,
    counts: zui.Derived(Counts) = .{},

    /// The bar's warning was closed (its text the one `seen`).
    problem_shown: bool = true,
    problem_seen: u64 = 0,
    undo_failed: bool = false,
    /// Which of the two failed: the warning says to try it again.
    failed_op: zui.Ui.EditOp = .undo,
    /// The issue the history's last apply or revert set (null: none).
    touched: ?u32 = null,

    profile: P,
    draft: D,
    /// The issue being edited: none, a new one, or one by its number.
    editing: union(enum) { none, new, issue: u32 } = .none,

    search: Text = .empty,
    /// The issue selected in the list, by number (0: none), and the
    /// order rows are in (`sort_names`; the builder's binding, `sorted`
    /// its State).
    selected: u32 = 0,
    sort: usize = 0,
    /// The sidebar's selected page (only Issues is one).
    nav: usize = 0,

    prefs_open: bool = false,
    prefs: zui.widgets.Preferences = .{},
    /// The switches as the dialog binds them.
    style: usize = 0,
    high_contrast: bool = false,
    reduced_motion: bool = false,

    /// A new issue's title takes the focus in its first frame.
    focus_title: bool = false,
    /// Ctrl+S this frame; and Ctrl+N with it, a new draft once saved.
    save_now: bool = false,
    new_after_save: bool = false,

    toasts: zui.widgets.Toasts = .{},
    /// Where the drawer drew this frame (window pixels): the toasts
    /// stay left of it.
    drawer_at: ?Rect = null,
    /// The delete's toast, whose Undo undoes it.
    undo_toast: u32 = 0,
    /// The styles file followed live, when it is.
    look: ?*zui.LiveStyles = null,

    /// Reads the preferences, the window's size and the issues from
    /// their directories (a file that doesn't read kept aside by
    /// `Persisted`, the app starting without it).
    pub fn init(gpa: std.mem.Allocator, io: std.Io, config_dir: []const u8, data_dir: []const u8) !App {
        var prefs_file = try PrefsFile.load(gpa, io, config_dir, prefs_name, .{});
        errdefer prefs_file.deinit();
        // The window's size alone: lost if its file doesn't read.
        var window = zui.Settings.load(gpa, io, config_dir, window_name) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try zui.Settings.init(gpa, io, config_dir, window_name),
        };
        errdefer window.deinit();
        // Every value takes a byte at least: the bytes bound the values, so a
        // file the old loader took (16 MiB) still reads.
        var issues = try IssuesFile.load(gpa, io, data_dir, issues_name, .{ .max_bytes = max_bytes, .max_values = max_bytes });
        errdefer issues.deinit();
        renumberRepeats(&issues);

        const pv = &prefs_file.value;
        var profile: P = try .init(gpa, .{ .name = pv.name, .email = pv.email, .key = pv.key }, .{ .rules = &profile_rules });
        errdefer profile.deinit();
        const draft: D = try .init(gpa, .{}, .{ .rules = &draft_rules, .checks = &.{dueAfterCreated} });
        return .{
            .gpa = gpa,
            .io = io,
            .issues = issues,
            .prefs_file = prefs_file,
            .window = window,
            .history = .init(gpa, .{}),
            .profile = profile,
            .draft = draft,
            .style = @backingInt(pv.style),
            .high_contrast = pv.high_contrast orelse false,
            .reduced_motion = pv.reduced_motion orelse false,
        };
    }

    /// Two issues of one number can't be told apart: the later ones take
    /// new numbers.
    /// The first number from `from` no issue has, past the last wrapping
    /// to 1 (a file's numbers may reach it).
    /// ponytail: a scan per number tried, quadratic in repeats; only a
    /// file edited by hand has them.
    fn unusedNumber(issues: []const Issue, from: u32) u32 {
        var n = from;
        while (for (issues) |it| {
            if (it.number == n) break true;
        } else false) n = if (n == std.math.maxInt(u32)) 1 else n + 1;
        return n;
    }

    fn renumberRepeats(file: *IssuesFile) void {
        const v = &file.value;
        for (v.issues.items) |it| v.next_number = @max(v.next_number, it.number +| 1);
        // Where the next search starts: past each number given, wrapping.
        var cursor = v.next_number;
        for (v.issues.items, 0..) |*it, k| for (v.issues.items[0..k]) |earlier| if (earlier.number == it.number) {
            it.number = unusedNumber(v.issues.items, cursor);
            cursor = if (it.number == std.math.maxInt(u32)) 1 else it.number + 1;
            v.next_number = @max(v.next_number, it.number +| 1);
            file.changed(0);
            break;
        };
    }

    /// Draws with `ui`: its states wake it, its loop saves the files.
    pub fn attach(app: *App, ui: *zui.Ui) !void {
        app.ui = ui;
        inline for (.{ &app.revision, &app.filter, &app.searched, &app.sorted }) |s| s.ui = ui;
        try app.issues.attach(ui);
        try app.prefs_file.attach(ui);
        app.applyAppearance(ui);
    }

    pub fn deinit(app: *App) void {
        app.history.deinit();
        app.rows_buf.deinit(app.gpa);
        app.search.deinit(app.gpa);
        app.draft.deinit();
        app.profile.deinit();
        app.issues.deinit();
        app.prefs_file.deinit();
        app.window.deinit();
        inline for (.{ &app.revision, &app.filter, &app.searched, &app.sorted }) |s| s.deinit();
    }

    /// The issues.
    pub fn list(app: *const App) []Issue {
        return app.issues.value.issues.items;
    }

    /// The index of issue `number`.
    pub fn find(app: *const App, number: u32) ?usize {
        for (app.list(), 0..) |it, k| if (it.number == number) return k;
        return null;
    }

    /// The profile's key ("ZUI"), the issues' prefix.
    fn key(app: *const App) []const u8 {
        return app.prefs_file.value.key.items;
    }

    fn hasProfile(app: *const App) bool {
        return app.key().len > 0;
    }

    /// The style and the switches into `ui`: the theme drawn with.
    pub fn applyAppearance(app: *const App, ui: *zui.Ui) void {
        const p = &app.prefs_file.value;
        ui.follow_system = p.style == .system;
        ui.theme = switch (p.style) {
            .light => .light,
            .dark => .dark,
            // The desktop's: dark or light, with its accent.
            .system => t: {
                var t: zui.Theme = if (ui.system.color_scheme == .light) .light else .dark;
                if (ui.system.accent) |a| t = t.withAccent(a);
                break :t t;
            },
        };
        // Not set: the desktop's choice.
        ui.high_contrast = p.high_contrast;
        ui.reduced_motion = p.reduced_motion;
    }

    /// Puts a copy of `it` as issue `number`, or takes it out (null), and
    /// sets the next number: all or nothing (`History`'s rule).
    fn setIssue(app: *App, number: u32, it: ?*const Issue, next: u32) !void {
        app.touched = number;
        const list_ = &app.issues.value.issues;
        const gpa = app.issues.gpa;
        const at = app.find(number);
        if (it) |src| {
            var copy = try dupeIssue(gpa, src.*);
            if (at) |k| {
                freeIssue(gpa, &list_.items[k]);
                list_.items[k] = copy;
            } else list_.append(gpa, copy) catch |e| {
                freeIssue(gpa, &copy);
                return e;
            };
        } else if (at) |k| {
            var old = list_.orderedRemove(k);
            freeIssue(gpa, &old);
        }
        app.issues.value.next_number = next;
        app.issues.changed(app.now_ms);
        app.revision.set(app.revision.peek() + 1);
    }

    /// Does `change` as a step of the history; the delete's Undo is
    /// offered no more.
    fn record(app: *App, change: Change) !void {
        app.toasts.dismiss(app.undo_toast);
        try app.history.do(app, change);
        // What was to try again is gone with the redo branch.
        app.undo_failed = false;
    }

    /// Undo or redo from anywhere: the toast, the shortcuts. One that
    /// couldn't (no memory) says so and offers Undo again.
    fn edit(app: *App, f: *zui.Ui.Frame, op: zui.Ui.EditOp) !void {
        app.toasts.dismiss(app.undo_toast);
        app.touched = null;
        try app.edited(f, op, app.history.edit(f, app, op));
    }

    /// The toast's Undo: the issues' history's, whatever field had the
    /// keys last frame.
    fn undoFromToast(app: *App, f: *zui.Ui.Frame) !void {
        app.toasts.dismiss(app.undo_toast);
        app.touched = null;
        try app.edited(f, .undo, app.history.undo(app));
    }

    /// After an undo or redo: true when the issues' history did it.
    fn edited(app: *App, f: *zui.Ui.Frame, op: zui.Ui.EditOp, result: anyerror!bool) !void {
        if (result) |here| {
            app.undo_failed = false;
            if (here) switch (app.editing) {
                // The issue in the drawer undone away: nothing left to edit.
                .issue => |n| if (app.find(n) == null) {
                    app.editing = .none;
                } else if (app.touched == n and !app.draft.changed()) {
                    // Its form as the issue now is, unless it holds edits.
                    try app.openIssue(f, n);
                },
                else => {},
            };
        } else |_| {
            app.undo_failed = true;
            app.failed_op = op;
            if (op == .undo) app.undo_toast = app.toasts.show("Couldn't put it back", .{ .action = "Undo" });
        }
    }

    /// The bar's warning: a file's that didn't read, a save that failed,
    /// an undo that couldn't; null for none.
    pub fn problemText(app: *const App, buf: []u8) ?[]const u8 {
        if (app.undo_failed) return if (app.failed_op == .redo)
            "The change couldn't be made again. Try Redo again."
        else
            "The issue couldn't be put back. Try Undo again.";
        if (app.issues.save_error != null) return "The issues couldn't be saved. They're kept, and saved again at the next change.";
        if (app.prefs_file.save_error != null) return "The preferences couldn't be saved. Check the disk; they're saved again at the next change.";
        if (fileProblem(buf, "issues file", issues_name, app.issues.problem)) |t| return t;
        return fileProblem(buf, "preferences file", prefs_name, app.prefs_file.problem);
    }

    fn fileProblem(buf: []u8, what: []const u8, name: []const u8, problem: anytype) ?[]const u8 {
        return switch (problem orelse return null) {
            .kept_aside => |*a| std.fmt.bufPrint(buf, "The {s} couldn't be read. It was kept as {s}; starting afresh.", .{ what, a.name() }) catch "A file couldn't be read.",
            .unreadable => std.fmt.bufPrint(buf, "The {s} couldn't be read, nor kept aside: nothing will be saved over it. Move {s} away and start again.", .{ what, name }) catch "A file couldn't be read.",
            .too_new => std.fmt.bufPrint(buf, "The {s} is from a newer Tasks: it couldn't be loaded, and it won't be saved over.", .{what}) catch "A file is from a newer Tasks.",
        };
    }

    const Ui = zui.builder.Ui(App);
    pub const Msg = union(enum) { new_issue, save_profile, welcomed, style, contrast, motion, sorted, searched };

    pub fn update(app: *App, f: *zui.Ui.Frame, msg: Msg) !void {
        const p = &app.prefs_file.value;
        switch (msg) {
            .new_issue => try app.startNew(f),
            .save_profile, .welcomed => try app.saveProfile(f),
            .style => p.style = @fromBackingInt(@intCast(app.style)),
            .contrast => p.high_contrast = app.high_contrast,
            .motion => p.reduced_motion = app.reduced_motion,
            .sorted => return app.sorted.set(app.sort),
            .searched => return app.searched.set(app.searched.peek() + 1),
        }
        if (msg == .style or msg == .contrast or msg == .motion) {
            app.prefs_file.changed(f.time_ms);
            if (app.ui) |ui| app.applyAppearance(ui);
        }
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "Tasks";
        app.now_ms = f.time_ms;
        // Roomier than zui's dense default, as web apps are: every
        // spacing token half again, controls 36 px high.
        try f.pushStyle(.{ .padding = 12, .control_height = 36 });
        defer f.pop();
        // Heard before the form is built: the field the focus leaves
        // takes its text (a date typed) before the issue is saved. The
        // issue's shortcuts wait while Preferences, a modal dialog, have
        // the keyboard.
        app.save_now = false;
        if (app.hasProfile()) {
            var undo = app.history.actions(f);
            // Behind Preferences only a field of theirs undoes, its own typing.
            if (app.prefs_open) {
                undo[0].enabled = f.canEdit(.undo);
                undo[1].enabled = f.canEdit(.redo);
            }
            const actions = [_]zui.Action{
                .{ .name = "new", .label = "New Issue", .shortcut = .ctrl(.n), .enabled = !app.prefs_open },
                .{ .name = "preferences", .label = "Preferences", .shortcut = .ctrl(.comma) },
                .{ .name = "save", .label = "Save Issue", .shortcut = .ctrl(.s), .enabled = app.editing != .none and !app.prefs_open },
                undo[0],
                undo[1],
            };
            var new_now = false;
            for (try zui.action.dispatch(f, &actions)) |i| switch (i) {
                0 => new_now = true,
                1 => app.prefs_open = true,
                2 => app.save_now = true,
                3 => try app.edit(f, .undo),
                4 => try app.edit(f, .redo),
                else => {},
            };
            // Saved first: a new draft replaces this one only once it is.
            if (new_now and !app.save_now) try app.startNew(f);
            app.new_after_save = new_now and app.save_now;
        }
        // A new warning shows, even after an earlier one was closed.
        var buf: [256]u8 = undefined;
        const hash = std.hash.Wyhash.hash(0, app.problemText(&buf) orelse "");
        if (hash != app.problem_seen) {
            app.problem_seen = hash;
            app.problem_shown = true;
        }
        app.drawer_at = null;
        try zui.builder.render(f, app, screen);
        if (app.new_after_save and app.editing == .none) try app.startNew(f);
        // Clear of an open drawer, its buttons with it.
        var area = f.client;
        if (app.drawer_at) |d| area.w = @max(0, d.x - area.x);
        if (app.hasProfile()) if (try zui.widgets.toastsIn(f, @src(), &app.toasts, area)) |id| if (id == app.undo_toast) try app.undoFromToast(f);
        if (app.look) |l| try l.show(f);
    }

    /// The form's drawer, in logical pixels.
    const drawer_w = 420;

    fn screen(shown: *const App, ui: *Ui) void {
        const app = @constCast(shown);
        const f = ui.f;
        // A problem with the files: a bar at the top.
        var buf: [256]u8 = undefined;
        const bar = if (app.problemText(&buf)) |t|
            ui.infoBar(ui.fmt("{s}", .{t}), .problem_shown).set(.severity, .warning).set(.width, .grow).node()
        else
            ui.column().node();
        if (!app.hasProfile()) {
            _ = ui.root().mount(.{ bar, app.welcome(ui) });
            return;
        }

        const counts = app.counts.get(f, app, countsOf);
        // The issue's form slides in from the right while one is edited.
        const drawer_t: f32 = if (app.editing == .none) 0 else f.animateFrom(f.id(@src(), 0), 0, 1, zui.animate.transition) catch 1;
        const h = zui.widgets.controlHeight(f) / f.scale;
        const body = ui.row().set(.width, .grow).set(.height, .{ .kind = .grow, .min = 0 }).set(.gap, if (drawer_t > 0) .xl else .px(0)).mount(.{
            ui.custom(app, issueList).set(.width, .grow).set(.height, .grow),
        });
        _ = ui.root().mount(.{
            bar,
            ui.row().set(.width, .grow).set(.height, .grow).mount(.{
                ui.custom(Side{ .app = app, .open = counts.open }, Side.draw).set(.width, .fixed(232)).set(.height, .grow),
                ui.column().set(.width, .grow).set(.height, .grow).set(.padding, .all(.xl)).set(.gap, .lg).mount(.{
                    ui.row().set(.width, .grow).set(.gap, .sm).set(.cross_align, .center).mount(.{
                        ui.column().set(.width, .grow).mount(.{
                            ui.label("Issues").set(.role, .title),
                            ui.label(ui.fmt("{d} open · {d} done", .{ counts.open, counts.done })).set(.role, .caption),
                        }),
                        ui.searchField("Search issues", .search).set(.placeholder, "Search issues").set(.width, .fixed(280)).set(.height, .fixed(h)).on(.change, .searched),
                        ui.button("New Issue").set(.kind, .primary).set(.width, .fixed(120)).set(.height, .fixed(h)).on(.click, .new_issue),
                    }),
                    // The filter as tabs over the issues: a line under the bar,
                    // the chosen tab's underline sliding along it.
                    ui.row().set(.width, .grow).set(.gap, .sm).set(.cross_align, .center).mount(.{
                        ui.custom(app, filterTabs).set(.width, .fixed(240)).set(.height, .fixed(@round(h * 1.4))),
                        ui.column().set(.width, .grow),
                        ui.label("Sort by").set(.role, .caption),
                        ui.dropdown("Sort by", &sort_names, .sort).set(.width, .fixed(160)).set(.height, .fixed(h)).on(.change, .sorted),
                    }),
                    if (drawer_t > 0) body.mount(.{ui.custom(app, drawer).set(.width, .fixed(@round(drawer_w * drawer_t))).set(.height, .grow)}) else body,
                }),
            }),
            app.preferences(ui),
        });
    }

    fn countsOf(app: *App, deps: *zui.state.Deps) Counts {
        _ = app.revision.get(deps);
        var c: Counts = .{};
        for (app.list()) |it| {
            if (it.status == .done) c.done += 1 else c.open += 1;
        }
        return c;
    }

    /// The filter as underline tabs, over a line across the page.
    fn filterTabs(app: *App, f: *zui.Ui.Frame, r: Rect) !void {
        const t = @max(1, @round(f.scale));
        const page_w = f.client.x + f.client.w - @round(f.theme.spacing.xl * f.scale) - r.x;
        try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = r.y + r.h - t, .w = page_w, .h = t }, .color = f.theme.colors.border.fade(0.5) } });
        var k = app.filter.get(f);
        if (try zui.widgets.tabs(f, @src(), r, &filter_names, &k, .{ .label = "Show" })) app.filter.set(k);
    }

    fn drawer(app: *App, f: *zui.Ui.Frame, r: Rect) !void {
        // Laid out at its full width from its left edge, cut to what has
        // slid in.
        const pad = @round(f.theme.spacing.xl * f.scale);
        app.drawer_at = r;
        try f.draw(.{ .push_clip = .{ .x = r.x, .y = r.y - pad, .w = r.w + pad, .h = r.h + 2 * pad } });
        try app.issueForm(f, .{ .x = r.x, .y = r.y, .w = @round(drawer_w * f.scale), .h = r.h }, app.save_now);
        try f.draw(.pop_clip);
    }

    const Side = struct {
        app: *App,
        open: usize,
        fn draw(side: Side, f: *zui.Ui.Frame, r: Rect) !void {
            try side.app.sidebar(f, r, side.open);
        }
    };

    fn logoNode(ui: *Ui, size: f32) Ui.Node {
        return ui.custom({}, struct {
            fn draw(_: void, f: *zui.Ui.Frame, r: Rect) !void {
                try logo(f, r);
            }
        }.draw).set(.width, .fixed(size)).set(.height, .fixed(size)).node();
    }

    /// The first run: the app's mark, a welcome, and the profile on a
    /// card, all in the middle of the window.
    fn welcome(app: *App, ui: *Ui) Ui.Node {
        const intro = "Set up your profile to start. Your key numbers your issues: ZUI-1, ZUI-2 and on.";
        return ui.column().set(.width, .grow).set(.height, .grow).set(.main_align, .center).set(.cross_align, .center)
            .set(.padding, .all(.xl)).set(.gap, .lg).mount(.{
                logoNode(ui, 72),
                ui.label("Welcome to Tasks").set(.role, .title).set(.@"align", .center).set(.width, .fixed(420)),
                ui.label(intro).set(.wrap, true).set(.@"align", .center).set(.color, ui.f.theme.colors.text_muted).set(.width, .fixed(420)),
                ui.panel("").set(.style_name, "card").set(.width, .fixed(420)).set(.padding, .all(.xl)).mount(.{app.profileFields(ui, "Get Started", .welcomed)}),
            }).node();
    }

    /// The profile's fields and a button saying `action`.
    fn profileFields(_: *App, ui: *Ui, action: []const u8, comptime msg: Msg) Ui.Node {
        const wide = msg == .welcomed;
        return ui.column().set(.width, .grow).set(.cross_align, .stretch).set(.gap, .sm).mount(.{
            ui.formField(.profile, "name", .{}, "Name").set(.placeholder, "Ada Lovelace").set(.max_len, 254).on(.submit, msg),
            ui.formField(.profile, "email", .{}, "Email").set(.placeholder, "ada@example.org").set(.max_len, 254).on(.submit, msg),
            ui.formField(.profile, "key", .{}, "Key").set(.hint, "2 to 5 capital letters, like ZUI.").set(.placeholder, "ZUI").set(.max_len, 254).on(.submit, msg),
            // Room above the button as between fields, whose message
            // lines keep some below them.
            ui.column().set(.height, .fixed(ui.f.theme.spacing.md)),
            ui.row().mount(.{ui.button(action).set(.kind, .primary).set(.width, if (wide) .grow else .fixed(140)).on(.click, msg)}),
        }).node();
    }

    fn preferences(app: *App, ui: *Ui) Ui.Node {
        return ui.preferencesDialog(&pref_pages, .prefs_open, .prefs).mount(.{
            ui.preferencesGroup("").set(.description, "How the window looks").mount(.{
                ui.comboRow("Style", &style_names, .style).set(.subtitle, "Follow the desktop, light or dark").on(.change, .style),
                ui.switchRow("High contrast", .high_contrast).on(.change, .contrast),
                ui.switchRow("Reduce motion", .reduced_motion).on(.change, .motion),
            }),
            app.profileFields(ui, "Save Profile", .save_profile),
        }).node();
    }

    /// The sidebar: the app's mark, its pages, and who's using it.
    fn sidebar(app: *App, f: *zui.Ui.Frame, rect: Rect, open: usize) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const c = f.theme.colors;
        const s = f.scale;
        const pad = @round(f.theme.spacing.lg * s);
        try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
        try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x + rect.w - @max(1, @round(s)), .y = rect.y, .w = @max(1, @round(s)), .h = rect.h }, .color = c.border.fade(0.5) } });

        const name = app.prefs_file.value.name.items;
        const email = app.prefs_file.value.email.items;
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
        var nav_list = try w.beginList(f, @src(), l.rect(nav), nav_names.len, &app.nav, .{ .label = "Pages", .row_h = 40 });
        while (try nav_list.next()) |row| {
            const r = row.inner();
            const ip = @round(10 * s);
            const isz = @round(18 * s);
            const ic: Rect = .{ .x = r.x + ip, .y = @round(r.y + (r.h - isz) / 2), .w = isz, .h = isz };
            try w.icon(f, ic, nav_icons[row.index], .{ .size = isz });
            const tx = ic.x + isz + ip;
            try w.label(f, .{ .x = tx, .y = r.y, .w = r.x + r.w - tx - ip, .h = r.h }, nav_names[row.index], .{});
            if (row.index == 0) try w.label(f, .{ .x = tx, .y = r.y, .w = r.x + r.w - tx - ip, .h = r.h }, try std.fmt.allocPrint(f.arena, "{d}", .{open}), .{ .role = .caption, .@"align" = .end });
        }
        const res = try nav_list.end();
        if (res.pressed orelse res.activated) |k| if (k == 1) {
            app.prefs_open = true;
            app.nav = 0;
        };

        // Who's using it: initials on an accent disc.
        const a = l.rect(avatar);
        try f.draw(.{ .rect = .{ .bounds = a, .color = c.accent, .radius = .all(a.w / 2) } });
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

    // -- The profile. ---------------------------------------------------

    fn saveProfile(app: *App, f: *zui.Ui.Frame) !void {
        if (!try app.profile.submit(f)) return;
        defer app.profile.finish();
        const v = &app.profile.values;
        const p = &app.prefs_file.value;
        // The values copied first: out of memory changes nothing.
        var copies: [3]Text = .{ .empty, .empty, .empty };
        errdefer for (&copies) |*t| t.deinit(app.gpa);
        for ([_][]const u8{ std.mem.trim(u8, v.name.items, " "), std.mem.trim(u8, v.email.items, " "), v.key.items }, &copies) |src, *dst| try dst.appendSlice(app.gpa, src);
        for ([_]*Text{ &p.name, &p.email, &p.key }, &copies) |dst, *src| {
            dst.deinit(app.gpa);
            dst.* = src.*;
            src.* = .empty;
        }
        app.prefs_file.changed(app.now_ms);
        try app.profile.reset(v.*); // saved: nothing changed since
        _ = app.toasts.show("Profile saved", .{});
    }

    // -- The issues. ----------------------------------------------------

    /// The issues the search and filter let through, sorted: indexes
    /// into the list, worked out again only when one of them changed.
    fn visible(app: *App, f: *zui.Ui.Frame) ![]const usize {
        // Room for every issue first: the computation can't fail.
        try app.rows_buf.ensureTotalCapacity(app.gpa, app.list().len);
        return app.rows.get(f, app, rowsOf);
    }

    fn rowsOf(app: *App, deps: *zui.state.Deps) []const usize {
        _ = app.revision.get(deps);
        _ = app.searched.get(deps);
        const filter = app.filter.get(deps);
        const sort = app.sorted.get(deps);
        const out = &app.rows_buf;
        out.clearRetainingCapacity();
        const query = std.mem.trim(u8, app.search.items, " ");
        for (app.list(), 0..) |it, k| {
            const shown = switch (filter) {
                1 => it.status != .done,
                2 => it.status == .done,
                else => true,
            };
            if (!shown) continue;
            if (query.len > 0 and std.ascii.findIgnoreCase(it.title.items, query) == null) continue;
            out.appendAssumeCapacity(k);
        }
        const By = struct {
            issues: []const Issue,
            sort: usize,
            fn less(by: @This(), a: usize, b: usize) bool {
                const x = by.issues[a];
                const y = by.issues[b];
                const xd = x.due.items;
                const yd = y.due.items;
                const order: std.math.Order = switch (by.sort) {
                    1 => std.ascii.orderIgnoreCase(x.title.items, y.title.items),
                    // Highest first.
                    2 => std.math.order(@backingInt(y.priority), @backingInt(x.priority)),
                    // Soonest first, none last; ISO dates sort as text.
                    3 => if (xd.len == 0 or yd.len == 0) std.math.order(@intFromBool(xd.len == 0), @intFromBool(yd.len == 0)) else std.mem.order(u8, xd, yd),
                    // Most recent first.
                    4 => std.math.order(y.updated, x.updated),
                    else => .eq,
                };
                // Ties, and Newest first: the newest first.
                return if (order == .eq) x.number > y.number else order == .lt;
            }
        };
        std.sort.pdq(usize, out.items, By{ .issues = app.list(), .sort = sort }, By.less);
        return out.items;
    }

    /// The issues as cards: key and title, the description's first line,
    /// status, priority, when it's due and when it last changed.
    fn issueList(app: *App, f: *zui.Ui.Frame, rect: Rect) !void {
        const w = zui.widgets;
        const c = f.theme.colors;
        const s = f.scale;
        const rows = try app.visible(f);
        if (rows.len == 0) return app.empty(f, rect);
        // The selected issue's row; none when it isn't shown.
        const shown = for (rows, 0..) |k, i| {
            if (app.list()[k].number == app.selected) break i;
        } else null;
        var index = shown orelse 0;
        const today = f.today();
        const pad = @round(f.theme.spacing.lg * s);
        const line = @round(f.theme.text_sizes.body * s * 1.5);
        var issue_list = try w.beginList(f, @src(), rect, rows.len, &index, .{ .label = "Issues", .row_h = 76, .none_selected = shown == null, .style = f.style("issue") orelse .{} });
        while (try issue_list.next()) |row| {
            const it = app.list()[rows[row.index]];
            const r = row.inner();
            // Quiet text, but full strength on the selected row's fill.
            const muted = if (row.selected) c.text else c.text_muted;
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
            if (time.iso.parseDate(it.due.items)) |due| {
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
            try w.label(f, .{ .x = lx + key_w, .y = top, .w = @max(0, lw - key_w), .h = line }, it.title.items, .{ .weight = .semibold });
            const first = std.mem.sliceTo(it.description.items, '\n');
            if (first.len > 0) try w.label(f, .{ .x = lx + key_w, .y = top + line, .w = @max(0, lw - key_w), .h = line }, first, .{ .role = .caption, .color = muted });
        }
        const res = try issue_list.end();
        if (shown != null or index != 0) app.selected = app.list()[rows[@min(index, rows.len - 1)]].number;
        if (res.pressed orelse res.activated) |k| if (k < rows.len) try app.openIssue(f, app.list()[rows[k]].number);
    }

    /// No issues, or none the search and filter let through.
    fn empty(app: *App, f: *zui.Ui.Frame, rect: Rect) !void {
        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const none = app.list().len == 0;
        const head = if (none) "No issues yet" else "No issues match.";
        const text = if (none) "Track what needs doing: New Issue (Ctrl+N) makes one." else "Try other words, or show all issues.";
        var l: L.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .main_align = .center, .cross_align = .center, .gap = @round(f.theme.spacing.md * s) });
        const ic = try l.node(col, .{ .width = .fixed(@round(48 * s)), .height = .fixed(@round(48 * s)) });
        const a = try l.node(col, .{ .content = try w.labelContent(f, head, .{ .role = .heading }) });
        const b = try l.node(col, .{ .content = try w.labelContent(f, text, .{}) });
        const btn = if (none) try l.node(col, .{ .width = .fixed(@round(140 * s)), .height = .fixed(zui.widgets.controlHeight(f)) }) else null;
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
        const it = app.list()[app.find(number) orelse return];
        app.selected = number;
        // `reset` keeps a copy of its own.
        try app.draft.reset(.{ .title = it.title, .description = it.description, .status = it.status, .priority = it.priority, .due = it.due, .created_day = dayOf(f, it.created) });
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
        const h = zui.widgets.controlHeight(f);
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
        // A card: its title is the header's, named on the group within.
        const card = try w.beginPanel(f, box, .{ .style = f.style("card") orelse .{} });
        defer card.end();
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
        try f.draw(.{ .rect = .{ .bounds = .{ .x = pl.x, .y = pl.y - @round(gap / 2), .w = rect.w - 2 * pad, .h = @max(1, @round(s)) }, .color = c.border.fade(0.5) } });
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

    /// Checks the form and, when it passes, saves the issue: a step of
    /// the history.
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
        const next = app.issues.value.next_number;
        const old: ?*const Issue = switch (app.editing) {
            .issue => |n| &app.list()[app.find(n) orelse return],
            else => null,
        };
        // A new issue's number unused, even once they've reached the largest.
        const number = if (old) |o| o.number else unusedNumber(app.list(), next);
        try app.record(try changeOf(app.gpa, number, old, .{
            .number = number,
            .title = v.title,
            .description = v.description,
            .status = v.status,
            .priority = v.priority,
            .due = v.due,
            .created = if (old) |o| o.created else now,
            .updated = now,
        }, next, if (old == null) @max(next, number +| 1) else next));
        // Saved: the drawer closes, the toast says so.
        app.editing = .none;
        var buf: [64]u8 = undefined;
        _ = app.toasts.show(std.fmt.bufPrint(&buf, "Saved {s}-{d}", .{ app.key(), number }) catch "Saved", .{});
    }

    /// A change of issue `number` from `before` to `after` (each copied;
    /// null for none).
    fn changeOf(gpa: std.mem.Allocator, number: u32, before: ?*const Issue, after: ?Issue, next_before: u32, next_after: u32) !Change {
        var c: Change = .{ .number = number, .next_before = next_before, .next_after = next_after };
        errdefer c.deinit(gpa);
        if (before) |b| c.before = try dupeIssue(gpa, b.*);
        if (after) |a| c.after = try dupeIssue(gpa, a);
        return c;
    }

    /// Deletes the issue being edited; a toast offers Undo.
    fn deleteIssue(app: *App) !void {
        const n = switch (app.editing) {
            .issue => |n| n,
            else => return,
        };
        const next = app.issues.value.next_number;
        try app.record(try changeOf(app.gpa, n, &app.list()[app.find(n) orelse return], null, next, next));
        app.editing = .none;
        var buf: [64]u8 = undefined;
        app.undo_toast = app.toasts.show(std.fmt.bufPrint(&buf, "Deleted {s}-{d}", .{ app.key(), n }) catch "Deleted", .{ .action = "Undo" });
    }
};

/// The local day (days since 1970) of a time in seconds since 1970: as
/// `today` counts it, so an issue's day doesn't move when it's edited.
fn dayOf(f: *const zui.Ui.Frame, seconds: i64) i32 {
    const at: time.ZonedDateTime = .{ .instant = time.Instant.fromEpochSeconds(seconds) catch .{ .ns = 0 }, .zone = f.zone() };
    return at.local().date.epochDays();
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
    var styles = try zui.Styles.load(gpa, styles_file, null);
    defer styles.deinit();
    ui.styles = &styles;

    var dirs = try zui.paths.dirs(gpa, init.environ_map, app_id);
    defer dirs.deinit(gpa);
    var app = try App.init(gpa, io, dirs.config, dirs.data);
    defer app.deinit();
    var look: zui.LiveStyles = try .init(gpa, styles_path);
    defer look.deinit();
    if (builtin.mode == .debug) app.look = &look;

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "Tasks", null);
    defer window.close();
    try window.setAppId(app_id);
    // The size it had last time, and the desktop's style.
    if (zui.WindowState.load(&app.window)) |ws| ws.apply(&window) catch {};
    try ui.connectDesktop(init.environ_map);
    try app.attach(&ui);

    try ui.run(io, &window, &app, App.build);

    zui.WindowState.of(&window).save(&app.window) catch {};
    app.window.save() catch {};
}

// ---------------------------------------------------------------------
// Tests: the app on a headless window, driven through its accessibility
// tree as a person (or a screen reader) would.

const testing = std.testing;
const Headless = zui.headless.Window;
const Finder = zui.testing.Finder;

/// A preferences file with Ada's profile.
const ada = "{\"version\":1,\"value\":{\"name\":\"Ada Lovelace\",\"email\":\"ada@example.org\",\"key\":\"ZUI\"}}";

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
    styles: zui.Styles = undefined,
    app: App = undefined,
    w: ?Headless = null,
    /// The wall clock each step's window starts at.
    wall: i96 = noon,
    /// Each step's window's size.
    size: [2]i32 = .{ 1280, 800 },

    /// 9 December 2026 at noon, UTC: the wall clock in every step.
    const noon: i96 = (@as(i96, 20796) * std.time.s_per_day + 12 * std.time.s_per_hour) * std.time.ns_per_s;

    fn create(profile: bool) !*Harness {
        return createWith(if (profile) ada else null, null);
    }

    /// With `prefs` and `issues` as those files' bytes (null: none).
    fn createWith(prefs: ?[]const u8, issues: ?[]const u8) !*Harness {
        const h = try testing.allocator.create(Harness);
        errdefer testing.allocator.destroy(h);
        h.* = .{ .tmp = testing.tmpDir(.{}), .ui = zui.Ui.init(testing.allocator) };
        h.config_len = (try std.fmt.bufPrint(&h.config_dir, ".zig-cache/tmp/{s}/config", .{h.tmp.sub_path})).len;
        h.data_len = (try std.fmt.bufPrint(&h.data_dir, ".zig-cache/tmp/{s}/data", .{h.tmp.sub_path})).len;
        try h.sans.init(&h.ui);
        h.styles = try zui.Styles.load(testing.allocator, styles_file, null);
        h.ui.styles = &h.styles;
        if (prefs) |b| try h.put("config/" ++ prefs_name, b);
        if (issues) |b| try h.put("data/" ++ issues_name, b);
        h.app = try .init(testing.allocator, testing.io, h.configDir(), h.dataDir());
        try h.app.attach(&h.ui);
        return h;
    }

    fn put(h: *Harness, sub: []const u8, bytes: []const u8) !void {
        try h.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(sub).?);
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = bytes });
    }

    fn destroy(h: *Harness) void {
        if (h.w) |*w| w.close();
        h.app.deinit();
        h.ui.deinit();
        h.styles.deinit();
        h.tmp.cleanup();
        testing.allocator.destroy(h);
    }

    fn configDir(h: *const Harness) []const u8 {
        return h.config_dir[0..h.config_len];
    }
    fn dataDir(h: *const Harness) []const u8 {
        return h.data_dir[0..h.data_len];
    }

    /// The issues as the next launch reads them (saved first).
    fn saved(h: *Harness) !IssuesFile {
        try h.app.issues.save();
        return IssuesFile.load(testing.allocator, testing.io, h.dataDir(), issues_name, .{ .max_bytes = max_bytes });
    }

    fn savedPrefs(h: *Harness) !PrefsFile {
        try h.app.prefs_file.save();
        return PrefsFile.load(testing.allocator, testing.io, h.configDir(), prefs_name, .{});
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

    fn audit(h: *Harness) !void {
        var a = try zui.testing.audit(testing.allocator, .fromUi(&h.ui, h.w.?.bitmap()));
        defer a.deinit();
        try a.expectAccessible(.{});
    }
};

test "tasks: the first run asks for a profile, checks it, and keeps it" {
    const h = try Harness.create(false);
    defer h.destroy();
    try h.run();
    try testing.expect(h.has(.{ .role = .button, .label = "Get Started" }));
    try h.audit();

    // Nothing typed: each field says what it needs.
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(!h.app.hasProfile());
    try testing.expectEqual(3, try h.count(.{ .role = .alert, .label = "This is required." }));

    try h.fill(.{ .role = .text_input, .label = "Name" }, "Ada Lovelace");
    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada at example");
    try h.fill(.{ .role = .text_input, .label = "Key" }, "zui");
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(h.has(.{ .role = .alert, .label = "Enter an email address, like name@example.org." }));

    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada@example.org");
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(!h.app.hasProfile());
    try testing.expect(h.has(.{ .role = .alert, .label = "Use 2 to 5 capital letters, like ZUI." }));

    try h.fill(.{ .role = .text_input, .label = "Key" }, "ZUI");
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(h.app.hasProfile());

    // Saved: the next launch has it.
    var p = try h.savedPrefs();
    defer p.deinit();
    try testing.expectEqualStrings("ZUI", p.value.key.items);
    try testing.expectEqualStrings("Ada Lovelace", p.value.name.items);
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
    try testing.expectEqual(0, h.app.list().len);
    try testing.expect(h.has(.{ .role = .alert, .label_contains = "required" }));

    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    // A due date before the issue was made: the check across fields.
    try h.fill(.{ .role = .text_input, .label = "Due" }, "yesterday");
    try h.press(.enter, .{});
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(0, h.app.list().len);
    try testing.expect(h.has(.{ .role = .alert, .label = "Can't be before the issue was made." }));

    try h.fill(.{ .role = .text_input, .label = "Due" }, "tomorrow");
    try h.press(.enter, .{});
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(1, h.app.list().len);
    const it = h.app.list()[0];
    try testing.expectEqual(1, it.number);
    try testing.expectEqualStrings("Write the tutorial", it.title.items);
    try testing.expectEqualStrings("2026-12-10", it.due.items);
    try testing.expect(h.has(.{ .role = .label, .label = "ZUI-1" }));
    try h.audit();

    // The next launch reads it back.
    var again = try h.saved();
    defer again.deinit();
    try testing.expectEqual(1, again.value.issues.items.len);
    try testing.expectEqualStrings("Write the tutorial", again.value.issues.items[0].title.items);
    try testing.expectEqual(2, again.value.next_number);
}

test "tasks: the first version's issues.json is read, upgraded, and kept as .v1 by the first save" {
    const v1 = "{\"version\": 1, \"next_number\": 4, \"issues\": [{\"number\": 3, \"title\": \"Old one\", \"status\": \"in_progress\", \"due\": \"2026-12-18\", \"created\": 1, \"updated\": 2}]}";
    const h = try Harness.createWith(ada, v1);
    defer h.destroy();
    try testing.expectEqual(@as(?u32, 1), h.app.issues.upgraded_from);
    try h.run();
    try testing.expect(h.has(.{ .role = .label, .label = "ZUI-3" }));
    var again = try h.saved();
    defer again.deinit();
    try testing.expectEqual(4, again.value.next_number);
    try testing.expectEqual(Status.in_progress, again.value.issues.items[0].status);
    const kept = try h.tmp.dir.readFileAlloc(testing.io, "data/" ++ issues_name ++ ".v1", testing.allocator, .limited(1000));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(v1, kept);
}

test "tasks: a damaged issues file is kept aside and said so; two issues of one number are told apart" {
    {
        const h = try Harness.createWith(ada, "{ not json");
        defer h.destroy();
        try h.run();
        try testing.expectEqual(0, h.app.list().len);
        try testing.expect(h.has(.{ .role = .alert, .label_contains = issues_name ++ ".broken" }));
        const kept = try h.tmp.dir.readFileAlloc(testing.io, "data/" ++ issues_name ++ ".broken", testing.allocator, .limited(100));
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings("{ not json", kept);
    }
    const twice = "{\"version\":2,\"value\":{\"next_number\":2,\"issues\":[{\"number\":1,\"title\":\"x\"},{\"number\":1,\"title\":\"y\"}]}}";
    const h = try Harness.createWith(ada, twice);
    defer h.destroy();
    try testing.expectEqual(1, h.app.list()[0].number);
    try testing.expectEqual(2, h.app.list()[1].number);
    try testing.expectEqual(3, h.app.issues.value.next_number);
}

test "tasks: the style chosen in Preferences is the theme drawn with, and kept" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.comma, .{ .ctrl = true });
    try testing.expect(h.app.prefs_open);
    try h.click(.{ .role = .combobox, .label = "Style" });
    try h.click(.{ .role = .menuitem, .label = "Light" });
    try testing.expect(!h.ui.follow_system);
    try testing.expectEqual(zui.Theme.light, h.ui.theme);
    var p = try h.savedPrefs();
    defer p.deinit();
    try testing.expectEqual(Style.light, p.value.style);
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
    try testing.expectEqual(2, h.app.list().len);
}

fn issue(h: *Harness, number: u32) ?*Issue {
    return &h.app.list()[h.app.find(number) orelse return null];
}

test "tasks: a title too short is refused; an issue edited keeps its number and when it was made" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    const made = issue(h, 1).?.created;

    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try testing.expect(h.app.editing == .issue and h.app.editing.issue == 1);
    // The row clicked is selected and focused: its text still reads.
    // The second save's toast stays left of the drawer (`toastsIn`).
    try h.audit();
    try h.fill(.{ .role = .text_input, .label = "Title" }, "ab");
    try h.press(.s, .{ .ctrl = true });
    try testing.expect(h.has(.{ .role = .alert, .label = "At least 3 characters." }));
    try testing.expectEqualStrings("Write the tutorial", issue(h, 1).?.title.items);
    // The drawer open, an error showing: still accessible.
    try h.audit();

    // The next day: edited, it keeps its number and when it was made.
    h.wall += std.time.ns_per_day;
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the whole tutorial");
    try h.press(.s, .{ .ctrl = true });
    const it = issue(h, 1).?;
    try testing.expectEqualStrings("Write the whole tutorial", it.title.items);
    try testing.expectEqual(made, it.created);
    try testing.expect(it.updated > made);
    try testing.expectEqual(2, h.app.list().len);
}

test "tasks: the filter and the search choose the rows, worked out again only when they change" {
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
    // Nothing they're made of changed: the rows aren't worked out again.
    const before = h.app.rows.deps;
    try h.run();
    const after = h.app.rows.deps;
    try testing.expectEqual(before.len, after.len);
    for (before.seen[0..before.len], after.seen[0..after.len]) |a, b| try testing.expectEqual(a.seen, b.seen);
    // A change to the issues moves what they're made of.
    try h.click(.{ .role = .label, .label = "ZUI-2" });
    try h.press(.s, .{ .ctrl = true });
    try testing.expect(h.app.rows.deps.seen[0].seen != before.seen[0].seen);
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
    try testing.expect(issue(h, 1) == null);
    {
        var saved = try h.saved();
        defer saved.deinit();
        try testing.expectEqual(1, saved.value.issues.items.len);
    }
    try h.click(.{ .role = .button, .label = "Undo" });
    try testing.expect(issue(h, 1) != null);
    var saved = try h.saved();
    defer saved.deinit();
    try testing.expectEqual(2, saved.value.issues.items.len);
    // Numbers aren't given again: the next is still 3.
    try testing.expectEqual(3, saved.value.next_number);
}

test "tasks: Ctrl+Z undoes a save, an edit and a status change; Ctrl+Shift+Z redoes them" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try h.click(.{ .role = .combobox, .label = "Status" });
    try h.click(.{ .role = .menuitem, .label = "In progress" });
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(Status.in_progress, issue(h, 1).?.status);
    try h.press(.z, .{ .ctrl = true });
    try testing.expectEqual(Status.todo, issue(h, 1).?.status);
    try h.press(.z, .{ .ctrl = true });
    try testing.expect(issue(h, 2) == null);
    try testing.expectEqual(2, h.app.issues.value.next_number);
    try h.press(.z, .{ .ctrl = true, .shift = true });
    try h.press(.z, .{ .ctrl = true, .shift = true });
    try testing.expectEqual(Status.in_progress, issue(h, 1).?.status);
    try testing.expectEqual(Status.done, issue(h, 2).?.status);
}

test "tasks: an undo that takes away the issue in the drawer closes the drawer" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.click(.{ .role = .label, .label = "ZUI-2" });
    try testing.expect(h.app.editing == .issue);
    try h.press(.z, .{ .ctrl = true });
    try testing.expect(issue(h, 2) == null);
    try testing.expect(h.app.editing == .none);
}

test "tasks: behind Preferences, Ctrl+Z and Ctrl+Shift+Z leave the issues alone" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.press(.comma, .{ .ctrl = true });
    try testing.expect(h.app.prefs_open);
    // The Style row, not a text field: nothing in the dialog takes it.
    zui.testing.focus(&h.ui, try h.one(.{ .role = .combobox, .label = "Style" }));
    _ = try h.window();
    try h.run();
    try h.press(.z, .{ .ctrl = true });
    try testing.expect(issue(h, 2) != null);
    try h.press(.escape, .{});
    try testing.expect(!h.app.prefs_open);
    try h.press(.z, .{ .ctrl = true });
    try testing.expect(issue(h, 2) == null);
    try h.press(.comma, .{ .ctrl = true });
    zui.testing.focus(&h.ui, try h.one(.{ .role = .combobox, .label = "Style" }));
    _ = try h.window();
    try h.run();
    try h.press(.z, .{ .ctrl = true, .shift = true });
    try testing.expect(issue(h, 2) == null);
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
    var p = try h.savedPrefs();
    defer p.deinit();
    try testing.expectEqualStrings("ada@example.com", p.value.email.items);
    try testing.expectEqualStrings("WEB", p.value.key.items);
}

test "tasks: a save that fails says so, keeps the issues, and the warning goes once one works" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    // A file where the data directory goes: nothing can be saved.
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = h.dataDir(), .data = "" });
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectError(error.NotDir, h.app.issues.save());
    try h.run();
    try testing.expect(h.has(.{ .role = .alert, .label_contains = "couldn't be saved" }));
    try testing.expectEqual(1, h.app.list().len);

    try std.Io.Dir.cwd().deleteFile(testing.io, h.dataDir());
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Fix the build");
    try h.press(.s, .{ .ctrl = true });
    var saved = try h.saved();
    defer saved.deinit();
    try testing.expectEqual(2, saved.value.issues.items.len);
    try h.run();
    try testing.expect(!h.has(.{ .role = .alert, .label_contains = "couldn't be saved" }));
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
    try testing.expectEqual(0, h.app.list().len);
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
    try testing.expectEqual(1, h.app.list().len);
    try testing.expectEqualStrings("Write the tutorial", h.app.list()[0].title.items);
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
    const h = try Harness.createWith("{\"version\":1,\"value\":{\"name\":\"élodie ünal\",\"email\":\"e@example.org\",\"key\":\"ZUI\"}}", null);
    defer h.destroy();
    try h.run();
    try testing.expect(h.has(.{ .role = .label, .label = "ÉÜ" }));
}

test "tasks: preferences that can't be saved say so" {
    const h = try Harness.create(false);
    defer h.destroy();
    try h.run();
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = h.configDir(), .data = "" });
    try h.fill(.{ .role = .text_input, .label = "Name" }, "Ada Lovelace");
    try h.fill(.{ .role = .text_input, .label = "Email" }, "ada@example.org");
    try h.fill(.{ .role = .text_input, .label = "Key" }, "ZUI");
    try h.click(.{ .role = .button, .label = "Get Started" });
    try testing.expect(h.app.hasProfile());
    try testing.expectError(error.NotDir, h.app.prefs_file.save());
    try h.run();
    try testing.expect(h.has(.{ .role = .alert, .label_contains = "preferences couldn't be saved" }));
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
    const ten_days_ago = @divFloor(Harness.noon, std.time.ns_per_s) - 10 * std.time.s_per_day;
    var buf: [256]u8 = undefined;
    const file = try std.fmt.bufPrint(&buf, "{{\"version\":2,\"value\":{{\"next_number\":2,\"issues\":[{{\"number\":1,\"title\":\"Soon\",\"due\":\"2026-12-10\",\"created\":{d},\"updated\":{d}}}]}}}}", .{ ten_days_ago, ten_days_ago });
    const h = try Harness.createWith(ada, file);
    defer h.destroy();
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
    try testing.expectEqual(1, h.app.list().len);
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Late one, edited");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqualStrings("Late one, edited", h.app.list()[0].title.items);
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
    try testing.expectEqual(0, h.app.list().len);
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
    try testing.expectEqual(0, h.app.list().len);
    try h.fill(.{ .role = .text_input, .label = "Due" }, "tomorrow");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(1, h.app.list().len);
    try testing.expectEqualStrings("2026-12-10", h.app.list()[0].due.items);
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
    try testing.expectEqual(0, h.app.list().len);
    try testing.expect(h.has(.{ .role = .alert, .label = "Can't be before the issue was made." }));
}

test "tasks: a title is checked as it will be saved, spaces trimmed" {
    const h = try Harness.create(true);
    defer h.destroy();
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, " ab ");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqual(0, h.app.list().len);
    try testing.expect(h.has(.{ .role = .alert, .label = "At least 3 characters." }));
    try h.fill(.{ .role = .text_input, .label = "Title" }, " abc ");
    try h.press(.s, .{ .ctrl = true });
    try testing.expectEqualStrings("abc", h.app.list()[0].title.items);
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
    h.app.issues.gpa = failing.allocator();
    try h.click(.{ .role = .button, .label = "Undo" });
    h.app.issues.gpa = testing.allocator;
    try testing.expect(issue(h, 2) == null);
    try testing.expect(h.app.undo_failed);
    try h.click(.{ .role = .button, .label = "Undo" });
    try testing.expect(issue(h, 2) != null);
    try testing.expect(!h.app.undo_failed);
}

test "tasks: its styles file loads, every style it names in it, nothing under its contrast minimum" {
    var s = try zui.Styles.load(testing.allocator, styles_file, null);
    defer s.deinit();
    for ([_][]const u8{ "card", "issue" }) |n| if (s.get(n) == null) return error.TestMissingStyle;
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectEqual(0, try s.audit(&w));
}

test "tasks: a Redo that fails says to try Redo again, not Undo" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.press(.z, .{ .ctrl = true }); // ZUI-2's creation undone
    try testing.expect(issue(h, 2) == null);
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    h.app.issues.gpa = failing.allocator();
    try h.press(.z, .{ .ctrl = true, .shift = true });
    h.app.issues.gpa = testing.allocator;
    try testing.expect(issue(h, 2) == null);
    try testing.expect(h.app.undo_failed);
    var buf: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, h.app.problemText(&buf).?, "Try Redo again") != null);
}

test "tasks: a save after a failed Redo takes its warning away" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.press(.z, .{ .ctrl = true });
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    h.app.issues.gpa = failing.allocator();
    try h.press(.z, .{ .ctrl = true, .shift = true });
    h.app.issues.gpa = testing.allocator;
    try testing.expect(h.app.undo_failed);
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Another");
    try h.press(.s, .{ .ctrl = true });
    try testing.expect(!h.app.undo_failed);
}

test "tasks: repeated numbers get unused ones, even beside the largest" {
    const big = std.math.maxInt(u32);
    const h = try Harness.createWith(null, std.fmt.comptimePrint(
        "{{\"version\":1,\"value\":{{\"next_number\":1,\"issues\":[{{\"number\":1,\"title\":\"a\"}},{{\"number\":1,\"title\":\"b\"}},{{\"number\":{d},\"title\":\"c\"}}]}}}}",
        .{big},
    ));
    defer h.destroy();
    const list = h.app.list();
    try testing.expectEqual(3, list.len);
    for (list, 0..) |a, i| for (list[0..i]) |b| try testing.expect(a.number != b.number);
}

test "tasks: the delete toast's Undo brings the issue back whatever field had the keys" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try h.click(.{ .role = .button, .label = "Delete" });
    // The search field focused, with typing it could undo.
    try h.fill(.{ .role = .search_input, .label = "Search issues" }, "Write");
    try h.click(.{ .role = .button, .label = "Undo" });
    try testing.expect(issue(h, 1) != null);
}

test "tasks: an undo of the open issue's saved change puts its form back as the issue is" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Renamed");
    try h.press(.s, .{ .ctrl = true });
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    zui.testing.focus(&h.ui, try h.one(.{ .role = .combobox, .label = "Status" }));
    _ = try h.window();
    try h.run();
    try h.press(.z, .{ .ctrl = true });
    try testing.expectEqualStrings("Write the tutorial", issue(h, 1).?.title.items);
    try testing.expectEqualStrings("Write the tutorial", h.app.draft.values.title.items);
}

test "tasks: an undo of another issue leaves the open issue's form and its focus alone" {
    const h = try Harness.create(true);
    defer h.destroy();
    try twoIssues(h);
    try h.click(.{ .role = .label, .label = "ZUI-1" });
    zui.testing.focus(&h.ui, try h.one(.{ .role = .combobox, .label = "Status" }));
    _ = try h.window();
    try h.run();
    const before = h.ui.input.focused;
    try h.press(.z, .{ .ctrl = true }); // ZUI-2's creation
    try testing.expect(issue(h, 2) == null);
    try testing.expect(h.app.editing == .issue);
    try testing.expectEqual(before, h.ui.input.focused);
}

test "tasks: a new issue beside the largest number takes an unused one" {
    const big = std.math.maxInt(u32);
    const h = try Harness.createWith("{\"version\":1,\"value\":{\"name\":\"Ada Lovelace\",\"email\":\"ada@example.org\",\"key\":\"ZUI\"}}", std.fmt.comptimePrint(
        "{{\"version\":1,\"value\":{{\"next_number\":1,\"issues\":[{{\"number\":{d},\"title\":\"c\"}}]}}}}",
        .{big},
    ));
    defer h.destroy();
    try h.run();
    try h.press(.n, .{ .ctrl = true });
    try h.fill(.{ .role = .text_input, .label = "Title" }, "Next");
    try h.press(.s, .{ .ctrl = true });
    const list = h.app.list();
    try testing.expectEqual(2, list.len);
    try testing.expect(list[0].number != list[1].number);
}
