// SPDX-License-Identifier: MIT

//! Reactive values (#834): `zui.State(T)` holds a value an app changes
//! from anywhere (a worker thread, a timer, an answer) and `zui.Derived(T)`
//! one computed from others. A frame that reads a `State` (`get`) records
//! it in its window's reads (`Reads`); `set` bumps the value's version and
//! the `Ui`'s epoch and nudges the frame loop (`Waker.nudge`), which then
//! builds again only the windows whose last frame read a value whose
//! version moved. A `Derived` keeps the versions it read and computes
//! again only when one of them moved; a frame reading it records those
//! inputs, so its window follows them too.
//!
//! The model is the one signals libraries share (Solid's signals and
//! memos, Preact's signals): versions, not callbacks; nothing runs on
//! `set` but a counter and a wake. After Preact's signals:
//! https://preactjs.com/guide/v10/signals/
// ponytail: `T` is copied under a spin lock (plain data, no allocation);
// a value with owned memory is the app's to keep alive. A `Derived`
// remembers at most `max_inputs` inputs (past them it computes on every
// read, logged once). A read of a value the last `Reads.recent` reads hold is
// recorded once, repeats farther back kept (a list of rows reading
// more than that many values each records them per row). No builder binding to a `State` yet. `expose` shows no text: a
// `State` holding a slice would hand the console a borrowed one.

const std = @import("std");
const Ui = @import("Ui.zig");

const log = std.log.scoped(.core);

/// A value's version: 1 at first, one more at each `set`. Read without
/// the value's lock (the loop looks at it from its own thread).
pub const Version = struct {
    n: std.atomic.Value(u64) = .init(1),
    /// The last sweep that found a window's last frame reading it
    /// (#835, `Ui.Poller.sweep`): what isn't marked, no window shows.
    /// Loop thread.
    mark: u32 = 0,
};

/// A version as a reader saw it: the reader is out of date once
/// `version.n` moved past `seen`.
pub const Seen = struct {
    version: *Version,
    seen: u64,

    fn stale(s: Seen) bool {
        return s.version.n.load(.acquire) != s.seen;
    }
};

/// What a window's last frame read (`Ui.reads`, one a window): the frame
/// loop builds the window again once one of them moved (`changed`).
/// Loop thread only.
pub const Reads = struct {
    /// How far back `record` looks for the same read.
    pub const recent = 8;

    gpa: std.mem.Allocator,
    list: std.ArrayList(Seen) = .empty,
    /// A read couldn't be recorded (out of memory): any value set builds
    /// the window again.
    lost: bool = false,

    /// Records a read; one of a value at a version among the last
    /// `recent` recorded isn't recorded again.
    pub fn record(r: *Reads, s: Seen) void {
        const items = r.list.items;
        for (items[items.len -| recent..]) |x| if (x.version == s.version and x.seen == s.seen) return;
        r.list.append(r.gpa, s) catch {
            r.lost = true;
        };
    }

    /// Forgets what the last frame read (a frame begins).
    pub fn clear(r: *Reads) void {
        r.list.clearRetainingCapacity();
        r.lost = false;
    }

    /// Whether a value read moved since, or a read was lost.
    pub fn changed(r: *const Reads) bool {
        if (r.lost) return true;
        for (r.list.items) |s| if (s.stale()) return true;
        return false;
    }

    /// Marks every value read with `m` (`Version.mark`, #835).
    pub fn mark(r: *Reads, m: u32) void {
        for (r.list.items) |s| s.version.mark = m;
    }

    /// Drops the reads of `v` (its value going away).
    pub fn forget(r: *Reads, v: *const Version) void {
        var kept: usize = 0;
        for (r.list.items) |s| if (s.version != v) {
            r.list.items[kept] = s;
            kept += 1;
        };
        r.list.shrinkRetainingCapacity(kept);
    }

    /// Frees the list; the reads are empty after.
    pub fn deinit(r: *Reads) void {
        r.list.deinit(r.gpa);
        r.* = .{ .gpa = r.gpa };
    }
};

