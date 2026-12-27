// SPDX-License-Identifier: MIT

//! Preferences dialog: an app's settings, by page, with a search over
//! every row (libadwaita's `AdwPreferencesDialog`).
//!
//!     // app.prefs: zui.widgets.Preferences = .{}
//!     if (try zui.widgets.beginPreferencesDialog(f, @src(), &app.prefs_open, gpa, &app.prefs, &pages, .{})) |built| {
//!         var d = built;
//!         while (try d.next()) |p| {
//!             if (eql(u8, p.name, "general")) try general(f, p.rect, &app.prefs); // a row: try app.prefs.push(f, "advanced", "Advanced")
//!             if (eql(u8, p.name, "advanced")) try advanced(f, p.rect);
//!         }
//!         try d.end();
//!     }
//!
//! A modal dialog within the window, its title at the top. On the left a
//! sidebar: a search field over a `list` of the pages ("Pages", icon and
//! title), the page shown selected; a click or the arrows show another.
//! On the right the page, built by the app (preferences groups and rows,
//! `preferences.zig`) on a navigation view (`navigation.zig`): a row can
//! push a sub-page (`Preferences.push`), with a back button, Alt+Left
//! and Escape back.
//!
//! The search looks through every page's rows, as each `Page` lists them
//! (`Page.rows`: their titles and subtitles; a page not shown isn't
//! built, so the dialog can't find its rows itself). Its results, best
//! first (`Frame.rank`), take the pages' place in the sidebar, each with
//! its page ("General › Reset sub-tasks"); a click, Enter on the list,
//! or Enter in the field (the first result) opens the row's page (and
//! the sub-page it is on, `SearchRow.sub`) and focuses the row: the
//! control named by its title. A row hidden on its page (in a closed
//! expander) the page opens while `PreferencesDialog.seeking` names it.
//! Nothing found: a `status` "No Results Found". Escape goes back from
//! a sub-page, then clears the search, then closes the dialog, wherever
//! the focus is in it.
//!
//! Narrower than `narrow_width`, sidebar and page fold into one
//! navigation view: the search and the pages list first, a page pushed
//! over it when picked.
//!
//! The search field has the focus as the dialog opens; closed, the focus
//! goes back where it was (`dialog.zig`).
//!
//! Spec: https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.PreferencesDialog.html

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Icon = @import("../icons/icons.zig").Icon;
const common = @import("common.zig");
const dialog = @import("dialog.zig");
const audit = @import("../core/audit.zig");
const icon_mod = @import("icon.zig");
const label = @import("label.zig");
const list = @import("list.zig");
const navigation = @import("navigation.zig");
const Navigation = navigation.Navigation;
const search_field = @import("search_field.zig");
const view_stack = @import("view_stack.zig");
const button = @import("button.zig");
const lucide = @import("../icons/lucide.zig");

/// A row the search finds: what its node is named, and its subtitle.
pub const SearchRow = struct {
    /// Its control's name, as the page builds it: what is focused.
    title: []const u8,
    subtitle: []const u8 = "",
    /// The sub-page it is on, pushed over its page when the search picks
    /// it; null: on the page itself.
    sub: ?SubPage = null,

    /// A sub-page: its name (`next`'s `Built.name`) and title.
    pub const SubPage = struct { name: []const u8, title: []const u8 };
};

/// A page of preferences.
pub const Page = struct {
    /// Tells pages apart (`next`'s `Built.name`); unique among the
    /// pages and their sub-pages, at most `navigation.max_name` bytes.
    name: []const u8,
    /// In the sidebar and over the page, at most `navigation.max_title`.
    title: []const u8,
    icon: ?Icon = null,
    /// The rows the search finds on it, as the page builds them (their
    /// sub-pages' too: picking one opens the page).
    rows: []const SearchRow = &.{},
};

/// How a preferences dialog is built.
pub const Options = struct {
    /// Tells apart dialogs built by the same call (in a loop).
    key: u64 = 0,
    title: []const u8 = "Preferences",
};

