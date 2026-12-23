//! A screen file shown live (#725): `Live(App)` reads a `zui.builder`
//! screen file from a path, shows it, and reads it again when it changes
//! on disk (its size and modification time looked at every
//! `recheck_ms`, as `zui.Assets` looks at its files). Widget state stays
//! with each node's path, so a field keeps its text and the focus where
//! the nodes around it didn't move. A file that doesn't load (a
//! designer's half-done save, a text editor's) leaves the last good
//! screen drawn and says why in an error bar over it: the
//! `path:line:column: error: ...` of `Problem` when ZON couldn't read it.
//!
//!     var live: zui.builder.Live(App) = try .init(gpa, "ui/main.zon");
//!     defer live.deinit();
//!     // each frame:
//!     try live.show(f, &app, App.slots);
//!
//! Spec: https://ziglang.org/documentation/master/#Zig-Object-Notation
// ponytail: the file is looked at every `recheck_ms` while shown (a frame
// asked for each look); inotify through `Sources` would wake only on a
// change.

const std = @import("std");
const builder = @import("builder.zig");
const file = @import("screen.zig");
const Frame = @import("../core/Ui.zig").Frame;
const info_bar = @import("../widgets/info_bar.zig");
const Assets = @import("../core/Assets.zig");
const log = std.log.scoped(.core);

