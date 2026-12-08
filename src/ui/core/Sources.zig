// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The app's own things for the frame loop to wait on, besides the
//! window: timers, file descriptors and results posted from other
//! threads. Each is heard in the next frame built (`Frame.timers`,
//! `Frame.fds`, `Frame.posts`), once, like an event.
//!
//! The idea is GLib's main loop sources, cut down: `Ui.run` asks
//! `tick` each turn what came due (timers on the frame clock, so a
//! headless window's stepped clock drives them; fds by a poll(2) that
//! doesn't block), sleeps in the window's `wait` until the soonest
//! timer (`nextDue`) or until one of the fds still unheard is ready
//! (`armed`), and `take` hands what came to the frame. An fd that is
//! ready but not yet heard isn't polled again, so a window waiting for
//! its frame callback doesn't spin on it.
//!
//! Posts are fixed-size (`Post`: a kind and a 64-bit value: a count,
//! an index, a pointer to the worker's own result) in a fixed queue, so
//! a worker thread never allocates; `Ui.post` adds one and wakes the
//! loop (core/wake.zig).
//!
//! Spec: https://man7.org/linux/man-pages/man2/poll.2.html
// ponytail: fds are Linux only (poll(2) as a syscall); `watchFd` is
// `Unsupported` elsewhere until the Win32 and Cocoa backends wait on
// their own handles (M6).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const Sources = @This();

gpa: std.mem.Allocator,
timers: std.ArrayList(Entry) = .empty,
/// The id the next timer gets.
next_id: u32 = 1,
watches: std.ArrayList(Watch) = .empty,
/// The frame clock as of the last `tick` (`Ui.clock_ms`): timers are
/// due from here.
now_ms: i64 = 0,
/// Whether `start` has run.
started: bool = false,
/// Posted from any thread (`post`), oldest first; `lock` guards them.
posted: [max_posts]Post = undefined,
posted_len: usize = 0,
lock: std.atomic.Value(bool) = .init(false),

/// At most this many timers at once (`TooManyTimers`).
pub const max_timers = 64;
/// At most this many watched fds (`TooManyFds`): the window's `wait`
/// polls them from a fixed array.
pub const max_fds = 16;
/// At most this many posts waiting for a frame (`QueueFull`).
pub const max_posts = 64;

/// A timer (`addTimer`), as `Frame.timers` names it when it fires.
pub const Timer = enum(u32) { _ };

/// What a watched fd is waited for (`watchFd`: `readable`, `writable`
/// or both) and what it was ready for (`Frame.fds`). `hangup`, `failed`
/// and `closed` come whether asked or not, and end the watch.
pub const Ready = packed struct(u8) {
    /// There is something to read (POLLIN).
    readable: bool = false,
    /// A write won't block (POLLOUT).
    writable: bool = false,
    /// The other end is gone (POLLHUP): read what's left, to the end.
    hangup: bool = false,
    /// An error on the fd (POLLERR).
    failed: bool = false,
    /// The fd isn't open (POLLNVAL): closed while watched.
    closed: bool = false,
    _: u3 = 0,

    /// Whether nothing is set.
    pub fn none(r: Ready) bool {
        return @as(u8, @bitCast(r)) == 0;
    }

    /// Whether the fd is done with: the watch ends once this is heard.
    pub fn ends(r: Ready) bool {
        return r.hangup or r.failed or r.closed;
    }
};

/// A watched fd that was ready, as a frame hears it.
pub const Fd = struct { fd: i32, ready: Ready };

/// A result handed from another thread (`Ui.post`): what it is
/// (`kind`, the app's own numbering) and a value (a count, an index,
/// `@intFromPtr` of a result the worker allocated and the app frees).
pub const Post = struct { kind: u32, value: u64 = 0 };

pub const Error = error{
    OutOfMemory,
    /// `max_timers` are running.
    TooManyTimers,
    /// `max_fds` are watched.
    TooManyFds,
    /// A negative fd.
    InvalidFd,
    /// No fd watching on this platform (only Linux has it yet).
    Unsupported,
};

/// What a frame hears (`take`), in the frame's arena.
pub const Heard = struct {
    timers: []const Timer = &.{},
    fds: []const Fd = &.{},
    posts: []const Post = &.{},
};

const Entry = struct {
    id: Timer,
    /// When it fires next, on the frame clock; maxInt once a one-shot
    /// timer fired.
    due: i64,
    /// Repeats every this many ms; 0 fires once.
    every: u32,
    /// Fired and not yet heard.
    fired: bool = false,
};

