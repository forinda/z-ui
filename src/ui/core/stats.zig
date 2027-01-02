// SPDX-License-Identifier: MIT

//! Performance numbers an app reports about itself, read from outside
//! through the debug server's `stats` (`Ui.stats`): how long the last
//! frames took (`FrameTimes`, percentiles), and memory an app counts by
//! area (`Counting`). What only the app knows (its own caches, its
//! background jobs) it adds with a `Hook`.

const std = @import("std");
const FrameTime = @import("Ui.zig").FrameTime;

/// Why a frame was built (#1142): what made its window need one, as
/// many as came together. None set: something else asked (a wake, the
/// theme, another window's input).
pub const Reasons = packed struct(u16) {
    /// The window's first frame.
    first: bool = false,
    /// Input: pointer, keys, text, touch, a screen reader's request.
    input: bool = false,
    /// The window's size, scale, state or focus changed.
    window: bool = false,
    /// A `zui.State` a frame read was set.
    state: bool = false,
    /// The app's timers, fds, posts or child processes.
    source: bool = false,
    /// `Frame.redrawIn` or `redrawAt` came due (animations too).
    redraw: bool = false,
    /// A network answer: a fetch, a stream's bytes, a socket, a sign-in.
    net: bool = false,
    /// A portal's or the desktop's answer.
    portal: bool = false,
    _: u8 = 0,

    /// The reasons' names, in field order.
    pub const names = [_][]const u8{ "first", "input", "window", "state", "source", "redraw", "net", "portal" };

    /// The two joined.
    pub fn with(a: Reasons, b: Reasons) Reasons {
        return @bitCast(@as(u16, @bitCast(a)) | @as(u16, @bitCast(b)));
    }

    /// Whether none is set.
    pub fn none(r: Reasons) bool {
        return @as(u16, @bitCast(r)) == 0;
    }

    /// The reasons as a JSON array of names (`["input","state"]`);
    /// none: `["other"]`.
    pub fn jsonStringify(r: Reasons, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginArray();
        if (r.none()) try w.write("other");
        const bits: u16 = @bitCast(r);
        for (names, 0..) |n, i| if (bits & (@as(u16, 1) << @intCast(i)) != 0) try w.write(n);
        try w.endArray();
    }
};

/// The times of the last frames shown, oldest dropped first.
pub const FrameTimes = struct {
    times: [capacity]FrameTime = undefined,
    /// Times kept (at most `capacity`).
    len: usize = 0,
    /// Where the next goes.
    next: usize = 0,

    /// Frames kept: two seconds at 120 Hz.
    pub const capacity = 240;

    /// Which part of a frame's time.
    pub const Part = enum { build, layout, render, present, total };

    /// A part's spread over the frames kept, in microseconds: nearest
    /// rank percentiles; all 0 with no frames.
    pub const Summary = struct { p50: u64 = 0, p95: u64 = 0, p99: u64 = 0, max: u64 = 0 };

    /// Keeps `t`, dropping the oldest when full.
    pub fn add(ft: *FrameTimes, t: FrameTime) void {
        ft.times[ft.next] = t;
        ft.next = (ft.next + 1) % capacity;
        ft.len = @min(ft.len + 1, capacity);
    }

    /// `part`'s percentiles over the frames kept.
    pub fn summary(ft: *const FrameTimes, part: Part) Summary {
        if (ft.len == 0) return .{};
        var us: [capacity]u64 = undefined;
        for (ft.times[0..ft.len], us[0..ft.len]) |t, *u| u.* = @divTrunc(switch (part) {
            .build => t.build_ns,
            .layout => t.layout_ns,
            .render => t.render_ns,
            .present => t.present_ns,
            .total => t.total(),
        }, std.time.ns_per_us);
        const sorted = us[0..ft.len];
        std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
        return .{ .p50 = rank(sorted, 50), .p95 = rank(sorted, 95), .p99 = rank(sorted, 99), .max = sorted[sorted.len - 1] };
    }

    /// The newest `n` times kept (or all of them), newest last, into
    /// `out` (at least `n` long); how many.
    pub fn newest(ft: *const FrameTimes, n: usize, out: []FrameTime) usize {
        const k = @min(n, ft.len, out.len);
        for (0..k) |i| out[i] = ft.times[(ft.next + capacity - k + i) % capacity];
        return k;
    }

    /// The nearest rank `p` percentile of `sorted` (not empty).
    fn rank(sorted: []const u64, p: usize) u64 {
        const at = (p * sorted.len + 99) / 100; // ceil(p/100 · n), 1-based
        return sorted[@max(at, 1) - 1];
    }
};