/// Narrower than this (logical pixels, the dialog's inside), sidebar and
/// page fold into one navigation view.
pub const narrow_width = 520;

/// The pages list's name on the navigation stack while narrow.
const pages_name = "zui.preferences.pages";

/// Frames a row picked in the search waits for its page to build it.
const seek_frames = 3;

/// The dialog's state, the app's: which page, the sub-pages over it,
/// the search. Plain data, kept across frames.
pub const Preferences = struct {
    /// The page shown (an index into the pages).
    page: usize = 0,
    /// The stack shown right of the sidebar: the page at the root, its
    /// sub-pages over it. Narrow, the pages list is under the page.
    nav: Navigation = .{},
    /// Last frame was narrow.
    narrow: bool = false,
    /// The search, edited by its field (`gpa`'s).
    query: std.ArrayList(u8) = .empty,
    /// A row picked in the search, focused once its page built it.
    seek: ?Hit = null,
    seek_tries: u8 = 0,
    /// The selected result while searching.
    result: usize = 0,

    /// Frees the search text; `gpa` is the allocator given to
    /// `beginPreferencesDialog`, which owns it.
    pub fn deinit(p: *Preferences, gpa: std.mem.Allocator) void {
        p.query.deinit(gpa);
    }

    /// Pushes the sub-page `name` titled `title` over the page shown (a
    /// row with a "›"); built by the app when `next` gives it.
    pub fn push(p: *Preferences, f: *const Ui.Frame, name: []const u8, title: []const u8) error{ TooDeep, TooLong }!void {
        // Room kept for the pages list a narrow dialog puts under them.
        if (!p.narrow and p.nav.len + 1 >= navigation.max_depth) return error.TooDeep;
        try p.nav.push(f, name, title);
    }

    /// Shows page `k` of `pages`, its sub-pages gone.
    fn show(p: *Preferences, f: *const Ui.Frame, pages: []const Page, k: usize) void {
        p.page = k;
        if (p.narrow) {
            p.nav = .root(pages_name, "");
            p.nav.push(f, pages[k].name, pages[k].title) catch {};
        } else p.nav = .root(pages[k].name, pages[k].title);
    }
};

const State = struct { was_open: bool = false };

/// The dialog's size, logical pixels (within the window).
const dialog_w = 860;
const dialog_h = 600;
const sidebar_w = 240;

/// A row of a page, for the search.
const Hit = struct { page: usize, row: usize };

/// The rows' titles and subtitles for `Frame.rank`.
const Haystack = struct {
    texts: []const []const u8,

    pub fn label(h: Haystack, k: usize) ?[]const u8 {
        return h.texts[k];
    }
};

/// A preferences dialog being built: `next` gives its pages.
pub const PreferencesDialog = struct {
    /// Ends the dialog, after its page.
    pub fn end(v: *PreferencesDialog) !void {
        return endPreferencesDialog(v.f, v);
    }

    f: *Ui.Frame,
    id: Id,
    gpa: std.mem.Allocator,
    prefs: *Preferences,
    pages: []const Page,
    opts: Options,
    /// The dialog's inside (below its title).
    inside: Rect,
    /// The dialog it is in, ended by `end`.
    dialog: dialog.DialogView,
    view: navigation.NavigationView,
    /// The first node of the page shown, once `next` gave it.
    page_nodes: ?usize = null,
    opts_open: *bool,
    /// Close pressed this frame (built in `begin`, taken at `end`).
    close_pressed: bool = false,
    /// Opened this frame: the search field takes the focus at `end`.
    opening: bool = false,
    /// The search field's id this frame (`.none` where not built).
    search: Id = .none,

    /// The row a search picked while it is sought: its page's builder
    /// opens what hides it (an expander row) so it can be focused.
    pub fn seeking(d: *const PreferencesDialog) ?SearchRow {
        const h = d.prefs.seek orelse return null;
        if (h.page >= d.pages.len or h.row >= d.pages[h.page].rows.len) return null;
        return d.pages[h.page].rows[h.row];
    }

    /// The next page for the app to build (`Built.name` a `Page.name` or
    /// a sub-page's), or null once every page is built.
    pub fn next(d: *PreferencesDialog) !?view_stack.Built {
        while (try d.view.next()) |b| {
            if (std.mem.eql(u8, b.name, pages_name)) {
                try sidebar(d, b.rect);
                continue;
            }
            if (!b.leaving) d.page_nodes = d.f.semantics.nodes.items.len;
            return b;
        }
        return null;
    }
};

