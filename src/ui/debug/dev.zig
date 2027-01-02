// SPDX-License-Identifier: MIT

//! `zui dev` (#1149): a development loop. It builds (`zig build`, or the
//! step `--step` names), starts the app with `ZUI_DEBUG=dev`, and looks
//! at the project's files twice a second. When one changes it builds
//! again: a build that works restarts the app, which writes its dev
//! state first (`dev_quit`: the focus and scroll offsets, in
//! `.zui/dev.state`; what it keeps itself, `Persisted` and `WindowState`,
//! as on any close) and reads it back as it starts; a build that fails
//! leaves the running app as it is, its errors on the terminal and over
//! the app (`dev_error`) until a build works. It ends when the app ends.
//!
//! Screens and styles in ZON files still reload in place without a
//! restart (`builder.Live`, `LiveStyles`), so a change to one is built
//! (nothing to build) and not restarted for: only `.zig` files restart.
//!
//! ponytail: Linux only (a pid's exit polled with `waitpid(WNOHANG)`);
//! files looked at by their size and mtime every `poll_ms`, not
//! inotify; no `zig build --watch` (its output can't say when a build is
//! done). Library hot swap left out: std.DynLib has no Windows loader and
//! no relocations without libc.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const cli = @import("cli.zig");
const discover = @import("discover.zig");

/// How often the files are looked at.
pub const poll_ms = 500;
/// How long an app has to write its state and end before it's killed.
pub const quit_ms = 3000;
/// Files looked at, at most.
pub const max_files = 20_000;

/// Folders passed over: build outputs, caches, version control.
const skipped = [_][]const u8{ ".zig-cache", "zig-out", ".git", ".zui", "node_modules", ".scratch" };

/// The files' size and mtime hashed: what changed. `zig` says whether a
/// `.zig` file (a restart) was among them.
pub const Print = struct {
    all: u64 = 0,
    zig: u64 = 0,
};