/// The most inputs a `Derived` remembers.
pub const max_inputs = 16;

/// The values a `Derived`'s compute function read (`State.get`,
/// `Derived.get` with it as `by`).
pub const Deps = struct {
    seen: [max_inputs]Seen = undefined,
    len: u8 = 0,
    /// More than `max_inputs`: every read computes again.
    over: bool = false,

    fn record(d: *Deps, s: Seen) void {
        for (d.seen[0..d.len]) |x| if (x.version == s.version and x.seen == s.seen) return;
        if (d.len == max_inputs) {
            d.over = true;
            return;
        }
        d.seen[d.len] = s;
        d.len += 1;
    }

    fn stale(d: *const Deps) bool {
        if (d.over) return true;
        for (d.seen[0..d.len]) |s| if (s.stale()) return true;
        return false;
    }
};

/// Records a read in `by`: a frame's window (`Frame.reads`; a frame built
/// by hand records nothing) or a `Derived`'s inputs.
fn note(by: anytype, s: Seen) void {
    switch (@TypeOf(by)) {
        *Ui.Frame => if (by.reads) |r| r.record(s),
        *Deps => by.record(s),
        else => @compileError("read a State with a *Frame or a Derived's *Deps, not " ++ @typeName(@TypeOf(by))),
    }
}

/// Tells `by` it lost track of some reads (a `Derived` past `max_inputs`).
fn noteLost(by: anytype) void {
    switch (@TypeOf(by)) {
        *Ui.Frame => if (by.reads) |r| {
            r.lost = true;
        },
        *Deps => by.over = true,
        else => unreachable,
    }
}