/// An allocator counting what goes through it to `child`: bytes in use,
/// their peak, allocations made. An app puts one under each area it
/// wants numbers for and reports them from its `Hook`. It must not move
/// while its `allocator()` is in use. Not thread-safe.
pub const Counting = struct {
    child: std.mem.Allocator,
    in_use: usize = 0,
    peak: usize = 0,
    allocations: u64 = 0,

    /// The counting allocator.
    pub fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grew(c: *Counting, old: usize, new: usize) void {
        c.in_use = c.in_use - old + new;
        c.peak = @max(c.peak, c.in_use);
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ret: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.child.rawAlloc(len, a, ret) orelse return null;
        c.allocations += 1;
        c.grew(0, len);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        if (!c.child.rawResize(memory, a, new_len, ret)) return false;
        c.grew(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.child.rawRemap(memory, a, new_len, ret) orelse return null;
        c.grew(memory.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ret: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        c.child.rawFree(memory, a, ret);
        c.in_use -= memory.len;
    }

    /// `{"in_use", "peak", "allocations"}`, for a `Hook`.
    pub fn jsonStringify(c: Counting, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.write(.{ .in_use = c.in_use, .peak = c.peak, .allocations = c.allocations });
    }
};

/// What an app adds to `stats`: `write` puts fields (`objectField`, then
/// a value) into the `app` object, from the thread running the frame
/// loop.
pub const Hook = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, w: *std.json.Stringify) std.json.Stringify.Error!void,
};

const testing = std.testing;

test "Reasons: JSON names, other when none" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var js: std.json.Stringify = .{ .writer = &w };
    try js.write(Reasons{ .input = true, .state = true });
    try std.testing.expectEqualStrings("[\"input\",\"state\"]", w.buffered());
    w = .fixed(&buf);
    js = .{ .writer = &w };
    try js.write(Reasons{});
    try std.testing.expectEqualStrings("[\"other\"]", w.buffered());
}

test "FrameTimes.newest: the last n, newest last, across the wrap" {
    var ft: FrameTimes = .{};
    for (0..FrameTimes.capacity + 3) |i| ft.add(.{ .build_ns = i });
    var out: [4]FrameTime = undefined;
    try std.testing.expectEqual(@as(usize, 4), ft.newest(4, &out));
    try std.testing.expectEqual(@as(u64, FrameTimes.capacity - 1), out[0].build_ns);
    try std.testing.expectEqual(@as(u64, FrameTimes.capacity + 2), out[3].build_ns);
}

test "frame times: the last ones kept, percentiles by nearest rank" {
    var t: FrameTimes = .{};
    try testing.expectEqual(0, t.summary(.total).p50);
    for (1..101) |ms| t.add(.{ .build_ns = ms * 1000, .render_ns = 0, .present_ns = 0 });
    const s = t.summary(.build);
    try testing.expectEqual(50, s.p50);
    try testing.expectEqual(95, s.p95);
    try testing.expectEqual(99, s.p99);
    try testing.expectEqual(100, s.max);
    // Past the capacity, the oldest go.
    for (0..FrameTimes.capacity) |_| t.add(.{ .build_ns = 5000 });
    try testing.expectEqual(5, t.summary(.build).max);
    try testing.expectEqual(FrameTimes.capacity, t.len);
}

test "a counting allocator: bytes in use, the peak, allocations made" {
    var c: Counting = .{ .child = testing.allocator };
    const a = c.allocator();
    const x = try a.alloc(u8, 100);
    const y = try a.alloc(u8, 50);
    try testing.expectEqual(150, c.in_use);
    a.free(x);
    try testing.expectEqual(50, c.in_use);
    try testing.expectEqual(150, c.peak);
    try testing.expectEqual(2, c.allocations);
    const z = try a.realloc(y, 20); // shrinking: in place
    try testing.expectEqual(20, c.in_use);
    a.free(z);
    try testing.expectEqual(0, c.in_use);
}
