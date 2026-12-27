//! A drop zone (#1039): the dashed box upload and import screens show,
//! taking files dropped on it from a file manager (`text/uri-list`,
//! `Frame.dropTarget`) or chosen through its Browse… button (the
//! desktop's file dialog, `Frame.chooseFile`), so it works without a
//! mouse. A drag it takes, over it, turns its edge and icon solid in the
//! accent.
//! What it takes is file dialog filters (`file_chooser.Filter`): a
//! dropped file's name is matched against their globs.
//!
//!     const got = try zui.widgets.dropZone(f, @src(), rect, .{ .hint = "PNG or JPEG", .accept = &filters });
//!     for (got.paths) |p| try app.add(p);
//!
//! ponytail: no builder node (a builder message carries no paths) and
//! no in-app payload kinds; both when an app asks.
//!
//! Drag and drop: https://specifications.freedesktop.org/xdnd-spec/
//! (X11), `wl_data_device` (Wayland); URI lists: RFC 2483 §5.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const DrawList = @import("../render/DrawList.zig");
const path = @import("../render/path.zig");
const drag = @import("../core/drag.zig");
const file_chooser = @import("../platform/portal/file_chooser.zig");
const icons = @import("../icons/icons.zig");
const lucide = @import("../icons/lucide.zig");
const measure = @import("../text/measure.zig");
const button = @import("button.zig");
const common = @import("common.zig");
const icon_mod = @import("icon.zig");
const label = @import("label.zig");

const Rect = DrawList.Rect;

/// How a drop zone looks and what it takes.
pub const Options = struct {
    /// Tells apart drop zones built by the same call (in a loop).
    key: u64 = 0,
    /// Its line, and its name for screen readers.
    title: []const u8 = "Drop files here",
    /// Under it, muted: what it takes ("PNG or JPEG, up to 5 files").
    hint: []const u8 = "",
    /// The Browse button's text; empty for none (drops alone).
    browse_label: []const u8 = "Browse…",
    /// The file dialog's title.
    dialog_title: []const u8 = "Choose Files",
    icon: icons.Icon = lucide.upload,
    /// What it takes: the dialog's filters, and a dropped file's name
    /// matched against their globs (ASCII case aside). Empty, or none
    /// with globs (MIME types alone can't be told from a name): any file.
    accept: []const file_chooser.Filter = &.{},
    /// At most this many files a drop or choice; 0 for any.
    max_files: usize = 0,
    /// Muted, taking no drops; its Browse button disabled.
    disabled: bool = false,
};

/// What came this frame.
pub const Result = struct {
    /// Files dropped or chosen this frame, absolute local paths (in the
    /// frame's arena), in the order given.
    paths: []const []const u8 = &.{},
    /// Files left out this frame: not taken (`accept`), past
    /// `max_files`, or not local.
    refused: usize = 0,
    /// A drag it takes is over it.
    over: bool = false,
    /// Its file dialog is open.
    browsing: bool = false,
};

/// Kept across frames.
const State = struct {
    /// The open file dialog's id.
    dialog: ?u32 = null,
    /// What the last drop or choice did, read out (a `status` node) and
    /// shown in the hint's place until a drag comes over it again.
    said: [96]u8 = undefined,
    said_len: u8 = 0,
};

const uri_kinds = [_][]const u8{drag.Drags.uri_kind};

/// The drop zone over `rect`. Its Browse button is its one Tab stop;
/// the zone itself is a `group` named by the title and described by
/// the hint. `NoPortal` from the file dialog is said in the hint's
/// place, never an error.
pub fn dropZone(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, opts: Options) (error{OutOfMemory} || @import("../core/store.zig").Store.Error)!Result {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    var res: Result = .{};
    var got: std.ArrayList([]const u8) = .empty;

    // A choice the dialog answered.
    // A choice the dialog answered: taken unless the zone is now
    // disabled; a failure said, a cancel not.
    if (st.dialog) |dlg| for (f.chosen) |c| if (c.id == dlg) {
        st.dialog = null;
        if (opts.disabled) break;
        switch (c.result) {
            .chosen => {
                const start = got.items.len;
                const refused = res.refused;
                for (c.paths) |p| try take(f, &got, start, &res, p, opts);
                try say(st, got.items.len - start, res.refused - refused);
            },
            .failed => try sayText(st, "The file dialog failed."),
            .cancelled => {},
        }
    };
    // A drop.
    if (!opts.disabled) if (f.dropTarget(rect, &uri_kinds)) |d| {
        res.over = !d.dropped;
        if (d.dropped) {
            const start = got.items.len;
            const refused = res.refused;
            var it = drag.uris(d.payload.data);
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            while (it.next(&buf) catch null) |u| {
                if (u.path) |p| try take(f, &got, start, &res, p, opts) else res.refused += 1;
            }
            try say(st, got.items.len - start, res.refused - refused);
        } else st.said_len = 0;
    };
    res.paths = got.items;
    try face(f, id, st, rect, opts, try common.transition(f, .of(id, @src(), 0), res.over));
    res.browsing = st.dialog != null;
    return res;
}