/// A value an app sets from any thread, read in frames (`get`): only the
/// windows that read it are built again when it changes. Keep it at one
/// address while frames read it (a field of the app, not a copy), and
/// `deinit` it before it goes.
pub fn State(comptime T: type) type {
    return struct {
        const Self = @This();

        /// The `Ui` whose loop `set` wakes; null: nobody's (tests, values
        /// read only by `Derived`s or `peek`).
        ui: ?*Ui,
        value: T,
        version: Version = .{},
        lock: std.atomic.Value(bool) = .init(false),

        /// A value at version 1. `ui` is the `Ui` whose loop `set` wakes;
        /// null: none is woken nor told (`set` only bumps the version, which
        /// `Derived`s and `peek` see), and `deinit` drops no reads.
        pub fn init(ui: ?*Ui, value: T) Self {
            return .{ .ui = ui, .value = value };
        }

        /// Drops the windows' reads of it, and its name in the debug
        /// console's values if `expose` gave it one (loop thread).
        pub fn deinit(s: *Self) void {
            if (s.ui) |ui| {
                ui.forget(&s.version);
                ui.values.removeCtx(s);
            }
        }

        /// What the debug console sees it as (`expose`): a bool, an
        /// integer, a float, or an enum by its name.
        const Shown = switch (@typeInfo(T)) {
            .bool => bool,
            .int => i64,
            .float => f64,
            .@"enum" => []const u8,
            else => void,
        };

        /// Names it in the debug console's values (#839, `Ui.values`: the
        /// debug server's `values`, `get`, `set`, `zui get`/`set`): read
        /// as `peek`, set as `set`, so the windows that read it are built
        /// again. Bools, integers (within an i64; a set outside `T`'s
        /// range refused), floats and enums (by name) only. Nothing with
        /// no `Ui`. `deinit` takes the name back.
        pub fn expose(s: *Self, name: []const u8) @import("../debug/Values.zig").AddError!void {
            if (Shown == void) @compileError("State(" ++ @typeName(T) ++ ").expose: bools, integers, floats and enums only");
            const ui = s.ui orelse return;
            try ui.values.add(name, s, shownOf, setShown);
        }

        fn shownOf(s: *Self) Shown {
            const v = s.peek();
            return switch (@typeInfo(T)) {
                .bool, .float => v,
                .int => std.math.cast(i64, v) orelse if (v < 0) std.math.minInt(i64) else std.math.maxInt(i64),
                .@"enum" => @tagName(v),
                else => unreachable,
            };
        }

        fn setShown(s: *Self, x: Shown) error{InvalidValue}!void {
            s.set(switch (@typeInfo(T)) {
                .bool => x,
                .float => @floatCast(x),
                .int => std.math.cast(T, x) orelse return error.InvalidValue,
                .@"enum" => std.meta.stringToEnum(T, x) orelse return error.InvalidValue,
                else => unreachable,
            });
        }

        /// The value, read by `by`: a frame (its window is built again
        /// when the value changes) or a `Derived`'s `*Deps`.
        pub fn get(s: *Self, by: anytype) T {
            s.acquire();
            const v = s.value;
            const n = s.version.n.load(.monotonic);
            s.release();
            note(by, .{ .version = &s.version, .seen = n });
            return v;
        }

        /// The value, read by nobody: any thread.
        pub fn peek(s: *Self) T {
            s.acquire();
            defer s.release();
            return s.value;
        }

        /// Sets the value: any thread, nothing allocated. The windows
        /// that read it are built again.
        pub fn set(s: *Self, v: T) void {
            s.acquire();
            s.value = v;
            s.bump();
            s.release();
            s.wakeLoop();
        }

        /// Changes the value in place under its lock (`f(ctx, &value)`):
        /// a read and write no other `set` comes between. Keep `f` short.
        pub fn update(s: *Self, ctx: anytype, comptime f: fn (@TypeOf(ctx), *T) void) void {
            s.acquire();
            f(ctx, &s.value);
            s.bump();
            s.release();
            s.wakeLoop();
        }

        /// Under the lock: a new version.
        fn bump(s: *Self) void {
            _ = s.version.n.fetchAdd(1, .release);
        }

        /// After the lock: the loop looks at its windows' reads.
        fn wakeLoop(s: *Self) void {
            const ui = s.ui orelse return;
            _ = ui.state_epoch.fetchAdd(1, .release);
            ui.waker.nudge();
        }

        fn acquire(s: *Self) void {
            // A yield now and then, as `log.Ring`'s: a holder preempted
            // on a busy core gets to run.
            var spins: u32 = 0;
            while (s.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                spins += 1;
                if (spins % 128 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            }
        }

        fn release(s: *Self) void {
            s.lock.store(false, .release);
        }
    };
}

/// A value computed from `State`s and other `Derived`s, computed again
/// only when one it read changed. Loop thread only (read in frames).
/// The values it reads must outlive it.
pub fn Derived(comptime T: type) type {
    return struct {
        const Self = @This();

        value: ?T = null,
        deps: Deps = .{},
        warned: bool = false,

        /// The value for `by` (a frame, or an outer `Derived`'s `*Deps`):
        /// `compute(ctx, deps)` again when nothing was computed yet or a
        /// value it read changed, reading its inputs with `deps`. What it
        /// read is recorded in `by` too.
        pub fn get(d: *Self, by: anytype, ctx: anytype, comptime compute: fn (@TypeOf(ctx), *Deps) T) T {
            if (d.value == null or d.deps.stale()) {
                var deps: Deps = .{};
                d.value = compute(ctx, &deps);
                d.deps = deps;
                if (deps.over and !d.warned) {
                    d.warned = true;
                    log.warn("a Derived read more than {d} values: it computes on every read", .{max_inputs});
                }
            }
            for (d.deps.seen[0..d.deps.len]) |s| note(by, s);
            if (d.deps.over) noteLost(by);
            return d.value.?;
        }
    };
}

const testing = std.testing;
const Headless = @import("../platform/headless/Window.zig");

test "#834: a State set from another thread moves its version; peek sees the value" {
    var s: State(u32) = .init(null, 1);
    defer s.deinit();
    const Set = struct {
        fn run(st: *State(u32)) void {
            st.set(7);
        }
    };
    const t = try std.Thread.spawn(.{}, Set.run, .{&s});
    t.join();
    try testing.expectEqual(7, s.peek());
    try testing.expectEqual(2, s.version.n.load(.acquire));
    s.update({}, struct {
        fn add(_: void, v: *u32) void {
            v.* += 1;
        }
    }.add);
    try testing.expectEqual(8, s.peek());
    try testing.expectEqual(3, s.version.n.load(.acquire));
}

test "#834: a State read in a frame built by hand records nothing" {
    var s: State(u32) = .init(null, 4);
    defer s.deinit();
    var f: Ui.Frame = .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1 };
    try testing.expectEqual(4, s.get(&f));
}