/// While `open.*`, the preferences dialog over `pages` (at least one);
/// `gpa` is the search text's allocator. Null while closed; else build
/// the pages `next` gives, then call its `end`. Opened, the
/// search is cleared.
pub fn beginPreferencesDialog(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, open: *bool, gpa: std.mem.Allocator, prefs: *Preferences, pages: []const Page, opts: Options) !?PreferencesDialog {
    std.debug.assert(pages.len > 0); // a dialog of no pages
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    const opening = open.* and !st.was_open;
    if (opening) {
        prefs.query.clearRetainingCapacity();
        prefs.seek = null;
        prefs.result = 0;
    }
    st.was_open = open.*;
    prefs.page = @min(prefs.page, pages.len - 1);
    try f.pushId(id);
    const s = f.scale;
    const margin = 2 * @round(f.theme.spacing.xl * s);
    const dw = @round(@min(dialog_w * s, @max(0, f.width - margin)));
    const dh = @round(@min(dialog_h * s, @max(0, f.height - margin)));
    const dlg = try dialog.beginDialog(f, @src(), open, dw, dh, .{ .title = opts.title }) orelse {
        f.popId();
        return null;
    };
    const in = dlg.rect;
    const narrow = in.w / s < narrow_width;
    if (prefs.nav.len == 0) {
        prefs.narrow = narrow;
        prefs.nav = if (narrow) .root(pages_name, "") else .root(pages[prefs.page].name, pages[prefs.page].title);
    } else if (narrow != prefs.narrow) {
        fold(prefs, pages, narrow);
    }
    var d: PreferencesDialog = .{ .f = f, .id = id, .gpa = gpa, .prefs = prefs, .pages = pages, .opts = opts, .inside = in, .dialog = dlg, .view = undefined, .opts_open = open, .opening = opening };
    // Close, on the title's row: built first, so Tab reaches it before
    // what's under it, as it reads (#1038); its press taken at `end`.
    const th = common.controlHeight(f);
    const ty = in.y - th - @round(f.theme.spacing.sm * s);
    d.close_pressed = try button.iconButton(f, @src(), .{ .x = in.x + in.w - th, .y = ty, .w = th, .h = th }, lucide.x, "Close", .{ .variant = .flat });
    var body = in;
    if (!narrow) {
        const side = @round(@min(sidebar_w * s, in.w * 0.4));
        try sidebar(&d, .{ .x = in.x, .y = in.y, .w = side, .h = in.h });
        const gap = @round(f.theme.spacing.lg * s);
        const edge = @max(1, @round(s));
        try f.draw(.{ .rect = .{ .bounds = .{ .x = in.x + side + @round(gap / 2), .y = in.y, .w = edge, .h = in.h }, .color = f.theme.colors.border } });
        body = .{ .x = in.x + side + gap, .y = in.y, .w = @max(0, in.w - side - gap), .h = in.h };
    }
    d.view = try navigation.beginNavigationView(f, @src(), body, &prefs.nav, .{});
    return d;
}

/// Sidebar and page into one navigation (`narrow`), or out of it: the
/// pages list put under the stack, or taken off it.
fn fold(prefs: *Preferences, pages: []const Page, narrow: bool) void {
    const n = &prefs.nav;
    n.popped = null;
    prefs.narrow = narrow;
    if (narrow) {
        if (n.len == navigation.max_depth) n.len -= 1; // the deepest sub-page goes
        std.mem.copyBackwards(navigation.Entry, n.entries[1 .. n.len + 1], n.entries[0..n.len]);
        n.entries[0] = Navigation.root(pages_name, "").entries[0]; // the dialog's title says it
        n.len += 1;
    } else if (n.len >= 2) {
        std.mem.copyForwards(navigation.Entry, n.entries[0 .. n.len - 1], n.entries[1..n.len]);
        n.len -= 1;
    } else {
        n.* = .root(pages[prefs.page].name, pages[prefs.page].title);
    }
}