const Watch = struct {
    fd: i32,
    want: Ready,
    /// Ready and not yet heard: not polled until it is.
    ready: Ready = .{},
};

/// No timers, fds or posts. Frees with `deinit`.
pub fn init(gpa: std.mem.Allocator) Sources {
    return .{ .gpa = gpa };
}

/// Frees the lists; leaves the fds open (they're the app's).
pub fn deinit(s: *Sources) void {
    s.timers.deinit(s.gpa);
    s.watches.deinit(s.gpa);
}

/// Starts a timer that fires `ms` milliseconds from now on the frame
/// clock (started before `run`: from its start, `start`), and, with `repeat`, every `ms` after that (at least 1 ms
/// apart; firings missed while the app was busy are one). Heard in the
/// next frame built after it fires (`Frame.timers`). A one-shot timer
/// ends once heard.
pub fn addTimer(s: *Sources, ms: u32, repeat: bool) Error!Timer {
    if (s.timers.items.len >= max_timers) return error.TooManyTimers;
    const id: Timer = @fromBackingInt(@intCast(s.next_id));
    try s.timers.append(s.gpa, .{ .id = id, .due = s.now_ms +| ms, .every = if (repeat) @max(1, ms) else 0 });
    // ponytail: ids wrap after 2^32 timers; a live one would need to
    // outlast them all to be confused with a new one.
    s.next_id +%= 1;
    return id;
}

/// Stops a timer; a firing not yet heard is dropped. A timer that ended
/// or never was is ignored.
pub fn removeTimer(s: *Sources, timer: Timer) void {
    for (s.timers.items, 0..) |t, i| if (t.id == timer) {
        _ = s.timers.orderedRemove(i);
        return;
    };
}

/// Watches `fd` (the app's: a pipe, a socket to a language server) for
/// `want` (`readable`, `writable`): when it is, the next frame built
/// hears it (`Frame.fds`), and it is polled again only after that, so
/// read or write it in that frame, or unwatch it (a writable fd that
/// stays watched gives a frame every turn). Watching an fd again
/// replaces what it's watched for. A hangup, an error or the fd closed
/// while watched (`Ready.ends`) is heard once and ends the watch;
/// unwatch before closing, or the fd's number, reused, may be another
/// file's. Linux only (`Unsupported` elsewhere).
pub fn watchFd(s: *Sources, fd: i32, want: Ready) Error!void {
    if (builtin.os.tag != .linux) return error.Unsupported;
    if (fd < 0) return error.InvalidFd;
    for (s.watches.items) |*w| if (w.fd == fd) {
        w.* = .{ .fd = fd, .want = want };
        return;
    };
    if (s.watches.items.len >= max_fds) return error.TooManyFds;
    try s.watches.append(s.gpa, .{ .fd = fd, .want = want });
}

/// Stops watching `fd`; a readiness not yet heard is dropped.
pub fn unwatchFd(s: *Sources, fd: i32) void {
    for (s.watches.items, 0..) |w, i| if (w.fd == fd) {
        _ = s.watches.orderedRemove(i);
        return;
    };
}

/// Queues `p` for the next frame (`Frame.posts`). Safe from any
/// thread; never blocks for long, never allocates. `QueueFull` when
/// `max_posts` wait: the loop is behind, try again later. Doesn't wake
/// the loop: `Ui.post` does both.
pub fn post(s: *Sources, p: Post) error{QueueFull}!void {
    s.acquire();
    defer s.release();
    if (s.posted_len >= max_posts) return error.QueueFull;
    s.posted[s.posted_len] = p;
    s.posted_len += 1;
}

/// Sets the clock's origin: `Ui.run` calls it once, before its first
/// `tick`, with the frame clock, which may start anywhere (the system's
/// monotonic clock). Timers started before then count from `now_ms`.
pub fn start(s: *Sources, now_ms: i64) void {
    if (s.started) return;
    s.started = true;
    for (s.timers.items) |*t| t.due +|= now_ms -| s.now_ms;
    s.now_ms = now_ms;
}

/// Moves the clock to `now_ms`, fires the timers due and polls the
/// fds not yet heard without blocking. Returns whether anything waits
/// to be heard (`take`). Loop thread only.
pub fn tick(s: *Sources, now_ms: i64) bool {
    s.now_ms = now_ms;
    var any = false;
    for (s.timers.items) |*t| {
        if (now_ms >= t.due) {
            t.fired = true;
            // A repeating timer keeps its beat; one late by more than an
            // interval skips to the next beat after now.
            t.due = if (t.every == 0) std.math.maxInt(i64) else t.due +| @as(i64, t.every) * (@divTrunc(now_ms - t.due, t.every) + 1);
        }
        any = any or t.fired;
    }
    if (builtin.os.tag == .linux) any = s.pollReady() or any;
    s.acquire();
    defer s.release();
    return any or s.posted_len > 0;
}

