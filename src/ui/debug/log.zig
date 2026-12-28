// SPDX-License-Identifier: MIT

//! The app's log lines, kept for debug clients (#942), as `adb logcat`
//! keeps Android's: a ring of the last lines, bounded by bytes, that the
//! debug server (`Server.zig`) sends to a client asking for `logs` and
//! streams on as more come.
//!
//! An app routes its `std.log` through it with zui's log function:
//!
//!     pub const std_options: std.Options = .{ .logFn = zui.debug.logFn };
//!
//! which keeps each line here and then writes it where std's default
//! does (stderr). An app with a `logFn` of its own calls `record` from
//! it. Lines come from any thread: each is copied into the ring under a
//! short spin lock, nothing allocated, no I/O but one eventfd write when
//! a follower waits (`attach`): the frame loop wakes and streams it.
//!
//! A line is cut at `max_text` bytes on a character boundary; bytes that
//! aren't UTF-8 become U+FFFD, so every line is valid JSON text.
//! Spec: std.log (`std.Options.logFn`); eventfd(2).
// ponytail: one wake fd a ring (one debug server); times from
// CLOCK_REALTIME on Linux only (0 elsewhere). The lock spins (a yield
// every 128 tries) and a backlog copies the whole ring under it: a
// futex if threads wait on it; a line logged from a signal handler
// while its thread holds the lock deadlocks.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const Level = std.log.Level;

/// Longest line kept, in bytes.
pub const max_text = 1024;
/// Longest scope name kept.
pub const max_scope = 32;
/// The ring's size: a few thousand lines.
pub const ring_bytes = 256 << 10;

/// seq (8), time (8), level (1), scope length (1), text length (2).
const header = 20;
/// The largest record.
pub const max_record = header + max_scope + max_text;

/// One line, its scope and text borrowed from where it was read.
pub const Record = struct {
    /// Numbered from 0 as kept, never reused.
    seq: u64,
    /// Milliseconds since 1970 (CLOCK_REALTIME), 0 off Linux.
    time_ms: i64,
    level: Level,
    scope: []const u8,
    text: []const u8,
};