/// A screen file for `App`, read again when it changes.
pub fn Live(comptime App: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        /// The file, copied.
        path: [:0]u8,
        /// How often the file is looked at, in ms of the frame clock.
        recheck_ms: u32 = 500,
        /// The last screen that loaded; null until one has.
        loaded: ?file.Loaded(App) = null,
        /// Why the file last read didn't load (its first error, and how
        /// many more), kept while the bar slides out; null before any.
        problem: ?[]u8 = null,
        /// Whether the error bar shows: true while the file doesn't load,
        /// until its close button hides it until the next problem.
        revealed: bool = false,
        /// The bar shows a failure still going on (not one fixed since):
        /// the same again leaves a Close in place.
        failing: bool = false,
        /// The last look couldn't read the file.
        unreadable: bool = false,
        /// Times the file was read (a change seen, or the first look).
        reads: u32 = 0,
        stamp: ?Stamp = null,
        checked_ms: ?i64 = null,
        /// The screen replaced last: kept until the next is, as the
        /// frame that showed it (and its tree, which screen readers
        /// read) may still borrow its text.
        old: ?file.Loaded(App) = null,
        /// A failure seen once after a good screen: an editor's save
        /// caught halfway, perhaps; shown only if the next look agrees.
        doubt: bool = false,

        /// How soon a failure is looked at again, in ms.
        const doubt_ms = 50;

        pub fn init(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!Self {
            return .{ .gpa = gpa, .path = try gpa.dupeSentinel(u8, path, 0) };
        }

        pub fn deinit(l: *Self) void {
            if (l.loaded) |*x| x.deinit();
            if (l.old) |*x| x.deinit();
            if (l.problem) |p| l.gpa.free(p);
            l.gpa.free(l.path);
            l.* = undefined;
        }

        /// Looks at the file when `recheck_ms` passed since the last look
        /// (`now_ms` on the frame clock); changed, reads and loads it.
        // ponytail: the look, the read and the parse are on the frame's
        // thread (a screen file is small and local); on `Frame.io` as
        // `Assets` does if a slow disk shows. Size and mtime only: a
        // copy keeping its mtime (`cp -p`) isn't seen.
        pub fn check(l: *Self, now_ms: i64) error{OutOfMemory}!void {
            if (l.checked_ms) |t| if (now_ms - t < l.wait() and now_ms >= t) return;
            l.checked_ms = now_ms;
            // Out of memory: looked at again next frame.
            errdefer l.checked_ms = null;
            const st = Assets.fileStamp(fileIo(), l.path);
            if (l.reads > 0 and !l.doubt and std.meta.eql(st, l.stamp)) return;
            const bytes = try Assets.readWhole(l.gpa, fileIo(), l.path, file.max_bytes + 1);
            defer if (bytes) |b| l.gpa.free(b);
            if (bytes) |b| {
                var problem: file.Problem = .{};
                defer problem.deinit();
                if (file.load(App, l.gpa, b, &problem)) |loaded| {
                    if (l.old) |*x| x.deinit();
                    l.old = l.loaded;
                    l.loaded = loaded;
                    l.doubt = false;
                    // The bar slides out, its words kept till it's gone.
                    l.revealed = false;
                    l.failing = false;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ParseZon => try l.failed("{f}", .{problem.fmt(l.path)}),
                    else => try l.failed("{s}: {s}", .{ l.path, reasonOf(err) }),
                }
            } else {
                // Still unreadable, its bar shown: a Close keeps it closed.
                // One in doubt is confirmed whatever the last error was.
                if (l.doubt or !(l.failing and l.unreadable)) try l.failed("{s}: can't be read", .{l.path});
                l.unreadable = true;
                // Read again next look: it may be readable then without
                // its size or mtime changing (permissions, out of fds).
                l.stamp = null;
                l.reads += 1;
                return;
            }
            l.stamp = st;
            l.unreadable = false;
            l.reads += 1;
        }

        /// How long until the next look.
        fn wait(l: *const Self) u32 {
            return if (l.doubt) @min(doubt_ms, l.recheck_ms) else l.recheck_ms;
        }

        /// A failure read: shown at once with no screen yet, else once a
        /// second look agrees.
        fn failed(l: *Self, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
            if (l.loaded != null and !l.doubt) {
                l.doubt = true;
                return;
            }
            try l.fail(fmt, args);
            l.doubt = false;
        }

        /// Shows why in the bar: the first line, and how many more.
        fn fail(l: *Self, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
            const text = try std.fmt.allocPrint(l.gpa, fmt, args);
            defer l.gpa.free(text);
            const body = std.mem.trimEnd(u8, text, "\n");
            const first = std.mem.sliceTo(body, '\n');
            // ZON's errors may have notes on lines of their own.
            const more = std.mem.count(u8, body[first.len..], ": error: ");
            const shown = if (more == 0) try l.gpa.dupe(u8, first) else try std.fmt.allocPrint(l.gpa, "{s} (and {d} more)", .{ first, more });
            if (more > 0) log.info("{s}", .{body});
            if (l.problem) |p| l.gpa.free(p);
            l.problem = shown;
            l.failing = true;
            l.revealed = true;
        }

        /// Shows the screen (`builder.show`) for `app` in the frame's
        /// client area, the file looked at again first when it's time,
        /// and an error bar across the top while it doesn't load or draw.
        // ponytail: the bar is built after the screen (`renderWith` paints
        // the whole window first), so its Close is the last Tab stop.
        pub fn show(l: *Self, f: *Frame, app: anytype, slots: anytype) !void {
            try l.check(f.time_ms);
            const since = if (l.checked_ms) |t| f.time_ms -| t else 0;
            f.redrawIn(@intCast(@max(0, @as(i64, l.wait()) - @max(0, since))));
            const client = f.client;
            const here = @src();
            const s = f.scale;
            const gap = @round(f.theme.spacing.md * s);
            // At most half the window, its Close inside.
            const bar: info_bar.Options = .{ .severity = .@"error", .max_height = client.h / 2 };
            var h: f32 = 0;
            const message = l.problem orelse "";
            if (l.problem != null) {
                const c = try info_bar.content(f, here, message, l.revealed, bar);
                h = c.height(c.ctx, client.w - 2 * gap);
            }
            // Its margins grow with it, so the screen follows smoothly.
            const g = gap * @min(1, h / @max(1, gap));
            const top = if (h > 0) h + 2 * g else 0;
            // The screen below the bar.
            f.client = .{ .x = client.x, .y = client.y + top, .w = client.w, .h = client.h - top };
            defer f.client = client;
            var origin: builder.Origin = .screen;
            if (l.loaded) |x| file.showFrom(f, app, x.screen, slots, &origin) catch |err| {
                if (err == error.OutOfMemory or origin == .update) return err;
                // Loaded but not drawable: the last good one back.
                try l.fail("{s}: {s}", .{ l.path, @errorName(err) });
                // Its bar wasn't measured above: drawn next frame, at once.
                f.redrawIn(0);
                // (`builder.render` finds these before building any widget.)
                const bad = l.loaded;
                l.loaded = l.old;
                l.old = bad;
                if (l.loaded) |good| try file.show(f, app, good.screen, slots);
            } else try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });
            f.client = client;
            // Read again: a screen that didn't draw replaced the text.
            if (l.problem) |now| _ = try info_bar.infoBar(f, here, .{ .x = client.x + g, .y = client.y + g, .w = client.w - 2 * g, .h = h }, now, &l.revealed, bar);
        }
    };
}