/// The zone drawn and described, `over` (0 to 1) how far its look is
/// toward a drag over it; its Browse button built.
fn face(f: *Ui.Frame, id: Id, st: *State, rect: Rect, opts: Options, over: f32) error{OutOfMemory}!void {
    const s = f.scale;
    const c = f.theme.colors;
    const radius = f.theme.radii.lg * s;
    // The box: a solid accent edge (and icon) while a drag it takes is
    // over it, else a dashed edge. No fill: its muted hint must still
    // read at 4.5:1 on the surface.
    const w = @max(1, @round(s));
    const edge: Rect = .{ .x = rect.x + w / 2, .y = rect.y + w / 2, .w = rect.w - w, .h = rect.h - w };
    const seg_buf = try f.arena.create([18]path.Segment);
    const segs = path.roundedRect(seg_buf, edge, .all(radius));
    const edge_color = if (opts.disabled) c.border.fade(0.5) else if (over > 0.5) c.accent else c.border;
    const dashes = try f.arena.dupe(f32, &.{ 6 * s, 4 * s });
    if (segs.len > 0) try f.draw(.{ .path = .{ .segments = segs, .paint = .{ .solid = edge_color }, .stroke = .{ .width = w, .dashes = if (over > 0.5) &.{} else dashes } } });

    const said = st.said[0..st.said_len];
    try f.beginNode(.{ .id = id, .role = .group, .label = opts.title, .bounds = rect, .disabled = opts.disabled });
    f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = try f.arena.dupe(u8, opts.hint);
    defer f.endNode();

    // Icon, title, hint (or what last happened), Browse: a column in
    // the middle, the icon left out first when short of room.
    const line = f.theme.text_sizes.body * s * 1.4;
    const small = f.theme.text_sizes.caption * s * 1.4;
    const big = @round(32 * s);
    const gap = @round(f.theme.spacing.sm * s);
    const bh = common.controlHeight(f);
    const shown_hint = if (said.len > 0) said else opts.hint;
    const has_hint = shown_hint.len > 0;
    const has_browse = opts.browse_label.len > 0;
    var h = line + (if (has_hint) gap + small else 0) + (if (has_browse) 2 * gap + bh else 0);
    const with_icon = h + big + gap <= rect.h;
    if (with_icon) h += big + gap;
    var y = @round(rect.y + @max(0, (rect.h - h) / 2));
    const fg = if (opts.disabled) c.text_muted else c.text;
    if (with_icon) {
        try icon_mod.icon(f, .{ .x = @round(rect.x + (rect.w - big) / 2), .y = y, .w = big, .h = big }, opts.icon, .{ .color = if (over > 0.5) c.accent else c.text_muted });
        y += big + gap;
    }
    try label.draw(f, .{ .x = rect.x, .y = y, .w = rect.w, .h = line }, opts.title, .{ .@"align" = .center, .weight = .semibold, .color = fg });
    y += line;
    if (has_hint) {
        y += gap;
        try label.draw(f, .{ .x = rect.x, .y = y, .w = rect.w, .h = small }, shown_hint, .{ .@"align" = .center, .role = .caption });
        y += small;
    }
    // What a drop or choice did, read as it changes.
    if (said.len > 0) try f.describe(.{ .role = .status, .label = try f.arena.dupe(u8, said), .bounds = .{ .x = rect.x, .y = y - small, .w = rect.w, .h = small } });
    if (has_browse) {
        y += 2 * gap;
        const tw = if (f.faces.len > 0) measure.width(f.faces, opts.browse_label, f.theme.text_sizes.body * s) else 0;
        const bw = @min(rect.w, @ceil(tw + 2 * f.theme.spacing.lg * s));
        const b: Rect = .{ .x = @round(rect.x + (rect.w - bw) / 2), .y = y, .w = bw, .h = bh };
        if (try button.button(f, @src(), b, opts.browse_label, .{ .key = @backingInt(id), .disabled = opts.disabled or st.dialog != null })) {
            const multiple = opts.max_files != 1;
            if (f.chooseFile(.open, .{ .title = opts.dialog_title, .multiple = multiple, .filters = opts.accept })) |dlg| {
                st.dialog = dlg;
            } else |e| try sayText(st, switch (e) {
                error.NoPortal => "No file dialog here: drop the files instead.",
                else => "The file dialog didn't open.",
            });
        }
    }
}

