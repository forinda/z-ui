//! `zui.Task(T)` (#1022): an app's own work off the frame thread (a
//! startup splash scanning fonts, reading recent files, opening a
//! project), its progress and result heard in later frames.
//!
//! `start` runs a function on `run`'s `Io` (`Frame.io`), in a group of
//! the task's own; the function reports `Progress.report(fraction,
//! text)` and checks `Progress.cancelled`. What the frame reads (`get`)
//! is a `zui.State`: the windows that read it are built again as it
//! moves, no others. Its result (`take`) or error is heard once it ends.
//! Outside `run` (no `Io`) the function runs at `start`, on the frame's
//! thread, as zui's other jobs do. The waker counts it (`Waker.begin`,
//! `done`), so a headless window's turn waits for it.

const std = @import("std");
const Io = std.Io;
const Ui = @import("Ui.zig");
const State = @import("state.zig").State;
const Waker = @import("wake.zig");

/// What a task's function reports through (any thread).
pub const Progress = struct {
    ctx: *anyopaque,
    report_fn: *const fn (*anyopaque, ?f32, []const u8) void,
    stop: *const std.atomic.Value(bool),

    /// How far it is (0 to 1, null not known) and a line saying what it
    /// does (cut at `max_text` bytes on a character).
    pub fn report(p: *const Progress, fraction: ?f32, text: []const u8) void {
        p.report_fn(p.ctx, fraction, text);
    }

    /// Whether the app cancelled it: the function returns soon after.
    pub fn cancelled(p: *const Progress) bool {
        return p.stop.load(.acquire);
    }
};

/// The longest progress line kept, bytes.
pub const max_text = 160;

/// Where a task is.
pub const Status = enum { idle, running, done, failed, cancelled };

/// What a frame reads of a task: plain data.
pub const Snapshot = struct {
    status: Status = .idle,
    /// 0 to 1; null when the function hasn't said (an indeterminate bar).
    fraction: ?f32 = null,
    text_buf: [max_text]u8 = undefined,
    text_len: u8 = 0,
    /// The function's error, once `failed`.
    err: ?anyerror = null,

    /// The last progress line.
    pub fn text(s: *const Snapshot) []const u8 {
        return s.text_buf[0..s.text_len];
    }
};

