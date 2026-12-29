// SPDX-License-Identifier: MIT

//! Waking the frame loop from another thread: a background job that
//! finished (a file loaded, lines counted, a search done) asks for a new
//! frame with `Ui.wake`, and the loop, asleep in the window's `wait`,
//! builds one.
//!
//! Two parts: an atomic flag the loop takes once per turn (`take`), and,
//! on Linux, an eventfd the window's `wait` polls beside its compositor
//! socket, so a sleeping loop wakes at once. Writing to an eventfd adds to
//! its counter and never blocks for a long time; many wakes before the
//! loop runs are one frame.
//!
//! Spec: https://man7.org/linux/man-pages/man2/eventfd.2.html
//! On Windows (#467) an event object (manual reset) does the eventfd's
//! part: `wake` sets it, `take` resets it, and the window's `wait`
//! (`MsgWaitForMultipleObjectsEx`) waits on it beside its messages.
//!
//! Spec (Windows): https://learn.microsoft.com/en-us/windows/win32/sync/event-objects
// ponytail: Cocoa (an empty event) wakes its loop with its backend (E9);
// elsewhere wakes are the flag, taken at the loop's next turn. Likewise
// when no eventfd or event could be made: logged, and a wake waits for
// the next event.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const w32 = @import("../platform/win32/api.zig");

const Waker = @This();

requested: std.atomic.Value(bool) = .init(false),
/// Background jobs under way (`begin`, `done`).
pending: std.atomic.Value(u32) = .init(0),
/// Readable while a wake is pending (Linux); -1 elsewhere or when the
/// eventfd couldn't be made.
fd: i32 = -1,
/// Set while a wake is pending (Windows); null elsewhere or when the
/// event couldn't be made.
event: ?*anyopaque = null,
/// A nudge without an eventfd, for tests to see (`nudge`).
nudged: std.atomic.Value(bool) = .init(false),

/// A waker with its eventfd (nonblocking, closed on exec). Without one
/// (other platforms, or out of fds) wakes still count at the next turn.
pub fn init() Waker {
    if (builtin.os.tag == .windows) {
        const e = w32.CreateEventW(null, 1, 0, null) orelse {
            std.log.scoped(.core).warn("no event for wakes ({d}): they wait for the next message", .{w32.GetLastError()});
            return .{};
        };
        return .{ .event = e };
    }
    if (builtin.os.tag != .linux) return .{};
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) {
        std.log.scoped(.core).warn("no eventfd for wakes ({t}): they wait for the next event", .{linux.errno(rc)});
        return .{};
    }
    return .{ .fd = @intCast(rc) };
}

/// Closes the eventfd.
pub fn deinit(w: *Waker) void {
    if (builtin.os.tag == .windows) if (w.event) |e| {
        _ = w32.CloseHandle(e);
    };
    w.event = null;
    if (w.fd >= 0) _ = linux.close(w.fd);
    w.fd = -1;
}

/// Asks the loop for a new frame. Safe from any thread, any number of
/// times; never blocks.
pub fn wake(w: *Waker) void {
    w.requested.store(true, .release);
    w.signal();
    if (w.fd >= 0) {
        const one: u64 = 1;
        // EAGAIN only when the counter is near 2^64: already pending.
        _ = linux.write(w.fd, std.mem.asBytes(&one), 8);
    }
}

/// Wakes a sleeping loop without asking for a frame (#834): the loop
/// looks itself at what changed (a `State`'s readers) and builds only
/// the windows that need one. Any thread; never blocks.
pub fn nudge(w: *Waker) void {
    if (w.fd < 0) {
        // No eventfd (other platforms): the loop looks each turn anyway;
        // Windows' event, when there's one, wakes it now. The flag first,
        // as `wake` does.
        w.nudged.store(true, .release);
        w.signal();
        return;
    }
    const one: u64 = 1;
    _ = linux.write(w.fd, std.mem.asBytes(&one), 8); // EAGAIN: already pending
}

/// Whether a wake came since the last `take`; clears it (and the fd).
/// Loop thread only.
pub fn take(w: *Waker) bool {
    // The fd first, always: `wake` sets the flag, then writes. A write
    // landing after this read leaves the fd readable for the next wait,
    // which returns once, and the next take reads it; reading only when
    // the flag was set would leave such a write readable for good, and
    // every wait would return at once.
    if (builtin.os.tag == .windows) if (w.event) |e| {
        _ = w32.ResetEvent(e); // as the eventfd's read, first
    };
    if (w.fd >= 0) {
        var n: u64 = undefined;
        _ = linux.read(w.fd, std.mem.asBytes(&n), 8); // EAGAIN: nothing written
    }
    w.nudged.store(false, .release); // as the fd's read takes a nudge
    return w.requested.swap(false, .acq_rel);
}

fn signal(w: *Waker) void {
    if (builtin.os.tag == .windows) if (w.event) |e| {
        _ = w32.SetEvent(e);
    };
}