/// `p` into `got` when the zone takes it and this drop or choice (its
/// paths from `start`) has room, else counted refused.
fn take(f: *Ui.Frame, got: *std.ArrayList([]const u8), start: usize, res: *Result, p: []const u8, opts: Options) error{OutOfMemory}!void {
    if (!accepts(opts.accept, std.fs.path.basename(p)) or (opts.max_files > 0 and got.items.len - start >= opts.max_files)) {
        res.refused += 1;
        return;
    }
    try got.append(f.arena, try f.arena.dupe(u8, p));
}

/// Whether a file named `name` is one `filters` take (see `Options.accept`).
pub fn accepts(filters: []const file_chooser.Filter, name: []const u8) bool {
    var any_glob = false;
    for (filters) |flt| for (flt.globs) |g| {
        any_glob = true;
        if (globMatch(g, name)) return true;
    };
    return !any_glob;
}

/// A glob of `*` (any run) and `?` (any one byte) against `name`, ASCII
/// case aside (the file dialog's own matching of `*.png`). Linear with
/// one backtrack point, as `*` needs no more.
fn globMatch(glob: []const u8, name: []const u8) bool {
    var g: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var from: usize = 0;
    while (n < name.len) {
        if (g < glob.len and glob[g] != '*' and (glob[g] == '?' or std.ascii.toLower(glob[g]) == std.ascii.toLower(name[n]))) {
            g += 1;
            n += 1;
        } else if (g < glob.len and glob[g] == '*') {
            star = g;
            from = n;
            g += 1;
        } else if (star) |at| {
            g = at + 1;
            from += 1;
            n = from;
        } else return false;
    }
    while (g < glob.len and glob[g] == '*') g += 1;
    return g == glob.len;
}

fn say(st: *State, added: usize, refused: usize) error{OutOfMemory}!void {
    var buf: [96]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (added > 0) w.print("{d} {s} added", .{ added, if (added == 1) "file" else "files" }) catch {};
    if (refused > 0) w.print("{s}{d} {s} not added", .{ if (added > 0) ", " else "", refused, if (refused == 1) "file" else "files" }) catch {};
    if (added == 0 and refused == 0) w.print("Nothing to add", .{}) catch {};
    try sayText(st, w.buffered());
}