/// A task whose function returns a `T`.
pub fn Task(comptime T: type) type {
    return struct {
        const Self = @This();

        state: State(Snapshot),
        /// Its result, set before `done` is (`take` moves it out).
        result: ?T = null,
        stop: std.atomic.Value(bool) = .init(false),
        group: Io.Group = .init,
        io: ?Io = null,
        waker: ?*Waker = null,

        /// A task of `ui` (its windows built again as it moves); keep it
        /// where it stays, as a `State`.
        pub fn init(ui: ?*Ui) Self {
            return .{ .state = .init(ui, .{}) };
        }

        /// Cancels it and waits for its function to return; a result
        /// it left is freed (`T.deinit`, when `T` has one).
        pub fn deinit(t: *Self) void {
            t.stop.store(true, .release);
            if (t.io) |io| t.group.await(io) catch {};
            t.drop();
            t.state.deinit();
        }

        /// Starts `run(ctx, &progress)` (`ctx` copied): on `f.io` when
        /// the frame has one, else here and now. One at a time:
        /// `error.Busy` while it runs.
        pub fn start(t: *Self, f: *Ui.Frame, ctx: anytype, comptime run: fn (@TypeOf(ctx), *const Progress) anyerror!T) error{ Busy, OutOfMemory }!void {
            // ponytail: one run at a time; a queue of runs when an app needs it.
            if (t.state.peek().status == .running) return error.Busy;
            // The last run's function has returned: its group is done.
            if (t.io) |io| t.group.await(io) catch {};
            t.drop();
            t.stop.store(false, .release);
            t.state.set(.{ .status = .running });
            const C = @TypeOf(ctx);
            const job = struct {
                fn go(task: *Self, c: C) void {
                    const p: Progress = .{ .ctx = task, .report_fn = report, .stop = &task.stop };
                    const out = run(c, &p);
                    task.finish(out);
                    if (task.waker) |w| w.done(true);
                }
            };
            t.io = f.io;
            t.waker = f.waker;
            const io = f.io orelse return job.go(t, ctx);
            if (t.waker) |w| w.begin();
            t.group.concurrent(io, job.go, .{ t, ctx }) catch {
                if (t.waker) |w| w.done(false);
                t.state.set(.{ .status = .failed, .err = error.OutOfMemory });
                return error.OutOfMemory;
            };
        }

        fn report(p: *anyopaque, fraction: ?f32, text: []const u8) void {
            const t: *Self = @ptrCast(@alignCast(p));
            const Line = struct { fraction: ?f32, text: []const u8 };
            t.state.update(Line{ .fraction = fraction, .text = text }, struct {
                fn set(l: Line, s: *Snapshot) void {
                    s.fraction = if (l.fraction) |x| (if (std.math.isNan(x)) null else std.math.clamp(x, 0, 1)) else null;
                    var n = @min(l.text.len, max_text);
                    // Cut on a character: not inside a UTF-8 sequence.
                    while (n > 0 and n < l.text.len and l.text[n] & 0xc0 == 0x80) n -= 1;
                    @memcpy(s.text_buf[0..n], l.text[0..n]);
                    s.text_len = @intCast(n);
                }
            }.set);
        }

        /// Its function returned `out`: the result kept, then the status
        /// set (a reader seeing `done` sees the result).
        fn finish(t: *Self, out: anyerror!T) void {
            const End = struct { status: Status, err: ?anyerror };
            var end: End = .{ .status = .done, .err = null };
            if (out) |r| {
                t.result = r;
                if (t.stop.load(.acquire)) {
                    t.drop();
                    end.status = .cancelled;
                }
            } else |e| end = if (t.stop.load(.acquire)) .{ .status = .cancelled, .err = null } else .{ .status = .failed, .err = e };
            t.state.update(end, struct {
                fn set(e: End, s: *Snapshot) void {
                    s.status = e.status;
                    s.err = e.err;
                }
            }.set);
        }

        /// What `f` reads of it: its window is built again as it moves.
        pub fn get(t: *Self, f: *Ui.Frame) Snapshot {
            return t.state.get(f);
        }

        /// Its result once `done`, moved out (null before, or taken).
        /// Loop thread.
        pub fn take(t: *Self) ?T {
            if (t.state.peek().status != .done) return null;
            const r = t.result;
            t.result = null;
            return r;
        }

        /// Asks its function to stop; it ends `cancelled` when it
        /// returns (a result it made anyway is freed).
        pub fn cancel(t: *Self) void {
            t.stop.store(true, .release);
        }

        fn drop(t: *Self) void {
            if (t.result) |*r| if (comptime std.meta.hasMethod(T, "deinit")) r.deinit();
            t.result = null;
        }
    };
}

const testing = std.testing;
const t_ui = @import("../widgets/test_ui.zig");

const Count = struct {
    to: u32,
    fail: bool = false,

    fn run(c: Count, p: *const Progress) anyerror!u32 {
        var i: u32 = 0;
        while (i < c.to) : (i += 1) {
            if (p.cancelled()) return error.Canceled;
            p.report(@as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(c.to)), "Counting");
        }
        if (c.fail) return error.OutOfMemory;
        return i;
    }
};

test "#1022: outside run a task runs at start: its last progress, its result taken once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var task: Task(u32) = .init(&t.ui);
    defer task.deinit();
    var f = try t.frame(100, 100, 1);
    try testing.expectEqual(.idle, task.get(&f).status);
    try task.start(&f, Count{ .to = 4 }, Count.run);
    const s = task.get(&f);
    try testing.expectEqual(.done, s.status);
    try testing.expectEqual(@as(?f32, 1), s.fraction);
    try testing.expectEqualStrings("Counting", s.text());
    try testing.expectEqual(@as(?u32, 4), task.take());
    try testing.expectEqual(@as(?u32, null), task.take());
    try f.end();
}