const Stamp = Assets.Stamp;

/// Why a file didn't load, in words.
fn reasonOf(err: file.LoadError) []const u8 {
    return switch (err) {
        error.TooLarge => "too large",
        error.TooDeep => "nested too deep",
        error.TooManyNodes => "too many nodes",
        error.Malformed => "not a screen file (something ZON doesn't have)",
        error.ParseZon, error.OutOfMemory => @errorName(err),
    };
}

/// What file calls block on off Linux.
fn fileIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const testing = std.testing;
const t_ui = @import("../widgets/test_ui.zig");

const Note = struct {
    gpa: std.mem.Allocator = testing.allocator,
    name: std.ArrayList(u8) = .empty,
    agree: bool = false,
    tab: usize = 0,

    fn deinit(n: *Note) void {
        n.name.deinit(n.gpa);
    }
};

const one =
    \\.{ .column = .{ .children = .{
    \\    .{ .text_field = .{ .label = "Name", .bind = .name } },
    \\    .{ .label = .{ .text = "First" } },
    \\} } }
;
const two =
    \\.{ .column = .{ .children = .{
    \\    .{ .text_field = .{ .label = "Name", .bind = .name } },
    \\    .{ .label = .{ .text = "Second" } },
    \\    .{ .checkbox = .{ .text = "Agree", .bind = .agree } },
    \\} } }
;
const broken =
    \\.{ .column = .{ .children = .{
    \\    .{ .text_field = .{ .label = "Name", .bind = .nmae } },
    \\} } }
;

const Scratch = struct {
    tmp: testing.TmpDir,
    buf: [256]u8 = undefined,

    fn init() Scratch {
        return .{ .tmp = testing.tmpDir(.{}) };
    }

    fn path(s: *Scratch, name: []const u8) []const u8 {
        return std.fmt.bufPrint(&s.buf, ".zig-cache/tmp/{s}/{s}", .{ s.tmp.sub_path, name }) catch unreachable;
    }

    fn write(s: *Scratch, name: []const u8, data: []const u8) !void {
        try s.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }
};

/// A frame at `ms` showing `live`, the tree's labels joined by `|`.
const Run = struct {
    t: t_ui.TestUi = undefined,
    app: Note = .{},
    f: Frame = undefined,

    fn frame(r: *Run, live: *Live(Note), ms: i64) !void {
        r.t.ui.reduced_motion = true; // the bar at once
        r.f = try r.t.frame(400, 300, 1);
        r.f.time_ms = ms;
        try live.show(&r.f, &r.app, .{});
    }

    fn has(r: *Run, label: []const u8) bool {
        for (r.f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, label)) return true;
        return false;
    }

    fn alert(r: *Run) ?[]const u8 {
        for (r.f.semantics.nodes.items) |n| if (n.role == .alert) return n.label;
        return null;
    }
};