/// The project under `dir` looked at (at most `max_files`).
pub fn fingerprint(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !Print {
    // A handle of its own each look (a walk reads through it); the
    // walker closes the folders below it as it leaves them.
    var own = try dir.openDir(io, ".", .{ .iterate = true });
    defer own.close(io);
    var walker = try own.walkSelectively(gpa);
    defer walker.deinit();
    var all: std.hash.Wyhash = .init(0);
    var zig: std.hash.Wyhash = .init(0);
    var files: usize = 0;
    while (try walker.next(io)) |e| {
        switch (e.kind) {
            .directory => {
                for (skipped) |s| {
                    if (std.mem.eql(u8, e.basename, s)) break;
                } else try walker.enter(io, e);
            },
            .file => {
                files += 1;
                if (files > max_files) continue; // walked on, so every folder is left (closed)
                const st = e.dir.statFile(io, e.basename, .{}) catch continue;
                const h: [3]u64 = .{ std.hash.Wyhash.hash(0, e.path), st.size, @truncate(@as(u128, @bitCast(@as(i128, st.mtime.nanoseconds)))) };
                all.update(std.mem.asBytes(&h));
                if (std.mem.endsWith(u8, e.basename, ".zig")) zig.update(std.mem.asBytes(&h));
            },
            else => {},
        }
    }
    return .{ .all = all.final(), .zig = zig.final() };
}

const usage =
    \\usage: zui dev [--step name] <app> [args...]
    \\  builds (zig build, or the step), starts <app> with ZUI_DEBUG=dev,
    \\  and on each change builds again: restarted with its state when the
    \\  build works, the errors shown when it doesn't. Ends with the app.
    \\
;

/// `zui dev`'s loop; the exit code.
pub fn run(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) u8 {
    return runOr(gpa, io, env, args, out, err) catch |e| {
        err.print("zui dev: {t}\n", .{e}) catch {};
        err.flush() catch {};
        return 1;
    };
}

fn runOr(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    if (builtin.os.tag != .linux) {
        try err.writeAll("zui dev: Linux only for now\n");
        try err.flush();
        return 2;
    }
    var step: []const u8 = "install";
    var rest = args;
    if (rest.len >= 2 and std.mem.eql(u8, rest[0], "--step")) {
        step = rest[1];
        rest = rest[2..];
    }
    if (rest.len == 0 or std.mem.startsWith(u8, rest[0], "-")) {
        try err.writeAll(usage);
        try err.flush();
        return 2;
    }
    const runtime = discover.runtimeDir(env) orelse {
        try err.writeAll("zui dev: " ++ discover.runtime_var ++ " isn't set: the app's debug server has nowhere to listen\n");
        try err.flush();
        return 2;
    };
    var app_env = try env.clone(gpa);
    defer app_env.deinit();
    try app_env.put("ZUI_DEBUG", "dev");

    const cwd = std.Io.Dir.cwd();
    var seen = try fingerprint(gpa, io, cwd);
    while (!try build(gpa, io, step, err)) {
        try out.writeAll("zui dev: waiting for a change\n");
        try out.flush();
        seen = try waitChange(gpa, io, cwd, seen);
    }
    var pid = try start(io, rest, &app_env, out);
    // Whatever ends `zui dev` (an error too), the app it started goes.
    var running: ?linux.pid_t = pid;
    defer if (running) |p| reap(p);
    var real: cli.Real = .{ .io = io, .gpa = gpa };
    // A failed build's errors shown over the app: cleared by the next
    // build that works, restart or not.
    var error_shown = false;
    while (true) {
        io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
        if (exited(pid)) |code| {
            running = null;
            try out.print("zui dev: the app ended ({d})\n", .{code});
            try out.flush();
            return @intCast(@min(code, 255));
        }
        const now = fingerprint(gpa, io, cwd) catch continue;
        if (now.all == seen.all) continue;
        seen = now;
        // Built again for any change (a screen or style may be compiled
        // in); restarted only when the app's program changed (one that
        // reloads its files itself keeps running).
        const before = stampOf(io, rest[0]);
        try out.writeAll("zui dev: building\n");
        try out.flush();
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        const built = try buildInto(gpa, io, step, err, &text.writer);
        // Closed while it built: that's the end, not a restart.
        if (exited(pid)) |code| {
            running = null;
            try out.print("zui dev: the app ended ({d})\n", .{code});
            try out.flush();
            return @intCast(@min(code, 255));
        }
        if (!built) {
            if (tell(gpa, &real, runtime, pid, "dev_error", text.written())) error_shown = true else try err.writeAll(not_debug);
            continue;
        }
        if (error_shown) {
            if (tell(gpa, &real, runtime, pid, "dev_error", "")) error_shown = false;
        }
        if (before != null and std.meta.eql(before, stampOf(io, rest[0]))) continue;
        if (!tell(gpa, &real, runtime, pid, "dev_quit", null)) try err.writeAll(not_debug);
        if (!waitExit(io, pid, quit_ms)) reap(pid);
        running = null;
        error_shown = false;
        try out.writeAll("zui dev: restarting\n");
        pid = try start(io, rest, &app_env, out);
        running = pid;
    }
}

/// The app program's size and modified time, to tell whether a build
/// changed it; null when it can't be read (a name found on `PATH`).
fn stampOf(io: std.Io, program: []const u8) ?[2]i128 {
    const st = std.Io.Dir.cwd().statFile(io, program, .{}) catch return null;
    return .{ @intCast(st.size), st.mtime.nanoseconds };
}

fn build(gpa: std.mem.Allocator, io: std.Io, step: []const u8, err: *std.Io.Writer) !bool {
    var sink: std.Io.Writer.Discarding = .init(&.{});
    return buildInto(gpa, io, step, err, &sink.writer);
}

/// `zig build <step>`; its errors to `err` and, the last
/// `Server.max_dev_error` bytes of them, `text`.
fn buildInto(gpa: std.mem.Allocator, io: std.Io, step: []const u8, err: *std.Io.Writer, text: *std.Io.Writer) !bool {
    const r = try std.process.run(gpa, io, .{ .argv = &.{ "zig", "build", step }, .stderr_limit = .limited(16 << 20), .stdout_limit = .limited(16 << 20) });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        try err.writeAll(r.stderr);
        try err.flush();
        // Cut on a character, whatever isn't UTF-8 replaced: the app
        // takes only text.
        var cut = r.stderr.len -| 4096;
        while (cut < r.stderr.len and r.stderr[cut] & 0xc0 == 0x80) cut += 1;
        var rest = r.stderr[cut..];
        while (rest.len > 0) {
            const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
            if (n == 0 or n > rest.len or !std.unicode.utf8ValidateSlice(rest[0..n])) {
                try text.writeAll("\u{FFFD}");
                rest = rest[1..];
            } else {
                try text.writeAll(rest[0..n]);
                rest = rest[n..];
            }
        }
    }
    return ok;
}