/// Polls the armed fds without blocking; marks those ready. Returns
/// whether any watch is ready and unheard.
fn pollReady(s: *Sources) bool {
    var buf: [max_fds]linux.pollfd = undefined;
    const fds = s.armed(&buf);
    if (fds.len > 0) {
        const rc = linux.poll(fds.ptr, fds.len, 0);
        // EINTR or ENOMEM: nothing this turn; the next turn polls again.
        if (linux.errno(rc) == .SUCCESS and rc > 0) for (fds) |p| {
            if (p.revents == 0) continue;
            for (s.watches.items) |*w| if (w.fd == p.fd) {
                w.ready = .{
                    .readable = p.revents & linux.POLL.IN != 0,
                    .writable = p.revents & linux.POLL.OUT != 0,
                    .hangup = p.revents & linux.POLL.HUP != 0,
                    .failed = p.revents & linux.POLL.ERR != 0,
                    .closed = p.revents & linux.POLL.NVAL != 0,
                };
            };
        };
    }
    for (s.watches.items) |w| if (!w.ready.none()) return true;
    return false;
}

/// When the next timer fires (frame clock, ms), or null with none
/// running. The loop sleeps no longer than this.
pub fn nextDue(s: *const Sources) ?i64 {
    var soonest: i64 = std.math.maxInt(i64);
    for (s.timers.items) |t| soonest = @min(soonest, t.due);
    return if (soonest == std.math.maxInt(i64)) null else soonest;
}

/// The fds to wait on (those not ready-and-unheard), as poll(2) takes
/// them, in `buf`. Linux only.
pub fn armed(s: *const Sources, buf: *[max_fds]linux.pollfd) []linux.pollfd {
    var n: usize = 0;
    for (s.watches.items) |w| if (w.ready.none()) {
        var events: i16 = 0;
        if (w.want.readable) events |= linux.POLL.IN;
        if (w.want.writable) events |= linux.POLL.OUT;
        buf[n] = .{ .fd = w.fd, .events = events, .revents = 0 };
        n += 1;
    };
    return buf[0..n];
}

/// Hands what came since the last `take` to a frame: fired timers,
/// ready fds and posts, oldest first, copied into `arena`. Each is
/// heard once: one-shot timers and watches that ended are dropped, the
/// rest armed again. On `OutOfMemory` nothing is taken. Loop thread
/// only.
pub fn take(s: *Sources, arena: std.mem.Allocator) error{OutOfMemory}!Heard {
    // Everything allocated before anything changes.
    var fired: usize = 0;
    for (s.timers.items) |t| fired += @intFromBool(t.fired);
    var ready: usize = 0;
    for (s.watches.items) |w| ready += @intFromBool(!w.ready.none());
    const posted = blk: {
        s.acquire();
        defer s.release();
        break :blk s.posted_len;
    };
    const timers = try arena.alloc(Timer, fired);
    errdefer arena.free(timers);
    const fds = try arena.alloc(Fd, ready);
    errdefer arena.free(fds);
    const posts = try arena.alloc(Post, posted);

    var n: usize = 0;
    var i: usize = 0;
    while (i < s.timers.items.len) {
        const t = &s.timers.items[i];
        if (t.fired) {
            timers[n] = t.id;
            n += 1;
            t.fired = false;
            if (t.every == 0) {
                _ = s.timers.orderedRemove(i);
                continue;
            }
        }
        i += 1;
    }
    n = 0;
    i = 0;
    while (i < s.watches.items.len) {
        const w = &s.watches.items[i];
        if (!w.ready.none()) {
            fds[n] = .{ .fd = w.fd, .ready = w.ready };
            n += 1;
            if (w.ready.ends()) {
                _ = s.watches.orderedRemove(i);
                continue;
            }
            w.ready = .{};
        }
        i += 1;
    }
    // More may have come since: the first `posted` are taken.
    s.acquire();
    defer s.release();
    @memcpy(posts, s.posted[0..posted]);
    std.mem.copyForwards(Post, s.posted[0 .. s.posted_len - posted], s.posted[posted..s.posted_len]);
    s.posted_len -= posted;
    return .{ .timers = timers, .fds = fds, .posts = posts };
}

