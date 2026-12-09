// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A timer on the wall clock (`Frame.redrawAt`): a `CLOCK_REALTIME`
//! timerfd armed at an absolute time with `TFD_TIMER_ABSTIME` and
//! `TFD_TIMER_CANCEL_ON_SET`. It fires at that time however long the
//! machine slept in between (the frame clock, `CLOCK_MONOTONIC`, stops
//! in a suspend), and its read fails with `ECANCELED` as soon as the
//! wall clock is set (NTP stepping it, the user changing the time), so
//! a frame is built then too. No wakeups in between. The window polls
//! `fd` with the rest of what it waits on.
//!
//! Spec: https://man7.org/linux/man-pages/man2/timerfd_create.2.html

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const log = std.log.scoped(.wayland);

/// What a wall timer says when read.
pub const Wake = enum {
    /// Nothing yet.
    none,
    /// The time it was set for came.
    due,
    /// The wall clock was set (stepped, changed by the user) while it
    /// was armed: what was worked out from it is stale. Disarmed.
    clock_changed,
};

/// The timer: armed by `arm`, read by `take`. Linux only: elsewhere
/// `fd` stays -1 and nothing fires.
pub const Timer = struct {
    /// The timerfd, made on the first `arm`; -1 before, or when it
    /// couldn't be made (logged at info: frames then wait on the frame
    /// clock only). Poll it for reading.
    fd: linux.fd_t = -1,
    /// What it's armed for, in ns since 1970; null when disarmed.
    at: ?i96 = null,
    /// Making the fd failed: not tried again.
    failed: bool = false,

    /// Arms the timer for `at` (ns since 1970 UTC; a time gone fires at
    /// once), or disarms it (null). The same time as armed does nothing.
    /// False when a time couldn't be armed (no timerfd): the caller
    /// wakes for it some other way.
    pub fn arm(t: *Timer, at: ?i96) bool {
        if (builtin.os.tag != .linux) return at == null;
        if (t.at == at) return true;
        if (t.fd < 0) {
            if (at == null) return true;
            if (t.failed) return false;
            const rc = linux.timerfd_create(.REALTIME, .{ .NONBLOCK = true, .CLOEXEC = true });
            if (linux.errno(rc) != .SUCCESS) {
                log.info("no wall-clock timer ({t}): frames at a time of day wait on the frame clock", .{linux.errno(rc)});
                t.failed = true;
                return false;
            }
            t.fd = @intCast(rc);
        }
        // Disarmed with no flags: off the kernel's cancel list too, so a
        // clock set no longer makes the fd readable.
        const a = at orelse {
            t.disarm();
            return true;
        };
        // A time at or before the epoch is one long gone: the first
        // nanosecond fires at once all the same.
        const ns: i96 = @max(1, a);
        const spec: linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = @intCast(@min(@divFloor(ns, std.time.ns_per_s), std.math.maxInt(isize))), .nsec = @intCast(@mod(ns, std.time.ns_per_s)) },
        };
        const rc = linux.timerfd_settime(t.fd, .{ .ABSTIME = true, .CANCEL_ON_SET = true }, &spec, null);
        if (linux.errno(rc) != .SUCCESS) {
            log.info("the wall-clock timer can't be set ({t})", .{linux.errno(rc)});
            t.disarm(); // the old expiry may still be armed
            return false;
        }
        t.at = at;
        return true;
    }

    /// Reads the timer without blocking: due (and disarmed), the clock
    /// set (and disarmed: `arm` again), or nothing yet. Read whenever
    /// there's an fd, armed or not as far as we know, so a readable fd
    /// is always drained (one left readable would wake every poll).
    pub fn take(t: *Timer) Wake {
        if (builtin.os.tag != .linux or t.fd < 0) return .none;
        var count: u64 = 0;
        const rc = linux.read(t.fd, std.mem.asBytes(&count), @sizeOf(u64));
        const armed = t.at != null;
        switch (linux.errno(rc)) {
            .SUCCESS => {
                t.disarm(); // off the cancel list: a later clock set wakes nothing
                return if (armed) .due else .none;
            },
            .CANCELED => {
                // The kernel keeps the expiry armed after ECANCELED:
                // disarm it, or it fires later for a time no frame asked.
                t.disarm();
                return if (armed) .clock_changed else .none;
            },
            else => return .none, // EAGAIN: not yet
        }
    }

    /// Disarms with no flags (it_value 0), which also takes the fd off
    /// the kernel's cancel-on-set list.
    fn disarm(t: *Timer) void {
        const zero: linux.itimerspec = .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = 0, .nsec = 0 } };
        _ = linux.timerfd_settime(t.fd, .{}, &zero, null);
        t.at = null;
    }

    /// Closes the fd.
    pub fn deinit(t: *Timer) void {
        if (t.fd >= 0) _ = linux.close(t.fd);
        t.* = .{};
    }
};

const testing = std.testing;

fn nowNs() i96 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec;
}

test "a wall timer set for a time gone fires at once; one set for later doesn't, nor once disarmed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t: Timer = .{};
    defer t.deinit();
    try testing.expectEqual(.none, t.take()); // never armed
    _ = t.arm(nowNs() + std.time.ns_per_s * 3600);
    try testing.expect(t.fd >= 0);
    try testing.expectEqual(.none, t.take());
    _ = t.arm(nowNs() - std.time.ns_per_s);
    var p = [_]linux.pollfd{.{ .fd = t.fd, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, linux.poll(&p, 1, 1000));
    try testing.expectEqual(.due, t.take());
    try testing.expectEqual(null, t.at);
    try testing.expectEqual(.none, t.take()); // once
    // Re-armed for a time gone, then disarmed before it's read: nothing.
    _ = t.arm(1);
    _ = t.arm(null);
    try testing.expectEqual(.none, t.take());
}

test "a timer the kernel still holds after we let it go is drained, never left readable" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t: Timer = .{};
    defer t.deinit();
    _ = t.arm(nowNs() + 20 * std.time.ns_per_ms);
    // As after a read we didn't count (ECANCELED, a failed set): the
    // kernel's expiry stands, ours doesn't.
    t.at = null;
    _ = t.arm(null); // the same as ours: nothing sent
    var p = [_]linux.pollfd{.{ .fd = t.fd, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, linux.poll(&p, 1, 1000));
    try testing.expectEqual(.none, t.take()); // no frame asked for it
    try testing.expectEqual(0, linux.poll(&p, 1, 0)); // drained
}