fn sayText(st: *State, text: []const u8) error{OutOfMemory}!void {
    const n = @min(text.len, st.said.len);
    @memcpy(st.said[0..n], text[0..n]);
    st.said_len = @intCast(n);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Theme = @import("../core/theme.zig").Theme;

const zone_src = struct {
    fn at() std.builtin.SourceLocation {
        return @src();
    }
}.at();
const zone: Rect = .{ .x = 20, .y = 20, .w = 360, .h = 200 };
const images = [_]file_chooser.Filter{.{ .name = "Images", .globs = &.{ "*.png", "*.jpg" } }};

fn nodeOf(f: *const Ui.Frame, role: @import("../core/semantics.zig").Role) ?@import("../core/semantics.zig").Node {
    for (f.semantics.nodes.items) |n| if (n.role == role) return n;
    return null;
}

test "#1039: globs match names as the file dialog does, ASCII case aside; no globs take anything" {
    try testing.expect(accepts(&images, "a.PNG"));
    try testing.expect(accepts(&images, "photo.jpg"));
    try testing.expect(!accepts(&images, "notes.txt"));
    try testing.expect(!accepts(&images, "png"));
    try testing.expect(accepts(&.{}, "anything"));
    try testing.expect(accepts(&.{.{ .name = "PDF", .mimes = &.{"application/pdf"} }}, "x.bin"));
    try testing.expect(globMatch("a*b*c", "aXXbYYc"));
    try testing.expect(!globMatch("a*b*c", "aXXbYY"));
    try testing.expect(globMatch("?.txt", "a.txt"));
    try testing.expect(globMatch("*", ""));
    // A name starting with a star still matches `*.png`.
    try testing.expect(globMatch("*.png", "*photo.png"));
    try testing.expect(globMatch("*.png", "photo.png"));
}

test "#1039: a group named by its title and described by its hint, Browse its one Tab stop; disabled, Browse is too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]bool{ false, true }) |off| {
        var f = try t.frame(400, 240, 1);
        _ = try dropZone(&f, zone_src, zone, .{ .hint = "PNG or JPEG", .disabled = off });
        try f.end();
        const g = nodeOf(&f, .group).?;
        try testing.expectEqualStrings("Drop files here", g.label);
        try testing.expectEqualStrings("PNG or JPEG", g.description);
        try testing.expectEqual(off, g.state.disabled);
        const b = nodeOf(&f, .button).?;
        try testing.expectEqualStrings("Browse…", b.label);
        try testing.expectEqual(off, b.state.disabled);
        try testing.expect(b.parent != null and f.semantics.nodes.items[b.parent.?].role == .group);
    }
}

test "#1039: files the dialog chose come back, those it doesn't take or past the limit refused, said in a status" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 240, 1);
    (try f.state(State, f.id(zone_src, 0))).dialog = 7;
    f.chosen = &.{
        .{ .id = 3, .result = .chosen, .paths = &.{"/elsewhere/x.png"} },
        .{ .id = 7, .result = .chosen, .paths = &.{ "/home/u/a.png", "/home/u/notes.txt", "/home/u/b.JPG", "/home/u/c.png" } },
    };
    const got = try dropZone(&f, zone_src, zone, .{ .accept = &images, .max_files = 2 });
    try testing.expectEqual(2, got.paths.len);
    try testing.expectEqualStrings("/home/u/a.png", got.paths[0]);
    try testing.expectEqualStrings("/home/u/b.JPG", got.paths[1]);
    try testing.expectEqual(2, got.refused);
    try testing.expect(!got.browsing);
    try f.end();
    try testing.expectEqualStrings("2 files added, 2 files not added", nodeOf(&f, .status).?.label);
    // Cancelled: nothing, nothing said anew.
    f = try t.frame(400, 240, 1);
    (try f.state(State, f.id(zone_src, 0))).dialog = 8;
    f.chosen = &.{.{ .id = 8, .result = .cancelled }};
    const none = try dropZone(&f, zone_src, zone, .{ .accept = &images });
    try testing.expectEqual(0, none.paths.len);
    try f.end();
}

test "#1039 review: a dialog answering once the zone is disabled takes nothing; a failed dialog says so" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 240, 1);
    (try f.state(State, f.id(zone_src, 0))).dialog = 7;
    f.chosen = &.{.{ .id = 7, .result = .chosen, .paths = &.{"/home/u/a.png"} }};
    const off = try dropZone(&f, zone_src, zone, .{ .accept = &images, .disabled = true });
    try testing.expectEqual(0, off.paths.len);
    try testing.expect(!off.browsing);
    try f.end();
    f = try t.frame(400, 240, 1);
    (try f.state(State, f.id(zone_src, 0))).dialog = 9;
    f.chosen = &.{.{ .id = 9, .result = .failed }};
    _ = try dropZone(&f, zone_src, zone, .{ .accept = &images });
    try f.end();
    try testing.expectEqualStrings("The file dialog failed.", nodeOf(&f, .status).?.label);
}