/// A ring of records in a caller's buffer, oldest dropped for room.
pub const Ring = struct {
    buf: []u8,
    lock: std.atomic.Value(bool) = .init(false),
    /// The oldest record's offset, the bytes held, the oldest's seq and
    /// the next seq to give (all under `lock`).
    head: usize = 0,
    used: usize = 0,
    first: u64 = 0,
    next_seq: u64 = 0,
    /// The eventfd written when a line comes while `followers` > 0 and
    /// none is owed (`signalled`); -1 none (under `lock`).
    wake_fd: linux.fd_t = -1,
    followers: u32 = 0,
    signalled: bool = false,

    pub fn init(buf: []u8) Ring {
        std.debug.assert(buf.len >= max_record);
        return .{ .buf = buf };
    }

    fn acquire(r: *Ring) void {
        var spins: u32 = 0;
        while (r.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            spins += 1;
            // The holder may be off the CPU (a backlog copies the ring).
            if (spins % 128 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }

    fn release(r: *Ring) void {
        r.lock.store(false, .release);
    }

    /// Keeps a line: `text` is cleaned (U+FFFD for bad bytes) and cut at
    /// `max_text`, `scope` cut at `max_scope`. Any thread.
    pub fn push(r: *Ring, level: Level, scope: []const u8, text: []const u8) void {
        var clean: [max_text]u8 = undefined;
        const t = sanitize(&clean, text);
        var scope_clean: [max_scope]u8 = undefined;
        const sc = sanitize(&scope_clean, scope);
        const time = nowMs();
        r.acquire();
        defer r.release();
        const need = header + sc.len + t.len;
        while (r.buf.len - r.used < need) r.dropOldest();
        var h: [header]u8 = undefined;
        std.mem.writeInt(u64, h[0..8], r.next_seq, .little);
        std.mem.writeInt(i64, h[8..16], time, .little);
        h[16] = @backingInt(level);
        h[17] = @intCast(sc.len);
        std.mem.writeInt(u16, h[18..20], @intCast(t.len), .little);
        var at = (r.head + r.used) % r.buf.len;
        at = r.put(at, &h);
        at = r.put(at, sc);
        _ = r.put(at, t);
        r.used += need;
        r.next_seq += 1;
        if (r.followers > 0 and r.wake_fd >= 0 and !r.signalled) {
            r.signalled = true;
            if (builtin.os.tag == .linux) {
                const one: u64 = 1;
                _ = linux.write(r.wake_fd, std.mem.asBytes(&one), 8);
            }
        }
    }

    fn put(r: *Ring, at: usize, bytes: []const u8) usize {
        const first_part = @min(bytes.len, r.buf.len - at);
        @memcpy(r.buf[at..][0..first_part], bytes[0..first_part]);
        @memcpy(r.buf[0 .. bytes.len - first_part], bytes[first_part..]);
        return (at + bytes.len) % r.buf.len;
    }

    fn get(r: *const Ring, at: usize, out: []u8) void {
        const first_part = @min(out.len, r.buf.len - at);
        @memcpy(out[0..first_part], r.buf[at..][0..first_part]);
        @memcpy(out[first_part..], r.buf[0 .. out.len - first_part]);
    }

    fn lengthAt(r: *const Ring, at: usize) usize {
        var h: [header]u8 = undefined;
        r.get(at, &h);
        return header + h[17] + std.mem.readInt(u16, h[18..20], .little);
    }

    fn dropOldest(r: *Ring) void {
        const len = r.lengthAt(r.head);
        r.head = (r.head + len) % r.buf.len;
        r.used -= len;
        r.first += 1;
    }

    /// The seq the next line will have.
    pub fn end(r: *Ring) u64 {
        r.acquire();
        defer r.release();
        return r.next_seq;
    }

    /// Copies whole records from `from` on into `out` (at least
    /// `max_record` long to be sure of one), as many as fit. Records
    /// before the oldest kept are gone: `Read.dropped` counts them.
    pub fn read(r: *Ring, from: Cursor, out: []u8) Read {
        r.acquire();
        defer r.release();
        // A cursor's record keeps its offset while it is kept; one let go
        // starts at the oldest.
        const gone = from.seq < r.first;
        var res: Read = .{
            .bytes = out[0..0],
            .dropped = if (gone) r.first - from.seq else 0,
            .next = if (gone) .{ .seq = r.first, .at = r.head } else from,
        };
        var n: usize = 0;
        while (res.next.seq < r.next_seq) {
            const len = r.lengthAt(res.next.at);
            if (n + len > out.len) break;
            r.get(res.next.at, out[n..][0..len]);
            n += len;
            res.next = .{ .seq = res.next.seq + 1, .at = (res.next.at + len) % r.buf.len };
        }
        res.bytes = out[0..n];
        return res;
    }

    /// Wakes `fd` (an eventfd) when lines come while followers wait;
    /// -1 stops it.
    pub fn attach(r: *Ring, fd: linux.fd_t) void {
        r.acquire();
        defer r.release();
        r.wake_fd = fd;
        r.signalled = false;
    }

    /// One more follower (`delta` 1) or one fewer (-1).
    pub fn follow(r: *Ring, delta: i2) void {
        r.acquire();
        defer r.release();
        if (delta > 0) r.followers += 1 else r.followers -|= 1;
    }

    /// The wake was heard: `fd` drained and, with `rearm`, the next line
    /// writes it again.
    /// Both under the lock, so a line coming between them can't leave
    /// the flag set with the eventfd empty (no wake again).
    pub fn heard(r: *Ring, fd: linux.fd_t, rearm: bool) void {
        r.acquire();
        defer r.release();
        if (builtin.os.tag == .linux and fd >= 0) {
            var n: u64 = 0;
            _ = linux.read(fd, std.mem.asBytes(&n), 8); // nonblocking
        }
        if (rearm and fd == r.wake_fd) r.signalled = false;
    }

    /// Stops waking `fd`, unless another took its place.
    pub fn detach(r: *Ring, fd: linux.fd_t) void {
        r.acquire();
        defer r.release();
        if (r.wake_fd != fd) return;
        r.wake_fd = -1;
        r.signalled = false;
    }
};

/// Where a reader is: a seq and the offset its record has (or will
/// have) in the ring. Start at `.{}`; then `Read.next`.
pub const Cursor = struct {
    seq: u64 = 0,
    at: usize = 0,
};

/// What `Ring.read` copied.
pub const Read = struct {
    /// Whole records, read by `next`.
    bytes: []const u8,
    /// Lines gone before they were read.
    dropped: u64,
    /// Where the next read starts: the seq after the last copied.
    next: Cursor,

    /// The next record in `bytes`, or null.
    pub fn record(rd: *Read) ?Record {
        if (rd.bytes.len < header) return null;
        const b = rd.bytes;
        const sl = b[17];
        const tl = std.mem.readInt(u16, b[18..20], .little);
        const rec: Record = .{
            .seq = std.mem.readInt(u64, b[0..8], .little),
            .time_ms = std.mem.readInt(i64, b[8..16], .little),
            .level = @fromBackingInt(@intCast(b[16])),
            .scope = b[header..][0..sl],
            .text = b[header + sl ..][0..tl],
        };
        rd.bytes = b[header + sl + tl ..];
        return rec;
    }
};

/// `text` into `out` as valid UTF-8: bad bytes as U+FFFD, cut on a
/// character at `out.len`.
pub fn sanitize(out: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const ok = len > 0 and i + len <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..len]);
        const ch: []const u8 = if (ok) text[i..][0..len] else "\u{FFFD}";
        if (n + ch.len > out.len) break;
        @memcpy(out[n..][0..ch.len], ch);
        n += ch.len;
        i += if (ok) len else 1;
    }
    return out[0..n];
}