/// The search field over the pages, or over the rows it finds.
fn sidebar(d: *PreferencesDialog, rect: Rect) !void {
    const f = d.f;
    const prefs = d.prefs;
    const s = f.scale;
    const row_h = common.controlHeight(f);
    const gap = @round(f.theme.spacing.md * s);
    const pad = @round(f.theme.spacing.md * s);
    const sr = try search_field.searchField(f, @src(), .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = row_h }, d.gpa, &prefs.query, .{ .placeholder = "Search Preferences", .delay_ms = 0 });
    d.search = sr.id;
    const lr: Rect = .{ .x = rect.x, .y = rect.y + row_h + gap, .w = rect.w, .h = @max(0, rect.h - row_h - gap) };
    if (prefs.query.items.len == 0) {
        var sel = prefs.page;
        var l = try list.beginList(f, @src(), lr, d.pages.len, &sel, .{ .label = "Pages" });
        while (try l.next()) |row| {
            const p = d.pages[row.index];
            f.semantics.nodes.items[row.node].label = p.title;
            const icon_w: f32 = if (p.icon != null) row.rect.h else 0;
            if (p.icon) |ic| try icon_mod.icon(f, .{ .x = row.rect.x + pad / 2, .y = row.rect.y, .w = icon_w, .h = row.rect.h }, ic, .{ .size = 16 });
            try label.draw(f, .{ .x = row.rect.x + pad + icon_w, .y = row.rect.y, .w = @max(0, row.rect.w - 2 * pad - icon_w), .h = row.rect.h }, p.title, .{});
        }
        const r = try l.end();
        // Wide, moving the selection shows the page; narrow, a pick
        // pushes it.
        if (r.pressed orelse r.activated) |k| {
            prefs.show(f, d.pages, k);
        } else if (r.changed) {
            if (prefs.narrow) prefs.page = sel else prefs.show(f, d.pages, sel);
        }
        return;
    }
    // Searching: every page's rows, ranked by title and subtitle.
    var hits: std.ArrayList(Hit) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    for (d.pages, 0..) |p, pk| for (p.rows, 0..) |row, rk| {
        try hits.append(f.arena, .{ .page = pk, .row = rk });
        try texts.append(f.arena, if (row.subtitle.len > 0) try std.fmt.allocPrint(f.arena, "{s} {s}", .{ row.title, row.subtitle }) else row.title);
    };
    const ranked = try f.rank(d.id, prefs.query.items, hits.items.len, Haystack{ .texts = texts.items });
    if (ranked.len == 0) {
        const r: Rect = .{ .x = lr.x, .y = lr.y, .w = lr.w, .h = row_h };
        try f.describe(.{ .id = .none, .role = .status, .label = "No Results Found", .bounds = r });
        try label.draw(f, r, "No Results Found", .{ .@"align" = .center, .color = f.theme.colors.text_muted });
        return;
    }
    prefs.result = @min(prefs.result, ranked.len - 1);
    var l = try list.beginList(f, @src(), lr, ranked.len, &prefs.result, .{ .label = "Results" });
    while (try l.next()) |row| {
        const h = hits.items[ranked[row.index]];
        const p = d.pages[h.page];
        const title = p.rows[h.row].title;
        f.semantics.nodes.items[row.node].label = try std.fmt.allocPrint(f.arena, "{s} \u{203a} {s}", .{ p.title, title });
        const ir: Rect = .{ .x = row.rect.x + pad, .y = row.rect.y, .w = @max(0, row.rect.w - 2 * pad), .h = row.rect.h };
        const pw = @min(ir.w / 2, (try label.content(f, p.title, .{ .role = .caption })).max_width);
        try label.draw(f, .{ .x = ir.x, .y = ir.y, .w = @max(0, ir.w - pw - pad), .h = ir.h }, title, .{});
        try label.draw(f, .{ .x = ir.x + ir.w - pw, .y = ir.y, .w = pw, .h = ir.h }, p.title, .{ .role = .caption });
    }
    const r = try l.end();
    const pick: ?usize = r.pressed orelse r.activated orelse if (sr.submitted) 0 else null;
    if (pick) |k| {
        const h = hits.items[ranked[k]];
        prefs.seek = h;
        prefs.seek_tries = seek_frames;
        prefs.query.clearRetainingCapacity();
        prefs.result = 0;
        prefs.show(f, d.pages, h.page);
        if (d.pages[h.page].rows[h.row].sub) |sub| prefs.push(f, sub.name, sub.title) catch {};
    }
}