test "#1039 review: the limit counts each drop or choice on its own" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var got: std.ArrayList([]const u8) = .empty;
    var res: Result = .{};
    var f = try t.frame(400, 240, 1);
    for ([_][]const u8{ "/a.png", "/b.png" }) |p| try take(&f, &got, 0, &res, p, .{ .max_files = 2 });
    // A second event in the same frame: its own two.
    const start = got.items.len;
    try take(&f, &got, start, &res, "/c.png", .{ .max_files = 2 });
    try testing.expectEqual(3, got.items.len);
    try testing.expectEqual(0, res.refused);
    try f.end();
}

test "#1039: Browse with no file dialog says so instead of failing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 240, 1);
    _ = try dropZone(&f, zone_src, zone, .{});
    try f.end();
    const b = nodeOf(&f, .button).?.bounds;
    t_ui.click(&t.ui, b.x + b.w / 2, b.y + b.h / 2);
    f = try t.frame(400, 240, 1);
    const got = try dropZone(&f, zone_src, zone, .{});
    try testing.expect(!got.browsing);
    try f.end();
    f = try t.frame(400, 240, 1);
    _ = try dropZone(&f, zone_src, zone, .{});
    try f.end();
    try testing.expect(std.mem.startsWith(u8, nodeOf(&f, .status).?.label, "No file dialog here"));
}

test "#1039: files dropped from a file manager come back; a link to no local file refused; disabled takes nothing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 240, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        paths: [4][64]u8 = undefined,
        lens: [4]usize = @splat(0),
        n: usize = 0,
        refused: usize = 0,
        over: bool = false,
        disabled: bool = false,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            const got = try dropZone(f, zone_src, zone, .{ .accept = &images, .disabled = app.disabled });
            if (got.over) app.over = true;
            app.refused += got.refused;
            for (got.paths) |p| {
                @memcpy(app.paths[app.n][0..p.len], p);
                app.lens[app.n] = p.len;
                app.n += 1;
            }
        }
    };
    var app: App = .{};
    w.inject(.{ .drag_enter = .{ .x = 100, .y = 100, .uris = true } });
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.over);
    try testing.expectEqualStrings("text/uri-list", w.acceptedDrag().?);
    try w.dropFrom("file:///home/u/a%20b.png\r\nhttps://example.org/x.png\r\nfile:///home/u/z.txt\r\n", 100, 100);
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqual(1, app.n);
    try testing.expectEqualStrings("/home/u/a b.png", app.paths[0][0..app.lens[0]]);
    try testing.expectEqual(2, app.refused);
    // Disabled: the drag isn't taken.
    app = .{ .disabled = true };
    w.inject(.{ .drag_enter = .{ .x = 100, .y = 100, .uris = true } });
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(!app.over);
    try testing.expect(w.acceptedDrag() == null);
}

test "#1039: out of memory leaks nothing" {
    const Run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var f = try ui.begin(400, 240, 1);
            (try f.state(State, f.id(zone_src, 0))).dialog = 7;
            f.chosen = &.{.{ .id = 7, .result = .chosen, .paths = &.{ "/a.png", "/b.png" } }};
            _ = try dropZone(&f, zone_src, zone, .{ .hint = "PNG", .accept = &images });
            try f.end();
        }
    };
    try testing.checkAllAllocationFailures(t_ui.no_growth, Run.run, .{});
}

test "#1039: goldens idle and with a drag over it, dark, light and high contrast; audited" {
    const golden = @import("../render/golden.zig");
    inline for (.{ .{ "dark", Theme.dark }, .{ "light", Theme.light }, .{ "high_contrast", Theme.dark.highContrast() } }) |v| {
        inline for (.{ .{ "", false }, .{ "_over", true } }) |st| {
            var t: t_ui.TestUi = undefined;
            try t.init();
            defer t.deinit();
            t.ui.theme = v[1];
            t.ui.reduced_motion = true;
            var f = try t.frame(400, 240, 1);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 240 }, .color = f.theme.colors.background } });
            const id = f.id(zone_src, 0);
            try face(&f, id, try f.state(State, id), zone, .{ .hint = "PNG or JPEG, up to 5 files", .accept = &images, .max_files = 5 }, if (st[1]) 1 else 0);
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, "drop_zone" ++ st[0] ++ "_" ++ v[0]);
            var found = try @import("../core/audit.zig").audit(testing.allocator, .fromFrame(&f, b));
            defer found.deinit();
            try found.expectAccessible(.{});
        }
    }
}