/// A background job starts (a widget's own, on `Frame.io`): `busy` and
/// `settle` count it until `done`. Any thread.
pub fn begin(w: *Waker) void {
    _ = w.pending.fetchAdd(1, .acq_rel);
}

/// A job ended; it wakes the loop when `wake` (one that ran out of
/// memory doesn't, so it doesn't ask frame after frame). Any thread.
pub fn done(w: *Waker, wake_loop: bool) void {
    // Woken first: a settle that sees no job sees its wake.
    if (wake_loop) w.wake();
    _ = w.pending.fetchSub(1, .acq_rel);
}

/// Whether jobs are under way.
pub fn busy(w: *const Waker) bool {
    return w.pending.load(.acquire) > 0;
}

/// Waits until no job is under way (a headless window's stepped clock:
/// what started lands in its turn). Loop thread.
pub fn settle(w: *Waker, io: std.Io) void {
    // Not given up on a cancel: `run` waits here for jobs using its Io.
    // A cancelled sleep returns at once: yield then, not spin.
    while (w.busy()) io.sleep(.fromMilliseconds(1), .awake) catch std.Thread.yield() catch {};
}

const testing = std.testing;

test "#467: on Windows a wake sets the event from another thread; taking it resets both" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var w: Waker = .init();
    defer w.deinit();
    const e = w.event.?;
    try testing.expect(!w.take());
    try testing.expectEqual(@as(u32, w32.WAIT_TIMEOUT), w32.WaitForSingleObject(e, 0));
    const t = try std.Thread.spawn(.{}, wake, .{&w});
    try testing.expectEqual(@as(u32, w32.WAIT_OBJECT_0), w32.WaitForSingleObject(e, 5000));
    t.join();
    try testing.expect(w.take());
    try testing.expectEqual(@as(u32, w32.WAIT_TIMEOUT), w32.WaitForSingleObject(e, 0));
    w.nudge(); // wakes the wait, asks no frame
    try testing.expectEqual(@as(u32, w32.WAIT_OBJECT_0), w32.WaitForSingleObject(e, 0));
    try testing.expect(!w.take());
}

fn readable(fd: i32, timeout_ms: i32) bool {
    var p = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&p, 1, timeout_ms) == 1;
}

test "a wake from another thread makes the fd readable; taking it clears both" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var w: Waker = .init();
    defer w.deinit();
    try testing.expect(w.fd >= 0);
    try testing.expect(!w.take());
    try testing.expect(!readable(w.fd, 0));
    const t = try std.Thread.spawn(.{}, wake, .{&w});
    try testing.expect(readable(w.fd, 5000));
    t.join();
    w.wake(); // several wakes are one
    try testing.expect(w.take());
    try testing.expect(!w.take());
    try testing.expect(!readable(w.fd, 0));
}

test "a wake split by a take (flag taken, fd written after) leaves nothing readable once taken again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var w: Waker = .init();
    defer w.deinit();
    // The other thread set the flag; the loop took it before the write...
    w.requested.store(true, .release);
    try testing.expect(w.take());
    const one: u64 = 1;
    _ = linux.write(w.fd, std.mem.asBytes(&one), 8); // ...which lands now.
    // The wait returns once for it; the next take must clear the fd, or
    // every wait returns at once (a busy loop).
    _ = w.take();
    try testing.expect(!readable(w.fd, 0));
}

test "#834: a nudge wakes a sleeping loop (the fd readable) without asking for a frame" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var w: Waker = .init();
    defer w.deinit();
    const t = try std.Thread.spawn(.{}, nudge, .{&w});
    try testing.expect(readable(w.fd, 5000));
    t.join();
    try testing.expect(!w.take()); // no frame asked
    try testing.expect(!readable(w.fd, 0)); // and the fd cleared
}

test "#741: begin and done count background jobs; settle returns once the last is done; done wakes" {
    var w: Waker = .init();
    defer w.deinit();
    try testing.expect(!w.busy());
    w.begin();
    w.begin();
    try testing.expect(w.busy());
    // The job waits for the check below: no schedule makes it wake first.
    var go: std.atomic.Value(bool) = .init(false);
    const Job = struct {
        fn run(wk: *Waker, io: std.Io, start: *std.atomic.Value(bool)) void {
            while (!start.load(.acquire)) io.sleep(.fromMilliseconds(1), .awake) catch {};
            wk.done(true);
        }
    };
    var g: std.Io.Group = .init;
    try g.concurrent(testing.io, Job.run, .{ &w, testing.io, &go });
    defer {
        go.store(true, .release); // released and awaited, the checks failing or not
        g.await(testing.io) catch {};
    }
    w.done(false); // ran out of memory: no wake
    try testing.expect(!w.take());
    go.store(true, .release);
    w.settle(testing.io);
    try testing.expect(!w.busy());
    try testing.expect(w.take());
}