/// Test-only: counts each window's frames, all and since `s` was set;
/// `reader` reads `s`. The set (once, from another thread or the
/// frame's, twice with `twice`) comes in the second frame built, the
/// second window's first, after that frame read.
const Readers = struct {
    s: *State(u32),
    reader: ?Ui.WindowId = .main,
    frames: [2]u32 = .{ 0, 0 },
    after: [2]u32 = .{ 0, 0 },
    seen: u32 = 0,
    /// What to set, and how.
    set_to: ?u32 = null,
    from_thread: bool = true,
    twice: bool = false,
    done: bool = false,

    fn build(app: *Readers, f: *Ui.Frame) !void {
        const i: usize = @intCast(@backingInt(f.window_id));
        // The last frame, as the headless clock runs out, closing: not
        // counted.
        for (f.events) |e| if (e == .close) return;
        app.frames[i] += 1;
        if (app.done) app.after[i] += 1;
        if (f.window_id == app.reader) app.seen = app.s.get(f);
        if (app.done or app.frames[0] + app.frames[1] != 2) return;
        const v = app.set_to orelse return;
        app.done = true;
        const times: u32 = if (app.twice) 2 else 1;
        for (0..times) |k| {
            const x = v + @as(u32, @intCast(k));
            if (app.from_thread) try setFrom(app.s, x) else app.s.set(x);
        }
    }

    /// Runs the app on two headless windows until nothing is due.
    fn runOn(app: *Readers, ui: *Ui) !void {
        var w: Headless = try .open(testing.allocator, 8, 4, 1);
        defer w.close();
        _ = try ui.openWindow(.{ .width = 4, .height = 4 });
        w.advance(200);
        try ui.run(testing.io, &w, app, Readers.build);
    }
};

const second: Ui.WindowId = @fromBackingInt(1);

fn setFrom(s: *State(u32), v: u32) !void {
    const Set = struct {
        fn run(st: *State(u32), x: u32) void {
            st.set(x);
        }
    };
    const t = try std.Thread.spawn(.{}, Set.run, .{ s, v });
    t.join();
}

test "#834: a State set from another thread builds again only the window that read it, once" {
    for ([_]Ui.WindowId{ .main, second }) |reader| for ([_]bool{ false, true }) |twice| {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var s: State(u32) = .init(&ui, 1);
        defer s.deinit();
        var app: Readers = .{ .s = &s, .reader = reader, .set_to = 5, .twice = twice };
        try app.runOn(&ui);
        try testing.expectEqual([2]u32{ 1, 1 }, [2]u32{ app.frames[0] - app.after[0], app.frames[1] - app.after[1] });
        const i: usize = @intCast(@backingInt(reader));
        var want: [2]u32 = .{ 0, 0 };
        want[i] = 1;
        try testing.expectEqual(want, app.after);
        try testing.expectEqual(@as(u32, if (twice) 6 else 5), app.seen);
    };
}

test "#834: a State read by nobody builds no frame when set" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: State(u32) = .init(&ui, 1);
    defer s.deinit();
    var app: Readers = .{ .s = &s, .reader = null, .set_to = 5 };
    try app.runOn(&ui);
    try testing.expectEqual([2]u32{ 0, 0 }, app.after);
    try testing.expectEqual(5, s.peek());
}