// ponytail: a spin lock around the post queue: held for a few stores,
// so a wait is short; std.Io.Mutex wants an `io` posters may not have.
fn acquire(s: *Sources) void {
    while (s.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn release(s: *Sources) void {
    s.lock.store(false, .release);
}

const testing = std.testing;

fn pipe() ![2]i32 {
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.NoPipe;
    return p;
}

fn closeFd(fd: i32) void {
    _ = linux.close(fd);
}

test "a one-shot timer fires at its time on the frame clock and is heard once" {
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    _ = s.tick(1000);
    const t = try s.addTimer(50, false);
    try testing.expectEqual(1050, s.nextDue());
    try testing.expect(!s.tick(1049));
    try testing.expect(s.tick(1050));
    try testing.expectEqual(null, s.nextDue()); // fired: nothing more due
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.timers);
    try testing.expectEqualSlices(Timer, &.{t}, heard.timers);
    try testing.expectEqual(0, (try s.take(testing.allocator)).timers.len);
    try testing.expect(!s.tick(5000));
    try testing.expectEqual(0, s.timers.items.len); // ended
}

test "a timer started before the loop counts from the loop's first clock, whatever its origin" {
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    _ = try s.addTimer(1000, false);
    s.start(60_000); // the system clock's first sample
    try testing.expect(!s.tick(60_000));
    try testing.expectEqual(61_000, s.nextDue());
    try testing.expect(s.tick(61_000));
}

test "a repeating timer fires every interval; firings missed while busy are one" {
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const t = try s.addTimer(100, true);
    try testing.expect(s.tick(100));
    try testing.expectEqual(200, s.nextDue());
    try testing.expect(s.tick(450)); // 200, 300 and 400 missed
    try testing.expectEqual(500, s.nextDue()); // then on its beat again
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.timers);
    try testing.expectEqualSlices(Timer, &.{t}, heard.timers);
    try testing.expect(s.tick(500));
}

test "a timer of 0 ms fires at the next turn; repeating, at least 1 ms apart" {
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    _ = try s.addTimer(0, false);
    _ = try s.addTimer(0, true);
    try testing.expect(s.tick(0));
    try testing.expectEqual(1, s.nextDue());
}

test "a timer removed before it's heard is never heard; others keep going" {
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const a = try s.addTimer(10, false);
    const b = try s.addTimer(20, false);
    try testing.expect(a != b);
    try testing.expect(s.tick(30));
    s.removeTimer(a);
    s.removeTimer(@fromBackingInt(@intCast(9999))); // unknown: ignored
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.timers);
    try testing.expectEqualSlices(Timer, &.{b}, heard.timers);
}

test "past max_timers a timer is refused, and one more fits once one ends" {
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    var first: Timer = undefined;
    for (0..max_timers) |i| {
        const t = try s.addTimer(10, false);
        if (i == 0) first = t;
    }
    try testing.expectError(error.TooManyTimers, s.addTimer(10, false));
    s.removeTimer(first);
    _ = try s.addTimer(10, false);
}

test "posts arrive in order, each heard once; past max_posts the queue refuses" {
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    for (0..max_posts) |i| try s.post(.{ .kind = 1, .value = i });
    try testing.expectError(error.QueueFull, s.post(.{ .kind = 1 }));
    try testing.expect(s.tick(0));
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.posts);
    try testing.expectEqual(max_posts, heard.posts.len);
    for (heard.posts, 0..) |p, i| try testing.expectEqual(Post{ .kind = 1, .value = i }, p);
    try testing.expect(!s.tick(0));
    try s.post(.{ .kind = 2 }); // room again
}

test "posts from several threads all arrive" {
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const Worker = struct {
        fn run(src: *Sources, kind: u32) void {
            for (0..10) |i| src.post(.{ .kind = kind, .value = i }) catch unreachable;
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &s, @as(u32, @intCast(i)) });
    for (threads) |t| t.join();
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.posts);
    try testing.expectEqual(40, heard.posts.len);
    // Each thread's own posts in the order it posted them.
    var next: [4]u64 = @splat(0);
    for (heard.posts) |p| {
        try testing.expectEqual(next[p.kind], p.value);
        next[p.kind] += 1;
    }
}

