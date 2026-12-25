// SPDX-License-Identifier: MIT

//! A file read again as it changes (#725, #957): what `builder.Live`
//! (a screen file) and `zui.LiveStyles` (a styles file) share. `Watch`
//! looks at the file's size and modification time every `recheck_ms` of
//! the frame clock (as `zui.Assets` looks at its files), reads and
//! loads it when they changed, keeps the last good load (and the one
//! before, which the last frame may still borrow), and says why one
//! didn't load in an error bar: the `path:line:column: error: ...` of its
//! `Problem` when it has one, else the reason in words. A failure after
//! a good load is shown only once a look `doubt_ms` later agrees (an
//! editor's save caught halfway).
//!
//! What's watched is a `Spec`: its `Loaded` (with `deinit`), `max_bytes`,
//! `load(gpa, bytes, *Problem)`, `reason(err)` (an error in words), and
//! `show`, which the watch hands on as its own.
// ponytail: the file is looked at every `recheck_ms` while shown (a frame
// asked for each look); inotify through `Sources` would wake only on a
// change.

const std = @import("std");
const Frame = @import("../core/Ui.zig").Frame;
const Rect = @import("../render/DrawList.zig").Rect;
const info_bar = @import("../widgets/info_bar.zig");
const Assets = @import("../core/Assets.zig");
const Problem = @import("screen.zig").Problem;
const log = std.log.scoped(.core);

/// A file of what `Spec` loads, read again when it changes.
pub fn Watch(comptime Spec: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        /// The file, copied.
        path: [:0]u8,
        /// How often the file is looked at, in ms of the frame clock.
        recheck_ms: u32 = 500,
        /// The last load that worked; null until one has.
        loaded: ?Spec.Loaded = null,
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
        stamp: ?Assets.Stamp = null,
        checked_ms: ?i64 = null,
        /// The load replaced last: kept until the next is, as the frame
        /// that showed it (and its tree, which screen readers read) may
        /// still borrow its text.
        old: ?Spec.Loaded = null,
        /// A failure seen once after a good load: an editor's save caught
        /// halfway, perhaps; shown only if the next look agrees.
        doubt: bool = false,

        /// How soon a failure is looked at again, in ms.
        pub const doubt_ms = 50;

        /// What it shows: `Spec`'s.
        pub const show = Spec.show;

        /// Watches the file at `path` (copied); nothing is read until `check`.
        pub fn init(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!Self {
            return .{ .gpa = gpa, .path = try gpa.dupeSentinel(u8, path, 0) };
        }

        /// Frees what it read and the path: data borrowed from `current`
        /// is no longer valid.
        pub fn deinit(l: *Self) void {
            if (l.loaded) |*x| x.deinit();
            if (l.old) |*x| x.deinit();
            if (l.problem) |p| l.gpa.free(p);
            l.gpa.free(l.path);
            l.* = undefined;
        }

        /// The last load that worked; null until one has.
        pub fn current(l: *const Self) ?*const Spec.Loaded {
            return if (l.loaded) |*x| x else null;
        }

        /// Looks at the file when `recheck_ms` passed since the last look
        /// (`now_ms` on the frame clock); changed, reads and loads it.
        // ponytail: the look, the read and the parse are on the frame's
        // thread (a file of a screen or styles is small and local); on
        // `Frame.io` as `Assets` does if a slow disk shows. Size and mtime
        // only: a copy keeping its mtime (`cp -p`) isn't seen.
        pub fn check(l: *Self, now_ms: i64) error{OutOfMemory}!void {
            if (l.checked_ms) |t| if (now_ms - t < l.wait() and now_ms >= t) return;
            l.checked_ms = now_ms;
            // Out of memory: looked at again next frame.
            errdefer l.checked_ms = null;
            const st = Assets.fileStamp(fileIo(), l.path);
            if (l.reads > 0 and !l.doubt and std.meta.eql(st, l.stamp)) return;
            const bytes = try Assets.readWhole(l.gpa, fileIo(), l.path, Spec.max_bytes + 1);
            defer if (bytes) |b| l.gpa.free(b);
            if (bytes) |b| {
                var problem: Problem = .{};
                defer problem.deinit();
                if (Spec.load(l.gpa, b, &problem)) |loaded| {
                    if (l.old) |*x| x.deinit();
                    l.old = l.loaded;
                    l.loaded = loaded;
                    l.doubt = false;
                    // The bar slides out, its words kept till it's gone.
                    l.revealed = false;
                    l.failing = false;
                } else |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (problem.diag.errors.len > 0)
                        try l.failed("{f}", .{problem.fmt(l.path)})
                    else
                        try l.failed("{s}: {s}", .{ l.path, Spec.reason(err) });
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
        pub fn wait(l: *const Self) u32 {
            return if (l.doubt) @min(doubt_ms, l.recheck_ms) else l.recheck_ms;
        }

        /// A failure read: shown at once with nothing loaded yet, else
        /// once a second look agrees.
        fn failed(l: *Self, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
            if (l.loaded != null and !l.doubt) {
                l.doubt = true;
                return;
            }
            try l.fail(fmt, args);
            l.doubt = false;
        }

        /// Shows why in the bar: the first line, and how many more.
        pub fn fail(l: *Self, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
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

        /// Looks at the file when it's time (`check`), asks a frame for
        /// the next look, and measures the error bar for the top of the
        /// frame's client area: `Bar.below` is the room left under it.
        pub fn beginBar(l: *Self, f: *Frame) !Bar {
            try l.check(f.time_ms);
            const since = if (l.checked_ms) |t| f.time_ms -| t else 0;
            f.redrawIn(@intCast(@max(0, @as(i64, l.wait()) - @max(0, since))));
            const client = f.client;
            const gap = @round(f.theme.spacing.md * f.scale);
            var h: f32 = 0;
            if (l.problem) |message| {
                const c = try info_bar.content(f, barSrc(), message, l.revealed, barOptions(l, client));
                h = c.height(c.ctx, client.w - 2 * gap);
            }
            // Its margins grow with it, so what's below follows smoothly.
            const g = gap * @min(1, h / @max(1, gap));
            const top = if (h > 0) h + 2 * g else 0;
            return .{ .client = client, .h = h, .margin = g, .below = .{ .x = client.x, .y = client.y + top, .w = client.w, .h = client.h - top } };
        }

        /// Draws the error bar `beginBar` measured (while there's a
        /// problem to say), its Close setting `revealed` false.
        pub fn drawBar(l: *Self, f: *Frame, b: Bar) !void {
            // Read again: a load that didn't draw may have replaced the text.
            const now = l.problem orelse return;
            const c = b.client;
            const g = b.margin;
            _ = try info_bar.infoBar(f, barSrc(), .{ .x = c.x + g, .y = c.y + g, .w = c.w - 2 * g, .h = b.h }, now, &l.revealed, barOptions(l, c));
        }
    };
}

/// The error bar's place, as `beginBar` measured it.
pub const Bar = struct {
    /// The client area it was measured in.
    client: Rect,
    /// Its height shown, and its margin (growing with it).
    h: f32,
    margin: f32,
    /// The client area under it.
    below: Rect,
};

/// One source for the bar's content and the bar: its slide's progress.
fn barSrc() std.builtin.SourceLocation {
    return @src();
}

/// At most half the client area, its Close inside; keyed by the
/// watcher's path, so two watchers' bars are two.
fn barOptions(l: anytype, client: Rect) info_bar.Options {
    return .{ .severity = .@"error", .max_height = client.h / 2, .key = std.hash.Wyhash.hash(0, l.path) };
}

/// What file calls block on off Linux.
fn fileIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}
