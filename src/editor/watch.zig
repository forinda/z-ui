// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Watching a settings file (config.json, keymap.json) for changes: a
//! thread looks at its modification time every `interval_ms` and, when
//! it moved (or the file came or went), raises a flag and calls `done`
//! (`Ui.wake`); the frame loop `take`s the flag and reloads. The
//! directory must be there when the watch starts.
// ponytail: polling, not inotify: a stat a second costs nothing, and
// works on every system and file system; inotify (or kqueue) when
// several files, or quicker reloads, need it.

const std = @import("std");
const Io = std.Io;

pub const Done = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque) void,
};

pub const Watch = struct {
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    interval_ms: i64,
    done: ?Done,
    /// The modification time last seen; null: no file.
    seen: ?Io.Timestamp,
    changed: std.atomic.Value(bool) = .init(false),
    quit: Io.Event = .unset,
    thread: std.Thread = undefined,

    /// Watches `name` in `dir` (both outlive the watch) on a thread.
    pub fn start(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, interval_ms: i64, done: ?Done) (error{OutOfMemory} || std.Thread.SpawnError)!*Watch {
        const w = try gpa.create(Watch);
        errdefer gpa.destroy(w);
        w.* = .{ .io = io, .dir = dir, .name = name, .interval_ms = interval_ms, .done = done, .seen = mtime(io, dir, name) };
        w.thread = try std.Thread.spawn(.{}, run, .{w});
        return w;
    }

    /// Stops the thread (at once, not after the interval) and frees `w`.
    pub fn stop(w: *Watch, gpa: std.mem.Allocator) void {
        w.quit.set(w.io);
        w.thread.join();
        gpa.destroy(w);
    }

    /// Whether the file changed since the last `take`.
    pub fn take(w: *Watch) bool {
        return w.changed.swap(false, .acq_rel);
    }

    fn run(w: *Watch) void {
        while (true) {
            w.quit.waitTimeout(w.io, .{ .duration = .{ .raw = .fromMilliseconds(w.interval_ms), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => return,
            };
            if (w.quit.isSet()) return;
            const now = mtime(w.io, w.dir, w.name);
            const same = if (now != null and w.seen != null) now.?.nanoseconds == w.seen.?.nanoseconds else now == null and w.seen == null;
            if (same) continue;
            w.seen = now;
            w.changed.store(true, .release);
            if (w.done) |d| d.call(d.ctx);
        }
    }
};

/// `name`'s modification time; null when it can't be read.
fn mtime(io: Io, dir: Io.Dir, name: []const u8) ?Io.Timestamp {
    const st = dir.statFile(io, name, .{}) catch return null;
    return st.mtime;
}

const testing = std.testing;

test "a change to the file raises the flag and calls done; stop is quick" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{}" });
    const Count = struct {
        n: std.atomic.Value(u32) = .init(0),
        fn call(ctx: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            _ = c.n.fetchAdd(1, .monotonic);
        }
    };
    var count: Count = .{};
    const w = try Watch.start(testing.allocator, testing.io, tmp.dir, "config.json", 5, .{ .ctx = &count, .call = Count.call });
    defer w.stop(testing.allocator);
    try testing.expect(!w.take());
    // A new modification time (set, as file systems' clocks can be coarse).
    var f = try tmp.dir.openFile(testing.io, "config.json", .{ .mode = .read_write });
    try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    f.close(testing.io);
    var tries: usize = 0;
    while (!w.take()) : (tries += 1) {
        if (tries > 400) return error.NoChangeSeen;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(count.n.load(.monotonic) >= 1);
    // Deleted: a change too.
    try tmp.dir.deleteFile(testing.io, "config.json");
    tries = 0;
    while (!w.take()) : (tries += 1) {
        if (tries > 400) return error.NoChangeSeen;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    // A long interval doesn't hold up stop.
    const slow = try Watch.start(testing.allocator, testing.io, tmp.dir, "config.json", 60_000, null);
    const t0: Io.Timestamp = .now(testing.io, .awake);
    slow.stop(testing.allocator);
    try testing.expect(t0.durationTo(.now(testing.io, .awake)).toNanoseconds() < std.time.ns_per_s);
}