test "a watched pipe is heard readable once, then again only after it was heard" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const p = try pipe();
    defer closeFd(p[0]);
    defer closeFd(p[1]);
    try s.watchFd(p[0], .{ .readable = true });
    var buf: [max_fds]linux.pollfd = undefined;
    try testing.expectEqual(1, s.armed(&buf).len);
    try testing.expect(!s.tick(0));
    _ = linux.write(p[1], "x", 1);
    try testing.expect(s.tick(0));
    try testing.expectEqual(0, s.armed(&buf).len); // ready, unheard: not waited on
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.fds);
    try testing.expectEqualSlices(Fd, &.{.{ .fd = p[0], .ready = .{ .readable = true } }}, heard.fds);
    try testing.expectEqual(1, s.armed(&buf).len); // armed again
    try testing.expect(s.tick(0)); // still unread: heard again
    var drop: [1]u8 = undefined;
    _ = linux.read(p[0], &drop, 1);
    testing.allocator.free((try s.take(testing.allocator)).fds);
    try testing.expect(!s.tick(0));
}

test "a pipe watched for writing is heard writable; watching it again replaces the want" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const p = try pipe();
    defer closeFd(p[0]);
    defer closeFd(p[1]);
    try s.watchFd(p[1], .{ .writable = true });
    try testing.expect(s.tick(0));
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.fds);
    try testing.expectEqualSlices(Fd, &.{.{ .fd = p[1], .ready = .{ .writable = true } }}, heard.fds);
    try s.watchFd(p[1], .{ .readable = true }); // never readable: a write end
    try testing.expectEqual(1, s.watches.items.len);
    try testing.expect(!s.tick(0));
    s.unwatchFd(p[1]);
    s.unwatchFd(12345); // unknown: ignored
    try testing.expectEqual(0, s.watches.items.len);
}

test "the write end closed: the read end's hangup is heard once and ends the watch" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const p = try pipe();
    defer closeFd(p[0]);
    try s.watchFd(p[0], .{ .readable = true });
    _ = linux.write(p[1], "x", 1);
    closeFd(p[1]);
    try testing.expect(s.tick(0));
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.fds);
    try testing.expectEqual(1, heard.fds.len);
    try testing.expect(heard.fds[0].ready.readable and heard.fds[0].ready.hangup); // the last byte too
    try testing.expect(heard.fds[0].ready.ends());
    try testing.expectEqual(0, s.watches.items.len);
    try testing.expect(!s.tick(0));
}

test "an fd closed while watched is heard as closed once and ends the watch" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const p = try pipe();
    defer closeFd(p[1]);
    try s.watchFd(p[0], .{ .readable = true });
    closeFd(p[0]); // POLLNVAL, and poll returns at once for it
    try testing.expect(s.tick(0));
    const heard = try s.take(testing.allocator);
    defer testing.allocator.free(heard.fds);
    try testing.expectEqualSlices(Fd, &.{.{ .fd = p[0], .ready = .{ .closed = true } }}, heard.fds);
    try testing.expectEqual(0, s.watches.items.len);
}

test "past max_fds a watch is refused; a negative fd is invalid" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    for (0..max_fds) |i| try s.watchFd(@intCast(100 + i), .{ .readable = true });
    try testing.expectError(error.TooManyFds, s.watchFd(500, .{ .readable = true }));
    try s.watchFd(100, .{ .writable = true }); // already watched: still fits
    try testing.expectError(error.InvalidFd, s.watchFd(-1, .{ .readable = true }));
}

test "fds are unsupported off Linux" {
    if (builtin.os.tag == .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    try testing.expectError(error.Unsupported, s.watchFd(3, .{ .readable = true }));
}

fn everything(gpa: std.mem.Allocator) !void {
    var s: Sources = .init(gpa);
    defer s.deinit();
    const a = try s.addTimer(10, true);
    _ = try s.addTimer(20, false);
    if (builtin.os.tag == .linux) {
        try s.watchFd(0, .{ .writable = true });
        try s.watchFd(1, .{ .writable = true });
    }
    try s.post(.{ .kind = 7 });
    _ = s.tick(30);
    // Taken whole or not at all: a failed take leaves it all for the
    // next try.
    const heard = s.take(gpa) catch |err| {
        try testing.expectEqual(2, s.timers.items.len);
        try testing.expectEqual(1, s.posted_len);
        return err;
    };
    defer gpa.free(heard.timers);
    defer gpa.free(heard.fds);
    defer gpa.free(heard.posts);
    try testing.expectEqual(2, heard.timers.len);
    try testing.expectEqual(1, heard.posts.len);
    try testing.expectEqual(1, s.timers.items.len);
    s.removeTimer(a);
}

test "out of memory anywhere leaks nothing and loses nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, everything, .{});
}