test "#834: a State set in the frame that read it builds one more frame, then the loop is idle" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: State(u32) = .init(&ui, 1);
    defer s.deinit();
    var app: Readers = .{ .s = &s, .reader = .main, .set_to = 2, .from_thread = false };
    try app.runOn(&ui);
    try testing.expectEqual([2]u32{ 1, 0 }, app.after);
    try testing.expectEqual(2, app.seen);
}

test "#834: a State gone takes its reads with it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const s = try testing.allocator.create(State(u32));
    s.* = .init(&ui, 1);
    var app: Readers = .{ .s = s, .reader = second };
    try app.runOn(&ui);
    const reads = &ui.windows.open.items[0].state.reads;
    try testing.expectEqual(1, reads.list.items.len);
    s.deinit();
    testing.allocator.destroy(s);
    try testing.expectEqual(0, reads.list.items.len);
}

test "#834: a read lost to out of memory builds the window again when any State is set" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: State(u32) = .init(&ui, 1);
    defer s.deinit();
    var unread: State(u32) = .init(&ui, 1);
    defer unread.deinit();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    ui.reads.gpa = failing.allocator();
    defer ui.reads.gpa = testing.allocator;
    // The main window reads `s`, unrecorded; `unread` is set.
    var app: Readers = .{ .s = &unread, .reader = null, .set_to = 2 };
    const Both = struct {
        r: *Readers,
        read: *State(u32),
        fn build(b: *@This(), f: *Ui.Frame) !void {
            if (f.window_id == .main) _ = b.read.get(f);
            try b.r.build(f);
        }
    };
    var both: Both = .{ .r = &app, .read = &s };
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(200);
    try ui.run(testing.io, &w, &both, Both.build);
    try testing.expectEqual([2]u32{ 1, 0 }, app.after);
}

const Sums = struct {
    a: *State(u32),
    b: *State(u32),
    inner: Derived(u32) = .{},
    outer: Derived(u32) = .{},
    computed: u32 = 0,

    fn double(app: *Sums, deps: *Deps) u32 {
        app.computed += 1;
        return app.a.get(deps) * 2;
    }

    fn total(app: *Sums, deps: *Deps) u32 {
        app.computed += 1;
        return app.inner.get(deps, app, double) + app.b.get(deps);
    }
};

test "#834: a Derived computes once while its inputs stay, again after one is set; nested ones record every input" {
    var a: State(u32) = .init(null, 1);
    defer a.deinit();
    var b: State(u32) = .init(null, 10);
    defer b.deinit();
    var app: Sums = .{ .a = &a, .b = &b };
    var reads: Reads = .{ .gpa = testing.allocator };
    defer reads.deinit();
    var f: Ui.Frame = .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1, .reads = &reads };
    try testing.expectEqual(12, app.outer.get(&f, &app, Sums.total));
    try testing.expectEqual(2, app.computed);
    try testing.expectEqual(12, app.outer.get(&f, &app, Sums.total));
    try testing.expectEqual(2, app.computed);
    // The frame read both, through the outer one.
    try testing.expectEqual(2, reads.list.items.len);
    try testing.expect(!reads.changed());
    a.set(2);
    try testing.expect(reads.changed());
    try testing.expectEqual(14, app.outer.get(&f, &app, Sums.total));
    try testing.expectEqual(4, app.computed);
    b.set(20);
    try testing.expectEqual(24, app.outer.get(&f, &app, Sums.total));
    try testing.expectEqual(5, app.computed); // the inner one kept
}