fn start(io: std.Io, argv: []const []const u8, env: *const std.process.Environ.Map, out: *std.Io.Writer) !linux.pid_t {
    const child = try std.process.spawn(io, .{ .argv = argv, .environ_map = env });
    const pid = child.id.?;
    errdefer reap(pid);
    try out.print("zui dev: started {s} ({d})\n", .{ argv[0], pid });
    try out.flush();
    return pid;
}

/// The app's exit code once it ended (reaped), else null.
fn exited(pid: linux.pid_t) ?u32 {
    var raw: i32 = 0;
    const r = linux.waitpid(pid, &raw, linux.W.NOHANG);
    const status: u32 = @bitCast(raw);
    const e = linux.errno(r);
    if (e == .CHILD) return 0; // reaped already
    if (e != .SUCCESS or r == 0) return null;
    return if (linux.W.IFEXITED(status)) linux.W.EXITSTATUS(status) else 128 + @as(u32, @backingInt(linux.W.TERMSIG(status)));
}

/// The app killed and reaped: waited for without a limit, as SIGKILL
/// can't be caught (a process stuck in the kernel still ends), so none
/// outlives `zui dev` as a zombie.
fn reap(pid: linux.pid_t) void {
    _ = linux.kill(pid, linux.SIG.KILL);
    var raw: i32 = 0;
    while (true) {
        const r = linux.waitpid(pid, &raw, 0);
        if (linux.errno(r) != .INTR) break;
    }
}

fn waitExit(io: std.Io, pid: linux.pid_t, ms: i64) bool {
    var left = ms;
    while (left > 0) : (left -= 50) {
        if (exited(pid) != null) return true;
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return exited(pid) != null;
}

fn waitChange(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, seen: Print) !Print {
    while (true) {
        io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
        const now = try fingerprint(gpa, io, dir);
        if (now.all != seen.all) return now;
    }
}

/// Sends `method` to the app `pid` (found among the debug sockets); a
/// failure only logged: the loop goes on.
/// `method` told to the app `pid`'s debug server; whether it took it
/// (a release build's server is read-only, or not there at all).
fn tell(gpa: std.mem.Allocator, real: *cli.Real, runtime: []const u8, pid: linux.pid_t, method: []const u8, text: ?[]const u8) bool {
    var found: [discover.max_found]discover.Found = undefined;
    const got = discover.listing(runtime, &found);
    const app = for (found[0..got.len]) |*f| {
        if (f.pid == pid) break f;
    } else return false;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var params: std.Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &params.writer };
    js.write(.{ .text = text orelse "" }) catch return false;
    const reply = real.call(arena, app.path(), method, params.written(), 2000) catch return false;
    return reply == .result;
}

/// How `zui dev` tells the app isn't one it can reach.
const not_debug = "zui dev: the app didn't take it: run a Debug build (its debug server writable)\n";

const testing = std.testing;

test "#1149: the fingerprint moves with a .zig file's change, a .zon's apart; build outputs passed over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "screen.zon", .data = "a" });
    try tmp.dir.createDirPath(io, "zig-out/bin");
    const a = try fingerprint(testing.allocator, io, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-out/bin/app", .data = "built" });
    try testing.expectEqual(a.all, (try fingerprint(testing.allocator, io, tmp.dir)).all);
    try tmp.dir.writeFile(io, .{ .sub_path = "screen.zon", .data = "bb" });
    const b = try fingerprint(testing.allocator, io, tmp.dir);
    try testing.expect(b.all != a.all);
    try testing.expectEqual(a.zig, b.zig);
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "bbb" });
    const c = try fingerprint(testing.allocator, io, tmp.dir);
    try testing.expect(c.zig != b.zig);
}
