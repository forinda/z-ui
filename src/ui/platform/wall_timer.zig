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
    pub fn arm(t: *Timer, at: ?i96) void {
        if (builtin.os.tag != .linux) return;
        if (t.at == at) return;
        if (t.fd < 0) {
            if (at == null or t.failed) return;
            const rc = linux.timerfd_create(.REALTIME, .{ .NONBLOCK = true, .CLOEXEC = true });
            if (linux.errno(rc) != .SUCCESS) {
                log.info("no wall-clock timer ({t}): frames at a time of day wait on the frame clock", .{linux.errno(rc)});
                t.failed = true;
                return;
            }
            t.fd = @intCast(rc);
        }
        // Zero disarms; a time at or before the epoch is one long gone:
        // the first nanosecond fires at once all the same.
        const ns: i96 = if (at) |a| @max(1, a) else 0;
        const spec: linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = @intCast(@min(@divFloor(ns, std.time.ns_per_s), std.math.maxInt(isize))), .nsec = @intCast(@mod(ns, std.time.ns_per_s)) },
        };
        const rc = linux.timerfd_settime(t.fd, .{ .ABSTIME = true, .CANCEL_ON_SET = true }, &spec, null);
        if (linux.errno(rc) != .SUCCESS) {
            log.info("the wall-clock timer can't be set ({t})", .{linux.errno(rc)});
            t.at = null;
            return;
        }
        t.at = at;
    }

    /// Reads the timer without blocking: due (and disarmed), the clock
    /// set (and disarmed: `arm` again), or nothing yet.
    pub fn take(t: *Timer) Wake {
        if (builtin.os.tag != .linux or t.fd < 0 or t.at == null) return .none;
        var count: u64 = 0;
        const rc = linux.read(t.fd, std.mem.asBytes(&count), @sizeOf(u64));
        switch (linux.errno(rc)) {
            .SUCCESS => {
                t.at = null;
                return .due;
            },
            .CANCELED => {
                t.at = null;
                return .clock_changed;
            },
            else => return .none, // EAGAIN: not yet
        }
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
    t.arm(nowNs() + std.time.ns_per_s * 3600);
    try testing.expect(t.fd >= 0);
    try testing.expectEqual(.none, t.take());
    t.arm(nowNs() - std.time.ns_per_s);
    var p = [_]linux.pollfd{.{ .fd = t.fd, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, linux.poll(&p, 1, 1000));
    try testing.expectEqual(.due, t.take());
    try testing.expectEqual(null, t.at);
    try testing.expectEqual(.none, t.take()); // once
    // Re-armed for a time gone, then disarmed before it's read: nothing.
    t.arm(1);
    t.arm(null);
    try testing.expectEqual(.none, t.take());
}