test "#1022: a task's error is heard; a long line cut on a character" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var task: Task(u32) = .init(&t.ui);
    defer task.deinit();
    var f = try t.frame(100, 100, 1);
    try task.start(&f, Count{ .to = 1, .fail = true }, Count.run);
    const s = task.get(&f);
    try testing.expectEqual(.failed, s.status);
    try testing.expectEqual(@as(?anyerror, error.OutOfMemory), s.err);
    try testing.expectEqual(@as(?u32, null), task.take());
    const Long = struct {
        fn run(_: void, p: *const Progress) anyerror!u32 {
            var buf: [200]u8 = undefined; // é a hundred times
            for (0..100) |i| @memcpy(buf[2 * i ..][0..2], "é");
            p.report(null, &buf);
            return 0;
        }
    };
    try task.start(&f, {}, Long.run);
    const l = task.get(&f);
    try testing.expectEqual(@as(?f32, null), l.fraction);
    try testing.expectEqual(@as(usize, 160), l.text().len);
    try testing.expect(std.unicode.utf8ValidateSlice(l.text()));
    try f.end();
}

const Splash = struct {
    ui: *Ui,
    task: *Task(u32),
    gate: *std.atomic.Value(bool),
    seen: std.ArrayList(Status) = .empty,
    fractions: usize = 0,
    started: bool = false,
    cancel_at_start: bool = false,

    fn run(gate: *std.atomic.Value(bool), p: *const Progress) anyerror!u32 {
        p.report(0.5, "Halfway");
        // Held until the test lets it go (or it's cancelled).
        while (!gate.load(.acquire)) {
            if (p.cancelled()) return error.Canceled;
            std.Thread.yield() catch {};
        }
        return 7;
    }

    fn build(app: *Splash, f: *Ui.Frame) !void {
        if (!app.started) {
            app.started = true;
            try app.task.start(f, app.gate, run);
            if (app.cancel_at_start) app.task.cancel();
            // Let it go once started: the frames before saw it run.
            if (!app.cancel_at_start) app.gate.store(true, .release);
        }
        const s = app.task.get(f);
        try app.seen.append(testing.allocator, s.status);
        if (s.fraction != null) app.fractions += 1;
    }
};

test "#1022: in run a task works on run's Io; the window reading it is built again as it ends, the result taken" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var task: Task(u32) = .init(&ui);
    defer task.deinit();
    var gate: std.atomic.Value(bool) = .init(false);
    var app: Splash = .{ .ui = &ui, .task = &task, .gate = &gate };
    defer app.seen.deinit(testing.allocator);
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    try ui.run(testing.io, &win, &app, Splash.build);
    try testing.expect(app.seen.items.len >= 2);
    try testing.expectEqual(.done, app.seen.items[app.seen.items.len - 1]);
    try testing.expectEqual(@as(?u32, 7), task.take());
}

test "#1022: a task cancelled ends cancelled, its result dropped" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var task: Task(u32) = .init(&ui);
    defer task.deinit();
    var gate: std.atomic.Value(bool) = .init(false);
    var app: Splash = .{ .ui = &ui, .task = &task, .gate = &gate, .cancel_at_start = true };
    defer app.seen.deinit(testing.allocator);
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    try ui.run(testing.io, &win, &app, Splash.build);
    try testing.expectEqual(.cancelled, app.seen.items[app.seen.items.len - 1]);
    try testing.expectEqual(@as(?u32, null), task.take());
}

test "#1022: a second start while it runs is refused" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var task: Task(u32) = .init(&t.ui);
    defer task.deinit();
    var f = try t.frame(100, 100, 1);
    task.state.set(.{ .status = .running });
    try testing.expectError(error.Busy, task.start(&f, Count{ .to = 1 }, Count.run));
    try f.end();
}