test "#725: a screen file is shown, read again once it changes, state kept by path; unchanged it isn't read again" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    live.recheck_ms = 100;
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    defer r.app.deinit();
    try r.frame(&live, 0);
    try testing.expect(r.has("First"));
    try testing.expect(r.f.redraw_in.? <= 100); // keeps looking
    try r.f.end();
    // Focus the field and type.
    t_ui.key(&r.t.ui, .tab);
    try r.frame(&live, 10);
    try r.f.end();
    t_ui.typeText(&r.t.ui, "ada");
    try r.frame(&live, 20);
    try r.f.end();
    try testing.expectEqualStrings("ada", r.app.name.items);
    try testing.expectEqual(1, live.reads);
    try r.frame(&live, 200); // looked at, unchanged
    try r.f.end();
    try testing.expectEqual(1, live.reads);

    try sc.write("main.zon", two);
    try r.frame(&live, 250); // not yet looked at
    try testing.expect(r.has("First"));
    try r.f.end();
    try r.frame(&live, 400);
    try testing.expect(r.has("Second") and r.has("Agree") and !r.has("First"));
    try r.f.end();
    try testing.expectEqual(2, live.reads);
    // The field kept its focus: typing goes on.
    t_ui.typeText(&r.t.ui, "!");
    try r.frame(&live, 410);
    try r.f.end();
    try testing.expectEqualStrings("ada!", r.app.name.items);
}

test "#725: a file that doesn't load keeps the last good screen and shows why; fixed, the bar goes" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    live.recheck_ms = 100;
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    defer r.app.deinit();
    try r.frame(&live, 0);
    try r.f.end();
    try sc.write("main.zon", broken);
    try r.frame(&live, 200);
    try r.f.end();
    try r.frame(&live, 300); // confirmed by a second look
    try testing.expect(r.has("First")); // the last good one
    const why = r.alert() orelse return error.TestExpectedAlert;
    try testing.expect(std.mem.indexOf(u8, why, "main.zon:2:") != null);
    try testing.expect(std.mem.indexOf(u8, why, "nmae") != null);
    // The screen is laid out below the bar.
    var bar_bottom: f32 = 0;
    var field_top: f32 = 0;
    for (r.f.semantics.nodes.items) |n| {
        if (n.role == .alert) bar_bottom = n.bounds.y + n.bounds.h;
        if (std.mem.eql(u8, n.label, "Name") and n.role == .text_input) field_top = n.bounds.y;
    }
    try testing.expect(field_top >= bar_bottom);
    try r.f.end();
    // Half-done ZON (cut short) too.
    try sc.write("main.zon", one[0 .. one.len / 2]);
    try r.frame(&live, 400);
    try r.f.end();
    try r.frame(&live, 500);
    try testing.expect(r.has("First") and r.alert() != null);
    try r.f.end();
    try sc.write("main.zon", two);
    try r.frame(&live, 700);
    try testing.expect(r.has("Second") and r.alert() == null);
    try r.f.end();
}

test "#725: a file missing at first shows why and nothing else; once it's there it's shown" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    live.recheck_ms = 100;
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    defer r.app.deinit();
    try r.frame(&live, 0);
    const why = r.alert() orelse return error.TestExpectedAlert;
    try testing.expect(std.mem.indexOf(u8, why, "main.zon") != null);
    try r.f.end();
    try sc.write("main.zon", one);
    try r.frame(&live, 200);
    try testing.expect(r.has("First") and r.alert() == null);
    try r.f.end();
}

test "#725: out of memory while reading or loading leaks nothing" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    const S = struct {
        fn run(gpa: std.mem.Allocator, path: []const u8) !void {
            var live: Live(Note) = try .init(gpa, path);
            defer live.deinit();
            try live.check(0);
            try testing.expect(live.loaded != null or live.problem != null);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.run, .{sc.path("main.zon")});
}