/// A role a search's row may be: one the user acts on.
fn isControl(r: Role) bool {
    return audit.interactive(r) or r == .@"switch";
}

/// Ends the dialog `beginPreferencesDialog` started: its close button,
/// then the row a search picked focused once its page holds it.
fn endPreferencesDialog(f: *Ui.Frame, d: *PreferencesDialog) !void {
    try d.view.end();
    const prefs = d.prefs;
    if (d.seeking()) |row| {
        // The row's control: named by the title, as its label and its
        // group may be too.
        if (d.page_nodes) |from| for (f.semantics.nodes.items[from..]) |n| {
            if (n.id != .none and isControl(n.role) and std.mem.eql(u8, n.label, row.title)) {
                f.focus(n.id);
                prefs.seek = null;
                break;
            }
        };
        if (prefs.seek_tries > 0) prefs.seek_tries -= 1;
        if (prefs.seek_tries == 0) prefs.seek = null;
    } else prefs.seek = null;
    // Escape not taken by what's in it (a popup, a field clearing its
    // own text, a page going back with the focus in it): back from a
    // sub-page, then the search cleared, wherever the focus is; else
    // `DialogView.end` closes it.
    if (!f.escape_taken and dialog.onTop(f)) for (f.events) |e| {
        if (e != .key or !e.key.pressed or e.key.sym != .escape or e.key.repeat) continue;
        if (prefs.nav.len > 1) {
            prefs.nav.pop();
        } else if (prefs.query.items.len > 0) {
            prefs.query.clearRetainingCapacity();
            prefs.result = 0;
        } else break;
        f.escape_taken = true;
        break;
    };
    if (d.close_pressed) d.opts_open.* = false;
    const before = f.input.?.focused;
    try d.dialog.end();
    // Opened: the search field, not Close (built first for Tab's order),
    // only when the dialog gave its first control the focus just now: a
    // child dialog opened with it keeps its own (review of #1038).
    if (d.opening and d.search != .none and f.input.?.focused != before) f.focus(d.search);
    f.popId();
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const preferences = @import("preferences.zig");
const Node = @import("../core/semantics.zig").Node;
const Role = @import("../core/semantics.zig").Role;
const Theme = @import("../core/theme.zig").Theme;

const demo = [_]Page{
    .{ .name = "general", .title = "General", .icon = lucide.settings, .rows = &.{
        .{ .title = "Reset sub-tasks", .subtitle = "When a task is done again" },
        .{ .title = "Advanced" },
        .{ .title = "Keep logs", .sub = .{ .name = "advanced", .title = "Advanced" } },
    } },
    .{ .name = "appearance", .title = "Appearance", .icon = lucide.palette, .rows = &.{
        .{ .title = "Dark theme" },
        .{ .title = "Large text", .subtitle = "Bigger fonts everywhere" },
    } },
};

const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    open: bool = true,
    prefs: Preferences = .{},
    w: f32 = 800,
    h: f32 = 600,
    built: [4][]const u8 = undefined,
    count: usize = 0,
    reset: bool = false,
    logs: bool = false,
    /// The Look group's title.
    look: []const u8 = "Look",
    /// The row `seeking` gave while a frame was built, if any.
    sought: ?[]const u8 = null,
    dark: bool = true,
    large: bool = false,
    /// A button outside the dialog: where the focus was before it opened.
    outside: Id = .none,
    /// Leave the frame for `t.render` to end.
    rendering: bool = false,
    /// A child dialog the General page opens over it (review of #1038).
    child: bool = false,

    fn deinit(s: *Scene) void {
        s.prefs.deinit(testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(s.w, s.h, 1);
        const f = &s.f;
        s.outside = f.id(@src(), 0);
        _ = try f.interact(s.outside, .{ .x = 0, .y = 0, .w = 40, .h = 24 }, .{ .click = true, .focus = true });
        s.count = 0;
        if (try beginPreferencesDialog(f, @src(), &s.open, testing.allocator, &s.prefs, &demo, .{})) |dialog_built| {
            var d = dialog_built;
            if (d.seeking()) |row| s.sought = row.title;
            while (try d.next()) |p| {
                s.built[s.count] = p.name;
                s.count += 1;
                const at: Rect = .{ .x = p.rect.x + 12, .y = p.rect.y + 12, .w = @max(0, p.rect.w - 24), .h = p.rect.h };
                if (std.mem.eql(u8, p.name, "general")) {
                    var g = try preferences.beginPreferencesGroup(f, @src(), at, "Tasks", "", .{});
                    _ = try g.switchRow(@src(), "Reset sub-tasks", &s.reset, .{ .subtitle = "When a task is done again" });
                    if (try g.actionRow(@src(), "Advanced", .{ .end_icon = lucide.chevron_right })) try s.prefs.push(f, "advanced", "Advanced");
                    _ = try g.end();
                    if (try @import("dialog.zig").beginDialog(f, @src(), &s.child, 200, 120, .{ .title = "Child" })) |cd| {
                        _ = try button.button(f, @src(), .{ .x = cd.rect.x, .y = cd.rect.y, .w = 80, .h = 30 }, "Inside", .{});
                        try cd.end();
                    }
                } else if (std.mem.eql(u8, p.name, "advanced")) {
                    var g = try preferences.beginPreferencesGroup(f, @src(), at, "", "", .{});
                    _ = try g.switchRow(@src(), "Keep logs", &s.logs, .{});
                    _ = try g.end();
                } else if (std.mem.eql(u8, p.name, "appearance")) {
                    var g = try preferences.beginPreferencesGroup(f, @src(), at, s.look, "", .{});
                    _ = try g.switchRow(@src(), "Dark theme", &s.dark, .{});
                    _ = try g.switchRow(@src(), "Large text", &s.large, .{ .subtitle = "Bigger fonts everywhere" });
                    _ = try g.end();
                }
            }
            try d.end();
        }
        if (!s.rendering) try f.end();
    }

    fn node(s: *Scene, role: Role, text: []const u8) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, text)) return n;
        return null;
    }

    fn clickOn(s: *Scene, role: Role, text: []const u8) !void {
        const b = (s.node(role, text) orelse return error.NoNode).bounds;
        t_ui.click(&s.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    }

    fn focused(s: *Scene) Id {
        return s.t.ui.input.focused;
    }

    /// Frames until the page shown settles (slides and fades done).
    fn settle(s: *Scene) !void {
        try s.frame();
        s.t.ui.clock_ms += 1000;
        try s.frame();
        try s.frame();
    }

    fn shows(s: *Scene, name: []const u8) bool {
        for (s.built[0..s.count]) |b| if (std.mem.eql(u8, b, name)) return true;
        return false;
    }

    fn typeText(s: *Scene, text: []const u8) void {
        t_ui.typeText(&s.t.ui, text);
    }
};