pub fn nowMs() i64 {
    if (builtin.os.tag != .linux) return 0;
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &ts)) != .SUCCESS) return 0;
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

var ring_buf: [ring_bytes]u8 = undefined;
/// The process's ring: `logFn` and `record` keep lines in it, the debug
/// server reads it.
pub var ring: Ring = .{ .buf = &ring_buf };

/// Keeps a formatted line in `ring` (an app's own `logFn` calls this).
pub fn record(comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    recordIn(&ring, level, scope, format, args);
}

/// `record` into another ring (tests).
pub fn recordIn(r: *Ring, comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    var buf: [max_text]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print(format, args) catch {}; // past max_text: what fit
    r.push(level, @tagName(scope), w.buffered());
}

/// A `std.Options.logFn`: the line kept in `ring`, then written as std's
/// default writes it. It gets only what `std.Options.log_level` and
/// `log_scope_levels` let through: std.log drops the rest before calling
/// it (debug lines in release builds, unless the app sets the level).
pub const logFn = Then(std.log.defaultLog).log;

/// A log function keeping each line in `ring`, then calling `next`.
fn Then(comptime next: anytype) type {
    return struct {
        fn log(comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
            record(level, scope, format, args);
            next(level, scope, format, args);
        }
    };
}

const testing = std.testing;

test "the ring keeps the newest lines and counts those dropped" {
    var buf: [max_record * 3]u8 = undefined;
    var r = Ring.init(&buf);
    var line: [400]u8 = @splat('a');
    for (0..10) |i| {
        line[0] = '0' + @as(u8, @intCast(i));
        r.push(.info, "core", &line);
    }
    var out: [max_record * 4]u8 = undefined;
    var rd = r.read(.{}, &out);
    try testing.expect(rd.dropped > 0);
    var seen: usize = 0;
    var last: u64 = 0;
    while (rd.record()) |rec| : (seen += 1) {
        try testing.expectEqualStrings("core", rec.scope);
        try testing.expectEqual(rec.seq, rec.text[0] - '0');
        last = rec.seq;
    }
    try testing.expectEqual(9, last);
    try testing.expectEqual(10, rd.dropped + seen);
    try testing.expectEqual(10, rd.next.seq);
    // From the end: nothing, nothing dropped.
    rd = r.read(rd.next, &out);
    try testing.expectEqual(null, rd.record());
    try testing.expectEqual(0, rd.dropped);
}

test "a short out buffer takes whole records only" {
    var buf: [4096]u8 = undefined;
    var r = Ring.init(&buf);
    r.push(.warn, "x11", "one");
    r.push(.err, "x11", "two");
    var out: [header + 3 + 3 + 1]u8 = undefined;
    var rd = r.read(.{}, &out);
    try testing.expectEqualStrings("one", rd.record().?.text);
    try testing.expectEqual(null, rd.record());
    try testing.expectEqual(1, rd.next.seq);
    rd = r.read(rd.next, &out);
    const two = rd.record().?;
    try testing.expectEqualStrings("two", two.text);
    try testing.expectEqual(.err, two.level);
}

test "lines are cut at max_text on a character, bad bytes made U+FFFD" {
    var buf: [8192]u8 = undefined;
    var r = Ring.init(&buf);
    var long: [max_text + 10]u8 = @splat('a');
    long[max_text - 1] = 0xc3; // é split by the cut
    long[max_text] = 0xa9;
    r.push(.info, "core", &long);
    r.push(.info, "a-scope-longer-than-thirty-two-bytes-yes", "ok\xffhi\xc3");
    var out: [8192]u8 = undefined;
    var rd = r.read(.{}, &out);
    const a = rd.record().?;
    try testing.expectEqual(max_text - 1, a.text.len);
    const b = rd.record().?;
    try testing.expectEqualStrings("ok\u{FFFD}hi\u{FFFD}", b.text);
    try testing.expectEqual(max_scope, b.scope.len);
    try testing.expect(std.unicode.utf8ValidateSlice(a.text));
}

test "recordIn formats; a line past max_text keeps what fit" {
    var buf: [8192]u8 = undefined;
    var r = Ring.init(&buf);
    recordIn(&r, .debug, .wayland, "hello {d}", .{42});
    const xs: [1000]u8 = @splat('x');
    const ys: [100]u8 = @splat('y');
    recordIn(&r, .debug, .wayland, "{s}{s}", .{ &xs, &ys });
    var out: [8192]u8 = undefined;
    var rd = r.read(.{}, &out);
    const a = rd.record().?;
    try testing.expectEqualStrings("hello 42", a.text);
    try testing.expectEqualStrings("wayland", a.scope);
    try testing.expectEqual(.debug, a.level);
    if (builtin.os.tag == .linux) try testing.expect(a.time_ms > 1_600_000_000_000);
    try testing.expectEqual(max_text, rd.record().?.text.len);
}