test "#725 review: a file that loads but doesn't draw (tabs without their pages) keeps the last good screen and says why" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    live.recheck_ms = 100;
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    defer r.app.deinit();
    try r.frame(&live, 0);
    try r.f.end();
    try sc.write("main.zon",
        \\.{ .tabs = .{ .labels = .{ "A", "B" }, .bind = .tab, .children = .{ .{ .label = .{ .text = "Only" } } } } }
    );
    for ([_]i64{ 200, 260, 400 }) |ms| {
        try r.frame(&live, ms);
        try r.f.end();
    }
    try r.frame(&live, 410);
    try testing.expect(r.has("First"));
    const why = r.alert() orelse return error.TestExpectedAlert;
    try testing.expect(std.mem.indexOf(u8, why, "TabsWithoutPages") != null);
    try r.f.end();
}

test "#725 review: many errors show the first and how many more; a failure is shown only once a second look confirms it" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    live.recheck_ms = 100;
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    defer r.app.deinit();
    try r.frame(&live, 0);
    try r.f.end();
    try sc.write("main.zon",
        \\.{ .column = .{ .gap = 08, .padding = 09, .children = 0x } }
    );
    try r.frame(&live, 200); // a save caught halfway, perhaps: not yet
    try testing.expect(r.alert() == null and r.has("First"));
    try testing.expect(r.f.redraw_in.? <= 50); // looked at again soon
    try r.f.end();
    try r.frame(&live, 250);
    const why = r.alert() orelse return error.TestExpectedAlert;
    try testing.expect(std.mem.indexOf(u8, why, "\n") == null);
    try testing.expect(std.mem.endsWith(u8, why, "(and 2 more)"));
    try r.f.end();
}

test "#725 review: closed, the bar stays hidden until the next problem; with motion the screen follows the bar as it slides" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    live.recheck_ms = 100;
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    defer r.app.deinit();
    try r.frame(&live, 0);
    try r.f.end();
    try sc.write("main.zon", broken);
    for ([_]i64{ 100, 150 }) |ms| {
        try r.frame(&live, ms);
        try r.f.end();
    }
    try r.frame(&live, 160);
    try testing.expect(r.alert() != null);
    try r.f.end();
    live.revealed = false; // as its Close button does
    try r.frame(&live, 170);
    try testing.expect(r.alert() == null);
    try r.f.end();
    try sc.write("main.zon", broken ++ " ");
    for ([_]i64{ 300, 350 }) |ms| {
        try r.frame(&live, ms);
        try r.f.end();
    }
    try r.frame(&live, 360);
    try testing.expect(r.alert() != null); // the next problem shows it
    var close: ?@import("../render/DrawList.zig").Rect = null;
    for (r.f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Close")) {
        close = n.bounds;
    };
    try r.f.end();
    // Its Close, with motion on: the screen follows the bar out.
    const c = close orelse return error.TestExpectedClose;
    t_ui.click(&r.t.ui, c.x + c.w / 2, c.y + c.h / 2);
    var ms: i64 = 370;
    while (ms < 750) : (ms += 30) {
        r.t.ui.reduced_motion = false;
        r.f = try r.t.frame(400, 300, 1);
        r.f.time_ms = ms;
        try live.show(&r.f, &r.app, .{});
        var bar: ?f32 = null;
        var field: ?f32 = null;
        for (r.f.semantics.nodes.items) |n| {
            if (n.role == .alert) bar = n.bounds.y + n.bounds.h;
            if (n.role == .text_input) field = n.bounds.y;
        }
        if (bar) |b| try testing.expect(field.? >= b and field.? <= b + 8 + 0.5);
        try r.f.end();
    }
    try testing.expect(!live.revealed);
    // Fixed with motion on: the bar slides out, nothing under it but the screen.
    try sc.write("main.zon", one);
    var t: i64 = 500;
    while (t < 900) : (t += 40) {
        r.t.ui.reduced_motion = false;
        r.f = try r.t.frame(400, 300, 1);
        r.f.time_ms = t;
        try live.show(&r.f, &r.app, .{});
        var bar: ?f32 = null;
        var field: ?f32 = null;
        for (r.f.semantics.nodes.items) |n| {
            if (n.role == .alert) bar = n.bounds.y + n.bounds.h;
            if (n.role == .text_input) field = n.bounds.y;
        }
        // Below the bar by its margin (8 px), never further.
        if (bar) |b| try testing.expect(field.? >= b and field.? <= b + 8 + 0.5);
        try r.f.end();
    }
}

