// SPDX-License-Identifier: MIT

//! A notes app split into components (#1133): a sidebar of folders, a
//! list of the folder's notes and a detail pane, each a struct with its
//! own state, messages and the events the app hears
//! (`zui.builder.Ui(App).component`). The app keeps only what they
//! share: which folder and which note are open. No prop drilling: the
//! list's selection is the list's, the detail's draft is the detail's.
//!
//! `zig build notes` runs it.

const std = @import("std");
const zui = @import("zui");
const zb = zui.builder;

pub const std_options: std.Options = .{ .log_level = .info };

pub const folders = [_][]const u8{ "Inbox", "Work", "Ideas" };
pub const notes = [_][]const []const u8{
    &.{ "Call the plumber", "Pay rent" },
    &.{ "Draft the roadmap", "Review the batch", "Ship v0.27" },
    &.{"A garden on the roof"},
};

/// The folders down the side; choosing one tells the app.
pub const Sidebar = struct {
    chosen: usize = 0,

    pub const name = "Folders";
    pub const Msg = enum { chose };
    pub const Event = union(enum) { opened: usize };

    /// The radio group wrote `chosen` itself (its binding).
    pub fn update(s: *Sidebar, msg: Msg) ?Event {
        return switch (msg) {
            .chose => .{ .opened = s.chosen },
        };
    }

    pub fn view(s: *const Sidebar, ui: *zb.Ui(Sidebar)) zb.Ui(Sidebar).Node {
        _ = s;
        return ui.column().set(.padding, .all(.md)).set(.gap, .sm).mount(.{
            ui.label("Folders").set(.role, .heading),
            ui.radioGroup(&folders, .chosen).on(.change, .chose),
        }).node();
    }
};

/// The open folder's notes; activating one tells the app which.
pub const List = struct {
    folder: usize = 0,
    selected: usize = 0,

    pub const name = "Notes";
    pub const Msg = union(enum) { open: usize };
    pub const Event = union(enum) { picked: usize };

    pub fn update(_: *List, msg: Msg) ?Event {
        return switch (msg) {
            .open => |i| .{ .picked = i },
        };
    }

    pub fn view(l: *const List, ui: *zb.Ui(List)) zb.Ui(List).Node {
        return ui.column().set(.padding, .all(.md)).set(.gap, .sm).mount(.{
            ui.label(folders[l.folder]).set(.role, .heading),
            ui.list(notes[l.folder].len, .selected, row).onIndex(.open),
        }).node();
    }

    fn row(l: *const List, ui: *zb.Ui(List), i: usize) zb.Ui(List).Node {
        return ui.label(notes[l.folder][i]).node();
    }
};

/// The open note and a draft reply of its own, never the app's.
pub const Detail = struct {
    gpa: std.mem.Allocator,
    title: []const u8 = "",
    draft: std.ArrayList(u8) = .empty,
    saved: u32 = 0,

    pub const name = "Note";
    pub const Msg = enum { save };
    pub const Event = void;

    pub fn update(d: *Detail, msg: Msg) ?Event {
        switch (msg) {
            .save => d.saved += 1,
        }
        return null;
    }

    pub fn view(d: *const Detail, ui: *zb.Ui(Detail)) zb.Ui(Detail).Node {
        return ui.column().set(.padding, .all(.md)).set(.gap, .md).mount(.{
            ui.label(if (d.title.len > 0) d.title else "No note open").set(.role, .heading),
            ui.textField("Notes", .draft),
            ui.button("Save").on(.click, .save),
        }).node();
    }

    pub fn deinit(d: *Detail, gpa: std.mem.Allocator) void {
        d.draft.deinit(gpa);
    }
};

pub const App = struct {
    sidebar: Sidebar = .{},
    list: List = .{},
    detail: Detail,

    pub const Msg = union(enum) { sidebar: Sidebar.Event, list: List.Event };

    pub fn init(gpa: std.mem.Allocator) App {
        return .{ .detail = .{ .gpa = gpa } };
    }

    pub fn deinit(app: *App) void {
        app.detail.deinit(app.detail.gpa);
    }

    /// What the app hears: a folder opened, a note picked.
    pub fn update(app: *App, msg: Msg) void {
        switch (msg) {
            .sidebar => |e| switch (e) {
                .opened => |i| {
                    app.list = .{ .folder = i };
                    app.detail.title = "";
                },
            },
            .list => |e| switch (e) {
                .picked => |i| app.detail.title = notes[app.list.folder][i],
            },
        }
    }

    fn screen(app: *const App, ui: *Ui) void {
        const a: *App = @constCast(app);
        _ = ui.root().mount(.{ui.row().set(.width, .grow).set(.height, .grow).mount(.{
            ui.component(&a.sidebar, .sidebar).set(.width, .fixed(180)),
            ui.component(&a.list, .list).set(.width, .fixed(240)),
            ui.component(&a.detail, .none),
        })});
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "notes";
        try zb.render(f, app, screen);
    }
};

const Ui = zb.Ui(App);

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "notes", null);
    defer window.close();
    var app: App = .init(gpa);
    defer app.deinit();
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

test "notes: choosing a folder and a note goes through the components to the app; the detail's draft stays its own" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .init(gpa);
    defer app.deinit();

    var w1: zui.headless.Window = try .open(gpa, 900, 400, 1);
    defer w1.close();
    try ui.run(testing.io, &w1, &app, App.build);
    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w1.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
    const work = try zui.testing.Finder.of(&ui).one(.{ .role = .radio, .label = "Work" });

    var w2: zui.headless.Window = try .open(gpa, 900, 400, 1);
    defer w2.close();
    zui.testing.click(&w2, work);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(1, app.list.folder);
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .heading, .label = "Work" });
}