test "lines from 8 threads land whole, each thread's in order" {
    var buf: [ring_bytes]u8 = undefined;
    var r = Ring.init(&buf);
    const per = 1000;
    const T = struct {
        fn run(ring_: *Ring, t: u8) void {
            for (0..per) |i| {
                var line: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&line, "{c} {d:0>6}", .{ 'a' + t, i }) catch unreachable;
                ring_.push(.info, "core", text);
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, T.run, .{ &r, @as(u8, @intCast(i)) });
    for (threads) |t| t.join();
    const out = try testing.allocator.alloc(u8, ring_bytes);
    defer testing.allocator.free(out);
    var rd = r.read(.{}, out);
    var next: [8]usize = @splat(0);
    var count: usize = 0;
    while (rd.record()) |rec| : (count += 1) {
        try testing.expectEqual(8, rec.text.len);
        const t = rec.text[0] - 'a';
        const i = try std.fmt.parseInt(usize, rec.text[2..], 10);
        try testing.expect(i >= next[t]);
        next[t] = i + 1;
    }
    try testing.expectEqual(8 * per, count + rd.dropped);
    try testing.expectEqual(0, rd.dropped); // 8000 short lines fit 256 KiB
}

fn readable(fd: linux.fd_t) bool {
    var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&pfd, 1, 0) == 1;
}

test "#942: heard drains the wake with the flag, so a line between the two still wakes; not rearmed, none does" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buf: [4096]u8 = undefined;
    var r = Ring.init(&buf);
    const fd: linux.fd_t = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
    defer _ = linux.close(fd);
    r.attach(fd);
    r.follow(1);
    r.push(.info, "core", "one");
    try testing.expect(readable(fd));
    r.heard(fd, true);
    try testing.expect(!readable(fd)); // drained under the lock, with the flag
    r.push(.info, "core", "two");
    try testing.expect(readable(fd));
    // Followers without room: drained, not armed again.
    r.heard(fd, false);
    try testing.expect(!readable(fd));
    r.push(.info, "core", "three");
    try testing.expect(!readable(fd));
    r.heard(fd, true);
    r.push(.info, "core", "four");
    try testing.expect(readable(fd));
}

test "#942: a read from a cursor starts at its offset, not walking from the oldest" {
    var buf: [4096]u8 = undefined;
    var r = Ring.init(&buf);
    r.push(.info, "x11", "one");
    r.push(.info, "x11", "two");
    r.push(.info, "x11", "six");
    var out: [header + 3 + 3]u8 = undefined;
    var rd = r.read(.{}, &out);
    try testing.expectEqualStrings("one", rd.record().?.text);
    // The first record's length now says it covers the second too: a
    // walk from the oldest would land on "six".
    std.mem.writeInt(u16, buf[18..20], 3 + header + 3 + 3, .little);
    var more: [4096]u8 = undefined;
    rd = r.read(rd.next, &more);
    try testing.expectEqualStrings("two", rd.record().?.text);
    try testing.expectEqualStrings("six", rd.record().?.text);
    try testing.expectEqual(3, rd.next.seq);
}

test "#942: detach leaves another's wake attached" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buf: [4096]u8 = undefined;
    var r = Ring.init(&buf);
    const a: linux.fd_t = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
    defer _ = linux.close(a);
    const b: linux.fd_t = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
    defer _ = linux.close(b);
    r.follow(1);
    r.attach(a);
    r.attach(b);
    r.detach(a);
    r.push(.info, "core", "for b");
    try testing.expect(readable(b));
    r.detach(b);
    r.heard(b, true);
    r.push(.info, "core", "for nobody");
    try testing.expect(!readable(b));
}

var sink_calls: usize = 0;
fn sink(comptime _: Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {
    sink_calls += 1;
}

test "#942: logFn keeps the line in the process's ring, then writes it on" {
    Then(sink).log(.info, .debug_log_test, "kept {d}", .{7});
    try testing.expectEqual(1, sink_calls);
    const out = try testing.allocator.alloc(u8, ring_bytes);
    defer testing.allocator.free(out);
    var rd = ring.read(.{}, out);
    var last: ?Record = null;
    while (rd.record()) |rec| last = rec;
    try testing.expectEqualStrings("debug_log_test", last.?.scope);
    try testing.expectEqualStrings("kept 7", last.?.text);
    try testing.expectEqual(.info, last.?.level);
}