test "#698: a sidebar of pages (a list named Pages, the shown one selected) beside the page, a tab panel named by its title; the search field focused on opening" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.dialog, "Preferences") != null);
    try testing.expect(s.node(.list, "Pages") != null);
    try testing.expect(s.node(.list_item, "General").?.state.selected);
    try testing.expect(!s.node(.list_item, "Appearance").?.state.selected);
    try testing.expect(s.node(.tab_panel, "General") != null);
    try testing.expect(s.shows("general") and !s.shows("appearance"));
    const field = s.node(.search_input, "Search Preferences").?;
    try testing.expectEqual(field.id, s.focused());
}

test "#698: pages switch by a click and by the arrows" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.clickOn(.list_item, "Appearance");
    try s.settle();
    try testing.expectEqual(1, s.prefs.page);
    try testing.expect(s.shows("appearance") and !s.shows("general"));
    try testing.expect(s.node(.tab_panel, "Appearance") != null);
    // The list has the focus now: Up goes back.
    t_ui.key(&s.t.ui, .up);
    try s.settle();
    try testing.expectEqual(0, s.prefs.page);
    try testing.expect(s.shows("general"));
}

test "#698: the search finds a row on another page, listed with its page; Enter opens that page and focuses the row" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.frame();
    s.typeText("large");
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.list, "Results") != null);
    try testing.expect(s.node(.list_item, "Appearance \u{203a} Large text") != null);
    t_ui.key(&s.t.ui, .enter);
    try s.settle();
    try testing.expectEqual(1, s.prefs.page);
    try testing.expect(s.shows("appearance"));
    try testing.expectEqual(s.node(.@"switch", "Large text").?.id, s.focused());
    // The search is cleared: the pages are back in the sidebar.
    try testing.expectEqual(0, s.prefs.query.items.len);
    try testing.expect(s.node(.list, "Pages") != null);
}