test "#725 security review: a second failure that loads but doesn't draw shows its text (the first's freed), and one inside an open panel leaves the frame whole" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    live.recheck_ms = 100;
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    defer r.app.deinit();
    try r.frame(&live, 0);
    try r.f.end();
    // A first failure, shown.
    try sc.write("main.zon", broken);
    for ([_]i64{ 100, 150 }) |ms| {
        try r.frame(&live, ms);
        try r.f.end();
    }
    // Then one that loads, but a checkbox in a panel has nothing bound.
    try sc.write("main.zon",
        \\.{ .panel = .{ .title = "P", .children = .{ .{ .checkbox = .{ .text = "Unbound" } } } } }
    );
    // Read at once (a failure shown already): it draws as the swap's frame.
    try r.frame(&live, 300);
    const why = r.alert() orelse return error.TestExpectedAlert;
    try testing.expect(std.mem.indexOf(u8, why, "UnboundCheck") != null);
    try testing.expect(r.has("First"));
    try r.f.end();
}

test "#920 review: a file that couldn't be read is read again once it can, though its size and mtime didn't change" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    const path = sc.path("main.zon");
    var zpath: [256]u8 = @splat(0);
    @memcpy(zpath[0..path.len], path);
    const z: [*:0]const u8 = @ptrCast(&zpath);
    _ = std.os.linux.chmod(z, 0);
    var live: Live(Note) = try .init(testing.allocator, path);
    defer live.deinit();
    live.recheck_ms = 100;
    try live.check(0);
    if (live.loaded != null) return error.SkipZigTest; // root reads it anyway
    _ = std.os.linux.chmod(z, 0o644);
    try live.check(100);
    try testing.expect(live.loaded != null);
}

test "#920 review: out of memory while a failure is confirmed: the next look still confirms and shows it" {
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var sc: Scratch = .init();
        defer sc.tmp.cleanup();
        try sc.write("main.zon", one);
        var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
        defer live.deinit();
        live.recheck_ms = 100;
        try live.check(0);
        try sc.write("main.zon", broken);
        try live.check(100); // doubted
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        live.gpa = failing.allocator();
        const oom = if (live.check(150)) |_| false else |_| true;
        live.gpa = testing.allocator;
        if (!oom) {
            try testing.expect(live.problem != null);
            break;
        }
        try live.check(150);
        try testing.expect(live.problem != null);
    }
}

test "#920 review: with an update of anyerror, a screen's error still puts the last good one back; update's own goes to the app" {
    const Loud = struct {
        gpa: std.mem.Allocator = testing.allocator,
        tab: usize = 0,
        flag: bool = false,
        pub const Msg = enum { go };
        pub fn update(_: *@This(), m: Msg) anyerror!void {
            if (m == .go) return error.AppSaid;
        }
    };
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon",
        \\.{ .column = .{ .children = .{ .{ .button = .{ .text = "Go", .on_click = .go } } } } }
    );
    var live: Live(Loud) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    live.recheck_ms = 100;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: Loud = .{};
    var f = try t.frame(400, 300, 1);
    f.time_ms = 0;
    try live.show(&f, &app, .{});
    var go: ?@import("../render/DrawList.zig").Rect = null;
    for (f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Go")) {
        go = n.bounds;
    };
    try f.end();
    try sc.write("main.zon",
        \\.{ .tabs = .{ .labels = .{ "A", "B" }, .bind = .tab, .children = .{ .{ .label = .{ .text = "Only" } } } } }
    );
    for ([_]i64{ 100, 150 }) |ms| {
        f = try t.frame(400, 300, 1);
        f.time_ms = ms;
        try live.show(&f, &app, .{}); // not TabsWithoutPages: rolled back
        for (f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Go")) {
            go = n.bounds;
        };
        try f.end();
    }
    try testing.expect(live.problem != null);
    // The good screen's button: update's error is the app's.
    const g = go orelse return error.TestExpectedButton;
    t_ui.click(&t.ui, g.x + g.w / 2, g.y + g.h / 2);
    f = try t.frame(400, 300, 1);
    f.time_ms = 160;
    try testing.expectError(error.AppSaid, live.show(&f, &app, .{}));
}