test "#834: a Derived past max_inputs computes on every read and its readers follow any set" {
    var states: [max_inputs + 1]State(u32) = undefined;
    for (&states) |*s| s.* = .init(null, 1);
    var reads: Reads = .{ .gpa = testing.allocator };
    defer reads.deinit();
    var f: Ui.Frame = .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1, .reads = &reads };
    const Many = struct {
        fn sum(ss: *[max_inputs + 1]State(u32), deps: *Deps) u32 {
            var n: u32 = 0;
            for (ss) |*s| n += s.get(deps);
            return n;
        }
    };
    const Full = struct {
        fn sum(ss: *[max_inputs + 1]State(u32), deps: *Deps) u32 {
            var n: u32 = 0;
            for (ss[0..max_inputs]) |*s| n += s.get(deps);
            return n + ss[0].get(deps); // read again: one input
        }
    };
    // As many as it remembers, one read twice: kept.
    var full: Derived(u32) = .{};
    try testing.expectEqual(max_inputs + 1, full.get(&f, &states, Full.sum));
    try testing.expect(!reads.lost);
    try testing.expectEqual(max_inputs, reads.list.items.len);
    var d: Derived(u32) = .{};
    try testing.expectEqual(max_inputs + 1, d.get(&f, &states, Many.sum));
    try testing.expect(reads.lost);
    states[max_inputs].set(2);
    try testing.expectEqual(max_inputs + 2, d.get(&f, &states, Many.sum));
}

/// Test-only: two windows both reading `s`; set once, from another
/// thread, in the second frame built.
const BothRead = struct {
    s: *State(u32),
    frames: [2]u32 = .{ 0, 0 },
    after: [2]u32 = .{ 0, 0 },
    seen: [2]u32 = .{ 0, 0 },
    done: bool = false,
    fn build(app: *BothRead, f: *Ui.Frame) !void {
        for (f.events) |e| if (e == .close) return;
        const i: usize = @intCast(@backingInt(f.window_id));
        app.frames[i] += 1;
        if (app.done) app.after[i] += 1;
        app.seen[i] = app.s.get(f);
        if (!app.done and app.frames[0] + app.frames[1] == 2) {
            app.done = true;
            try setFrom(app.s, 9);
        }
    }
};

test "#839: a State both windows read: one set builds both again, each once, and both see it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: State(u32) = .init(&ui, 1);
    defer s.deinit();
    var app: BothRead = .{ .s = &s };
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(200);
    try ui.run(testing.io, &w, &app, BothRead.build);
    try testing.expectEqual([2]u32{ 1, 1 }, app.after);
    try testing.expectEqual([2]u32{ 9, 9 }, app.seen);
}

test "#839: expose names a State in the debug console's values: read as peek, set as set, gone with it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const Mode = enum { list, grid };
    var count: State(u8) = .init(&ui, 3);
    var ratio: State(f32) = .init(&ui, 0.5);
    var mode: State(Mode) = .init(&ui, .list);
    defer ratio.deinit();
    defer mode.deinit();
    try count.expose("count");
    try ratio.expose("ratio");
    try mode.expose("mode");
    try testing.expectEqual(3, ui.values.find("count").?.read().int);
    try testing.expectEqualStrings("list", ui.values.find("mode").?.read().text);
    const v0 = count.version.n.load(.monotonic);
    try ui.values.set("count", .{ .int = 7 });
    try testing.expectEqual(7, count.peek());
    try testing.expect(count.version.n.load(.monotonic) != v0);
    try testing.expectError(error.InvalidValue, ui.values.set("count", .{ .int = 300 })); // past a u8
    try testing.expectEqual(7, count.peek());
    try ui.values.set("mode", .{ .text = "grid" });
    try testing.expectEqual(Mode.grid, mode.peek());
    try testing.expectError(error.InvalidValue, ui.values.set("mode", .{ .text = "table" }));
    try ui.values.set("ratio", .{ .float = 0.25 });
    try testing.expectEqual(0.25, ratio.peek());
    try testing.expectError(error.DuplicateValue, count.expose("count"));
    count.deinit();
    try testing.expect(ui.values.find("count") == null);
    try testing.expect(ui.values.find("mode") != null);
    // No Ui: nothing to name it in.
    var lone: State(bool) = .init(null, false);
    try lone.expose("lone");
}