test "review of #710: a row on a sub-page opens it before the row is focused; the page builder can ask which row is sought" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.frame();
    s.typeText("keep logs");
    try s.frame();
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    try s.settle();
    try testing.expect(s.shows("advanced"));
    try testing.expectEqualStrings("Keep logs", s.sought orelse "");
    try testing.expectEqual(s.node(.@"switch", "Keep logs").?.id, s.focused());
}

test "review of #710: a search focuses the row's control, not a group of the same name" {
    var s: Scene = .{ .look = "Dark theme" };
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.frame();
    s.typeText("dark theme");
    try s.frame();
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    try s.settle();
    try testing.expectEqual(s.node(.@"switch", "Dark theme").?.id, s.focused());
}

test "review of #710: a stack as deep as it goes keeps its sub-pages through narrowing and widening again" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    var names: [navigation.max_depth][8]u8 = undefined;
    var pushed: usize = 0;
    while (true) : (pushed += 1) {
        const name = try std.fmt.bufPrint(&names[pushed], "sub{d}", .{pushed});
        s.prefs.push(&s.f, name, name) catch |err| {
            try testing.expectEqual(error.TooDeep, err);
            break;
        };
    }
    try testing.expectEqual(navigation.max_depth - 1, s.prefs.nav.len); // room kept for the pages list
    var top_buf: [navigation.max_name]u8 = undefined;
    const top_name = s.prefs.nav.entries[s.prefs.nav.len - 1].name();
    const top = top_buf[0..top_name.len];
    @memcpy(top, top_name); // the stack's own storage moves as it folds
    s.w = 420;
    try s.settle();
    s.w = 800;
    try s.settle();
    try testing.expectEqualStrings(top, s.prefs.nav.entries[s.prefs.nav.len - 1].name());
}

test "review of #710: Escape goes back from a sub-page wherever the focus is in the dialog, then clears the search from the results" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.frame();
    try s.clickOn(.button, "Advanced");
    try s.settle();
    try testing.expect(s.shows("advanced"));
    s.t.ui.input.focused = s.node(.search_input, "Search Preferences").?.id; // empty, in the sidebar
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    try s.settle();
    try testing.expect(s.open);
    try testing.expect(s.shows("general") and !s.shows("advanced"));
    // The search's results focused: Escape clears the search.
    s.t.ui.input.focused = s.node(.search_input, "Search Preferences").?.id;
    s.typeText("dark");
    try s.frame();
    try s.frame();
    s.t.ui.input.focused = s.node(.list, "Results").?.id;
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(s.open);
    try testing.expectEqual(0, s.prefs.query.items.len);
}