test "#920 review: an error too long for half the window is cut to it, its Close inside" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    var live: Live(Note) = try .init(testing.allocator, sc.path("main.zon"));
    defer live.deinit();
    var r: Run = .{};
    try r.t.init();
    defer r.t.deinit();
    defer r.app.deinit();
    try r.frame(&live, 0);
    try r.f.end();
    var long: [1440]u8 = undefined;
    for (0..120) |i| @memcpy(long[i * 12 ..][0..12], "a long word ");
    try live.fail("{s}", .{&long});
    r.t.ui.reduced_motion = true;
    r.f = try r.t.frame(400, 160, 1);
    r.f.time_ms = 10;
    try live.show(&r.f, &r.app, .{});
    var close = false;
    for (r.f.semantics.nodes.items) |n| {
        if (n.role == .alert) try testing.expect(n.bounds.y + n.bounds.h <= 80 + 8 + 0.5);
        if (n.role == .button and std.mem.eql(u8, n.label, "Close")) {
            close = true;
            try testing.expect(n.bounds.y + n.bounds.h <= 80 + 8 + 0.5);
        }
    }
    try testing.expect(close);
    try r.f.end();
}

test "#920 review: a Close stays while the file is still unreadable, looked at again" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    const path = sc.path("main.zon");
    var zpath: [256]u8 = @splat(0);
    @memcpy(zpath[0..path.len], path);
    const z: [*:0]const u8 = @ptrCast(&zpath);
    var live: Live(Note) = try .init(testing.allocator, path);
    defer live.deinit();
    _ = std.os.linux.chmod(z, 0);
    defer _ = std.os.linux.chmod(z, 0o644);
    try live.check(0);
    if (!live.revealed) return error.SkipZigTest; // root reads it anyway
    live.revealed = false; // closed
    try live.check(1000);
    try testing.expectEqual(2, live.reads); // read again...
    try testing.expect(!live.revealed); // ...its bar left closed
}

test "#920 review: after a closed error, a file turned unreadable is still confirmed and shown" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("main.zon", one);
    const path = sc.path("main.zon");
    var zpath: [256]u8 = @splat(0);
    @memcpy(zpath[0..path.len], path);
    const z: [*:0]const u8 = @ptrCast(&zpath);
    var live: Live(Note) = try .init(testing.allocator, path);
    defer live.deinit();
    try live.check(0);
    try sc.write("main.zon", ".{ .column = 0x }");
    try live.check(1000);
    try live.check(2000);
    try testing.expect(live.revealed); // the parse error, confirmed
    live.revealed = false; // closed
    try sc.write("main.zon", one ++ "\n\n");
    _ = std.os.linux.chmod(z, 0);
    defer _ = std.os.linux.chmod(z, 0o644);
    try live.check(3000);
    if (!live.unreadable) return error.SkipZigTest; // root reads it anyway
    try live.check(4000);
    try testing.expect(live.revealed and !live.doubt);
    try testing.expect(std.mem.endsWith(u8, live.problem.?, "can't be read"));
}