test "#698: a search finding nothing says so in a status" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.frame();
    s.typeText("zzzq");
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.status, "No Results Found") != null);
}

test "#698: Escape goes back from a sub-page, then clears the search, then closes the dialog, the focus back where it was" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    // The focus on the button outside first: it comes back there.
    s.open = false;
    try s.frame();
    s.t.ui.input.focused = s.outside;
    s.open = true;
    try s.frame();
    try s.frame();
    try s.clickOn(.button, "Advanced");
    try s.settle();
    try testing.expect(s.shows("advanced"));
    t_ui.key(&s.t.ui, .escape); // back, the focus in the page
    try s.settle();
    try testing.expect(s.shows("general") and !s.shows("advanced"));
    try testing.expect(s.open);
    // Into the search, typed, Escape clears it.
    s.t.ui.input.focused = s.node(.search_input, "Search Preferences").?.id;
    s.typeText("dark");
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expectEqual(0, s.prefs.query.items.len);
    try testing.expect(s.open);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(!s.open);
    try s.frame();
    try testing.expectEqual(s.outside, s.focused());
}

test "#698: narrow, the sidebar and the page fold into one navigation: the pages first, a page pushed over them, back to the pages" {
    var s: Scene = .{ .w = 420 };
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.list, "Pages") != null);
    try testing.expect(!s.shows("general"));
    try s.clickOn(.list_item, "Appearance");
    try s.settle();
    try testing.expect(s.shows("appearance"));
    try testing.expect(s.node(.list, "Pages") == null);
    try testing.expect(s.node(.button, "Back") != null);
    try s.clickOn(.button, "Back");
    try s.settle();
    try testing.expect(s.node(.list, "Pages") != null);
    // Wide again: the page shown last is beside the pages.
    try s.clickOn(.list_item, "Appearance");
    try s.settle();
    s.w = 800;
    try s.settle();
    try testing.expect(s.shows("appearance"));
    try testing.expect(s.node(.list, "Pages") != null);
    try testing.expect(s.node(.list_item, "Appearance").?.state.selected);
}

test "#1038: the dialog passes the accessibility audit, on a page, with results and narrow, dark, light and high contrast" {
    inline for (.{ Theme.dark, Theme.light, Theme.dark.highContrast() }) |theme| {
        for ([_][2]f32{ .{ 0, 800 }, .{ 1, 800 }, .{ 0, 420 } }) |c| {
            const searching = c[0] == 1;
            var s: Scene = .{ .w = c[1], .h = 520 };
            try s.t.init();
            defer s.deinit();
            s.t.ui.reduced_motion = true;
            s.t.ui.theme = theme;
            try s.frame();
            if (searching) {
                s.typeText("dark");
                try s.frame();
            }
            s.rendering = true;
            try s.frame();
            const b = try s.t.render(&s.f);
            defer testing.allocator.free(b.pixels);
            var found = try audit.audit(testing.allocator, .fromFrame(&s.f, b));
            defer found.deinit();
            try found.expectAccessible(.{});
        }
    }
}

test "review of #1038: a child dialog opened with Preferences keeps the focus" {
    var s: Scene = .{ .child = true };
    try s.t.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try s.frame();
    try s.frame();
    try testing.expectEqual(s.node(.button, "Inside").?.id, s.focused());
}

test "#698: goldens, wide and narrow, dark, light and high contrast" {
    inline for (.{ .{ "dark", Theme.dark }, .{ "light", Theme.light }, .{ "high_contrast", Theme.dark.highContrast() } }) |v| {
        inline for (.{ .{ "", 800 }, .{ "_narrow", 420 } }) |size| {
            var s: Scene = .{ .w = size[1], .h = 520 };
            try s.t.init();
            defer s.deinit();
            s.t.ui.reduced_motion = true;
            s.t.ui.theme = v[1];
            try s.frame();
            s.rendering = true;
            try s.frame();
            const b = try s.t.render(&s.f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, "preferences_dialog" ++ size[0] ++ "_" ++ v[0]);
        }
    }
}
