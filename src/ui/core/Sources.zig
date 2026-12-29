// SPDX-License-Identifier: MIT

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
//! Child processes (`spawn`): pipes to their stdin, stdout and stderr,
//! nonblocking, stdout and stderr watched like the app's fds; the end
//! of each found through a pidfd that wakes the loop and reaped with
//! wait4(2) and WNOHANG, so the frame thread never waits; heard once in
//! `Frame.exits`. `write` to a child never raises SIGPIPE; `kill` (and
//! `deinit`) kill and reap what still runs and close its pipes.
//!
//! On Windows (#1064) a child is started by `CreateProcessW` in a job
//! object of its own, so `kill` ends all it started; its stdout and
//! stderr are read by overlapped reads into buffers of zui's (`read`),
//! signalling one event; the window waits on it, the process handles
//! and the app's own handles (`watchFd`: an event, a waitable handle)
//! beside its messages (`armedHandles`). platform/win32/child.zig.
//!
//! Posts are fixed-size (`Post`: a kind and a 64-bit value: a count,
//! an index, a pointer to the worker's own result) in a fixed queue, so
//! a worker thread never allocates; `Ui.post` adds one and wakes the
//! loop (core/wake.zig).
//!
//! Spec: https://man7.org/linux/man-pages/man2/poll.2.html,
//! https://man7.org/linux/man-pages/man2/pidfd_open.2.html,
//! https://man7.org/linux/man-pages/man2/wait4.2.html
// ponytail: macOS has no fds or children yet (`Unsupported`) until the
// Cocoa backend waits on its own (E9).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const files = @import("../platform/wayland/files.zig");
const windows = builtin.os.tag == .windows;
const win = if (windows) @import("../platform/win32/child.zig") else struct {};

/// What `watchFd` watches and `Frame.fds` names: an fd on Linux, a
/// waitable handle on Windows (#1064).
pub const Handle = if (windows) *anyopaque else i32;
/// One of a child's pipes (`Pipes`): an fd or -1 on Linux, a handle or
/// null on Windows.
pub const Pipe = if (windows) ?*anyopaque else i32;
/// No pipe.
pub const no_pipe: Pipe = if (windows) null else -1;
const log = std.log.scoped(.core);

const Sources = @This();

gpa: std.mem.Allocator,
timers: std.ArrayList(Entry) = .empty,
/// The id the next timer gets.
next_id: u32 = 1,
watches: std.ArrayList(Watch) = .empty,
/// Child processes (`spawn`), until `kill`ed.
procs: std.ArrayList(Proc) = .empty,
/// The id the next process gets.
next_process: u32 = 1,
/// The frame clock as of the last `tick` (`Ui.clock_ms`): timers are
/// due from here.
now_ms: i64 = 0,
/// Whether `start` has run.
started: bool = false,
/// Windows: the event every child's pipe read signals (manual reset),
/// made with the first child.
pipe_event: if (windows) ?*anyopaque else void = if (windows) null else {},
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
/// At most this many child processes at once (`TooManyProcesses`).
pub const max_processes = 16;
/// The most fds `armed` gives: the app's watches, and each process's
/// exit (a pidfd) and its three pipes.
pub const max_polled = max_fds + 4 * max_processes;
/// The most handles `armedHandles` gives (Windows): the app's watches,
/// each process's, and the one event every pipe read shares, within
/// what `MsgWaitForMultipleObjectsEx` takes beside the window's own.
pub const max_handles = max_fds + max_processes + 1;

/// A child process (`spawn`), as `Frame.exits` names it.
pub const Process = enum(u32) { _ };

/// What a child's standard stream is: a pipe to the app, the app's own
/// (inherited), or nothing (/dev/null).
pub const Stdio = enum { pipe, inherit, ignore };

/// How `spawn` starts a child.
pub const SpawnOptions = struct {
    stdin: Stdio = .pipe,
    stdout: Stdio = .pipe,
    stderr: Stdio = .inherit,
    /// #931: the child's environment; null, the app's. Either way
    /// without `DESKTOP_STARTUP_ID`: a launcher's startup notification
    /// is the app's alone (the spec: a launchee unsets it), so a child
    /// that opens a window never ends or takes it over. The app's
    /// without `ZUI_DEBUG` too (review of #944: a zui child would start
    /// a debug server of its own); a given one keeps it. Null where the
    /// app's can't be read (no /proc, past 1 MiB): `SpawnFailed`.
    environ: ?*const std.process.Environ.Map = null,
    /// #1036: where the child starts: the app's own directory, a path
    /// or a directory the app opened. A program named with a `/` but
    /// relative is found from there, as `exec` will.
    cwd: std.process.Child.Cwd = .inherit,
    /// #1036: the child leads a process group of its own, so `kill`
    /// ends what it started too (a build's compilers), while the child
    /// itself hasn't been reaped: once its exit is heard (`Frame.exits`)
    /// its pid may name another process, and what it left running in
    /// the group stays.
    process_group: bool = false,
};

/// A child's pipes, the app's ends (nonblocking; `no_pipe` where not a
/// pipe). stdout and stderr are watched readable, heard in `Frame.fds`
/// without counting against `max_fds`; they're closed by `kill`. On
/// Windows they're read through `read` (zui reads them, overlapped).
pub const Pipes = struct { stdin: Pipe = no_pipe, stdout: Pipe = no_pipe, stderr: Pipe = no_pipe };

/// A child's output stream, for `read`.
pub const Stream = enum { stdout, stderr };

/// Why `read` failed.
pub const ReadError = error{
    /// Nothing to read now: read again once it's heard readable.
    WouldBlock,
    /// Not a running process with that stream piped.
    NoPipe,
    /// Another failure of read(2).
    ReadFailed,
};

/// How a child ended.
pub const Status = union(enum) {
    /// It exited with this code.
    exited: u8,
    /// A signal ended it (its number). On Windows an exit code past 255
    /// (an NTSTATUS such as 0xC0000005, a crash).
    signal: u32,
};

/// A child that ended, as a frame hears it (`Frame.exits`), once.
pub const Exit = struct { process: Process, status: Status };

/// Why `spawn` failed.
pub const SpawnError = error{
    OutOfMemory,
    /// `max_processes` are running or not yet `kill`ed.
    TooManyProcesses,
    /// The program couldn't be started (not found, not executable...).
    SpawnFailed,
    /// No child processes on this platform yet (Linux and Windows).
    Unsupported,
};

/// Why `write` failed.
pub const WriteError = error{
    /// The child closed its stdin or ended.
    BrokenPipe,
    /// The pipe is full: watch its fd writable, write again then.
    WouldBlock,
    /// Not a running process with a stdin pipe.
    NoPipe,
    /// Another failure of write(2).
    WriteFailed,
};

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

/// A watched fd (Windows: handle) that was ready, as a frame hears it.
pub const Fd = struct { fd: Handle, ready: Ready };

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
    /// No fd watching on this platform (Linux and Windows have it).
    Unsupported,
};

/// What a frame hears (`take`), in the frame's arena.
pub const Heard = struct {
    exits: []const Exit = &.{},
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

/// A child process.
const Proc = struct {
    id: Process,
    pid: i32,
    /// Readable once it ends: wakes the loop (pidfd_open(2)).
    pidfd: i32,
    pipes: Pipes,
    /// Set once reaped.
    status: ?Status = null,
    /// Its exit handed to a frame.
    heard: bool = false,
    /// `kill`ed: gone for the app, kept only until reaped.
    killed: bool = false,
    /// It leads a process group of its own (#1036): killed as a group.
    group: bool = false,
    /// Windows (#1064): its process, job and pipes.
    child: if (windows) *win.Child else void = if (windows) undefined else {},
};

const Watch = struct {
    /// A process's pipe: not counted against `max_fds`.
    owned: bool = false,
    fd: Handle,
    want: Ready,
    /// Ready and not yet heard: not polled until it is.
    ready: Ready = .{},
    /// Windows: a child's stdin (`PIPE_NOWAIT`: nothing says when a full
    /// one has room), heard writable again `stdin_retry_ms` after the
    /// last time; when that is, on the frame clock.
    stdin: bool = false,
    retry_at: i64 = 0,
};

/// Windows: how often a child's stdin watched writable is heard so,
/// as there is no telling when a full pipe has room again.
// ponytail: retried on a timer; an overlapped write would say when.
pub const stdin_retry_ms = 16;

/// No timers, fds or posts. Frees with `deinit`.
pub fn init(gpa: std.mem.Allocator) Sources {
    return .{ .gpa = gpa };
}

/// Frees the lists; leaves the fds open (they're the app's).
pub fn deinit(s: *Sources) void {
    if (builtin.os.tag == .linux) {
        // Killed, then waited for: the app is ending.
        for (s.procs.items) |x| if (!x.killed) s.kill(x.id);
        _ = s.reap(true);
        for (s.procs.items) |x| if (x.pidfd >= 0) {
            _ = linux.close(x.pidfd);
        };
    }
    if (windows) {
        // Killed, then waited for (briefly: the job ends them at once).
        for (s.procs.items) |x| {
            x.child.kill();
            _ = x.child.exitCode(5000);
            x.child.destroy(s.gpa);
        }
        if (s.pipe_event) |e| _ = @import("../platform/win32/api.zig").CloseHandle(e);
    }
    s.procs.deinit(s.gpa);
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
/// file's. On Windows (#1064) `fd` is a waitable handle (an event, a
/// process): heard `readable` once it's signalled (a manual-reset event
/// stays so: reset it before it's armed again), `want` unread; a child's
/// pipes as on Linux. Linux and Windows (`Unsupported` elsewhere).
pub fn watchFd(s: *Sources, fd: Handle, want: Ready) Error!void {
    if (builtin.os.tag != .linux and !windows) return error.Unsupported;
    if (!windows and fd < 0) return error.InvalidFd;
    // A child's pipe (`pipes`) is the process's, outside `max_fds`.
    const owned = s.isPipe(fd);
    const stdin = windows and s.isStdin(fd);
    for (s.watches.items) |*w| if (w.fd == fd) {
        w.* = .{ .fd = fd, .want = want, .owned = owned, .stdin = stdin };
        return;
    };
    var own: usize = 0;
    for (s.watches.items) |w| own += @intFromBool(!w.owned);
    if (!owned and own >= max_fds) return error.TooManyFds;
    try s.watches.append(s.gpa, .{ .fd = fd, .want = want, .owned = owned, .stdin = stdin });
}

/// Stops watching `fd`; a readiness not yet heard is dropped.
pub fn unwatchFd(s: *Sources, fd: Handle) void {
    for (s.watches.items, 0..) |w, i| if (w.fd == fd) {
        _ = s.watches.orderedRemove(i);
        return;
    };
}

/// Starts `argv` (its first item the program, found on `PATH`) as a
/// child process, its streams as `opts` says: pipes are the app's
/// (`pipes`), nonblocking; stdout and stderr watched readable and heard
/// in `Frame.fds`. Its end is heard once in `Frame.exits`, the child
/// reaped by then; nothing waits on the frame thread. `kill` it once
/// done with it (after its exit too), which closes its pipes. On
/// Windows (#1064) through `CreateProcessW` in a job of its own (`kill`
/// ends all it started; `process_group` changes nothing), its output
/// read with `read`, the environment as given (null the app's). Linux
/// and Windows.
pub fn spawn(s: *Sources, io: std.Io, argv: []const []const u8, opts: SpawnOptions) SpawnError!Process {
    if (builtin.os.tag != .linux and !windows) return error.Unsupported;
    if (s.procs.items.len >= max_processes) return error.TooManyProcesses;
    if (argv.len == 0) return error.SpawnFailed;
    if (windows) return s.spawnWindows(io, argv, opts);
    // ponytail: std's spawn leaves the forked child unreaped when its
    // exec fails (it returns the error, not the pid): a zombie until
    // the app exits. A path is checked here first, so only a bare name
    // not on PATH (or a file that won't run) leaves one; our own
    // fork/exec would reap it.
    // The folder it starts in opened first (review of #1036): one
    // that isn't there would fail in the child after the fork, and std
    // leaves that child unreaped too.
    var cwd_fd: i32 = -1;
    defer if (cwd_fd >= 0) {
        _ = linux.close(cwd_fd);
    };
    if (opts.cwd == .path) {
        const z = pathZ(opts.cwd.path) orelse return error.SpawnFailed;
        const rc = linux.open(&z.buf, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SpawnFailed;
        cwd_fd = @intCast(rc);
    }
    if (std.mem.indexOfScalar(u8, argv[0], '/') != null) {
        const z = pathZ(argv[0]) orelse return error.SpawnFailed;
        // From where the child starts, as `exec` will look (#1036).
        const at: i32 = switch (opts.cwd) {
            .inherit => linux.AT.FDCWD,
            .dir => |d| d.handle,
            .path => cwd_fd,
        };
        if (linux.errno(linux.faccessat(at, &z.buf, linux.X_OK, 0)) != .SUCCESS) return error.SpawnFailed;
    }
    try s.procs.ensureUnusedCapacity(s.gpa, 1);
    try s.watches.ensureUnusedCapacity(s.gpa, 2);
    var own = try childEnviron(s.gpa, opts.environ, "/proc/self/environ");
    defer if (own) |*m| m.deinit();
    const child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = stdio(opts.stdin),
        .stdout = stdio(opts.stdout),
        .stderr = stdio(opts.stderr),
        .environ_map = if (own) |*m| m else opts.environ,
        .cwd = opts.cwd,
        .pgid = if (opts.process_group) 0 else null,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.SpawnFailed;
    const pid: i32 = child.id.?;
    var ps: Pipes = .{};
    if (child.stdin) |f| ps.stdin = f.handle;
    if (child.stdout) |f| ps.stdout = f.handle;
    if (child.stderr) |f| ps.stderr = f.handle;
    for ([_]i32{ ps.stdin, ps.stdout, ps.stderr }) |fd| if (fd >= 0) {
        const fl = linux.fcntl(fd, linux.F.GETFL, 0);
        _ = linux.fcntl(fd, linux.F.SETFL, fl | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
    };
    const rc = linux.pidfd_open(pid, 0);
    if (linux.errno(rc) != .SUCCESS) {
        // No way to hear it end without waiting: not started after all.
        // ponytail: pidfd_open needs Linux 5.3; older kernels could poll
        // wait4 on a timer instead.
        // Its group too: what it already started has no handle either.
        if (opts.process_group) _ = linux.kill(-pid, .KILL);
        _ = linux.kill(pid, .KILL);
        var st: i32 = 0;
        while (linux.errno(linux.wait4(pid, &st, 0, null)) == .INTR) {}
        for ([_]i32{ ps.stdin, ps.stdout, ps.stderr }) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
        return error.SpawnFailed;
    }
    const pidfd: i32 = @intCast(rc);
    const id: Process = @fromBackingInt(@intCast(s.next_process));
    s.next_process +%= 1;
    s.procs.appendAssumeCapacity(.{ .id = id, .pid = pid, .pidfd = pidfd, .pipes = ps, .group = opts.process_group });
    if (ps.stdout >= 0) s.watches.appendAssumeCapacity(.{ .owned = true, .fd = ps.stdout, .want = .{ .readable = true } });
    if (ps.stderr >= 0) s.watches.appendAssumeCapacity(.{ .owned = true, .fd = ps.stderr, .want = .{ .readable = true } });
    return id;
}

fn spawnWindows(s: *Sources, io: std.Io, argv: []const []const u8, opts: SpawnOptions) SpawnError!Process {
    const w32 = @import("../platform/win32/api.zig");
    try s.procs.ensureUnusedCapacity(s.gpa, 1);
    try s.watches.ensureUnusedCapacity(s.gpa, 2);
    if (s.pipe_event == null) s.pipe_event = w32.CreateEventW(null, 1, 0, null) orelse return error.SpawnFailed;
    const c = std.process.spawn(io, .{
        .argv = argv,
        .stdin = stdio(opts.stdin),
        .stdout = stdio(opts.stdout),
        .stderr = stdio(opts.stderr),
        .environ_map = opts.environ,
        .cwd = opts.cwd,
        .start_suspended = true, // into its job before it runs
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.SpawnFailed;
    const x = try win.Child.adopt(s.gpa, c);
    var ps: Pipes = .{ .stdin = x.stdin };
    if (x.stdout) |st| ps.stdout = st.handle;
    if (x.stderr) |st| ps.stderr = st.handle;
    const id: Process = @fromBackingInt(@intCast(s.next_process));
    s.next_process +%= 1;
    s.procs.appendAssumeCapacity(.{ .id = id, .pid = 0, .pidfd = -1, .pipes = ps, .child = x });
    if (ps.stdout) |h| s.watches.appendAssumeCapacity(.{ .owned = true, .fd = h, .want = .{ .readable = true } });
    if (ps.stderr) |h| s.watches.appendAssumeCapacity(.{ .owned = true, .fd = h, .want = .{ .readable = true } });
    return id;
}

const PathZ = struct { buf: [std.fs.max_path_bytes:0]u8 };

/// `path` NUL-ended in a buffer of its own; null when it can't be one.
fn pathZ(path: []const u8) ?PathZ {
    var out: PathZ = undefined;
    if (path.len >= out.buf.len or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    @memcpy(out.buf[0..path.len], path);
    out.buf[path.len] = 0;
    return out;
}

fn stdio(x: Stdio) std.process.SpawnOptions.StdIo {
    return switch (x) {
        .pipe => .pipe,
        .inherit => .inherit,
        .ignore => .ignore,
    };
}

fn procOf(s: *const Sources, p: Process) ?usize {
    for (s.procs.items, 0..) |x, i| if (x.id == p and !x.killed) return i;
    return null;
}

fn isPipe(s: *const Sources, fd: Handle) bool {
    for (s.procs.items) |x| if (!x.killed and (same(x.pipes.stdin, fd) or same(x.pipes.stdout, fd) or same(x.pipes.stderr, fd))) return true;
    return false;
}

fn isStdin(s: *const Sources, fd: Handle) bool {
    for (s.procs.items) |x| if (!x.killed and same(x.pipes.stdin, fd)) return true;
    return false;
}

/// Windows: `h`, one of the app's watched handles, ended the window's
/// wait (`Window.app_signalled`): an auto-reset event's signal is taken
/// by that wait, so it's heard from here, not looked at again.
pub fn signalled(s: *Sources, h: Handle) void {
    for (s.watches.items) |*w| if (!w.owned and w.fd == h and w.ready.none()) {
        w.ready = .{ .readable = true };
    };
}

fn same(p: Pipe, fd: Handle) bool {
    return if (windows) (if (p) |h| h == fd else false) else p == fd;
}

/// Windows: the stream reading `fd`, a child's stdout or stderr.
fn streamOf(s: *Sources, fd: Handle) ?*win.Stream {
    for (s.procs.items) |x| if (!x.killed) {
        if (x.child.stdout) |*st| if (st.handle == fd) return st;
        if (x.child.stderr) |*st| if (st.handle == fd) return st;
    };
    return null;
}

/// Reads what `p` wrote to `stream` without waiting: 0 at its end,
/// `WouldBlock` while nothing is there (read again once it's heard
/// readable in `Frame.fds`). On Windows it's how a child's output is
/// read (zui reads the pipe); on Linux the same as read(2) on its fd.
pub fn read(s: *Sources, p: Process, stream: Stream, buf: []u8) ReadError!usize {
    const ps = s.pipes(p) orelse return error.NoPipe;
    const fd = switch (stream) {
        .stdout => ps.stdout,
        .stderr => ps.stderr,
    };
    if (windows) {
        const st = s.streamOf(fd orelse return error.NoPipe) orelse return error.NoPipe;
        return st.take(buf) orelse error.WouldBlock;
    }
    if (builtin.os.tag != .linux or fd < 0) return error.NoPipe;
    const n = linux.read(fd, buf.ptr, buf.len);
    return switch (linux.errno(n)) {
        .SUCCESS => n,
        .AGAIN => error.WouldBlock,
        else => error.ReadFailed,
    };
}

/// The app's ends of `p`'s pipes (until `kill`); null for no such
/// process.
pub fn pipes(s: *const Sources, p: Process) ?Pipes {
    return s.procs.items[s.procOf(p) orelse return null].pipes;
}

/// Writes to `p`'s stdin without blocking; returns how much went.
/// SIGPIPE never comes: the child gone or its stdin closed is
/// `BrokenPipe`, whatever the app does with the signal.
pub fn write(s: *Sources, p: Process, bytes: []const u8) WriteError!usize {
    if (windows) return s.procs.items[s.procOf(p) orelse return error.NoPipe].child.write(bytes);
    if (builtin.os.tag != .linux) return error.NoPipe;
    const fd = (s.pipes(p) orelse return error.NoPipe).stdin;
    if (fd < 0) return error.NoPipe;
    const n = @import("../platform/wayland/clipboard.zig").Clipboard.writeNoSignal(fd, bytes);
    return switch (linux.errno(n)) {
        .SUCCESS => n,
        .PIPE => error.BrokenPipe,
        .AGAIN => error.WouldBlock,
        else => error.WriteFailed,
    };
}

/// Closes `p`'s stdin: the child reads to its end.
pub fn closeStdin(s: *Sources, p: Process) void {
    if (windows) {
        const x = &s.procs.items[s.procOf(p) orelse return];
        if (x.pipes.stdin) |h| s.unwatchFd(h);
        x.child.closeStdin();
        x.pipes.stdin = null;
        return;
    }
    if (builtin.os.tag != .linux) return;
    const i = s.procOf(p) orelse return;
    const fd = &s.procs.items[i].pipes.stdin;
    if (fd.* >= 0) {
        s.unwatchFd(fd.*);
        _ = linux.close(fd.*);
    }
    fd.* = -1;
}

/// Kills `p` (SIGKILL) if it still runs, closes its pipes and forgets
/// it, its exit unheard; it's reaped on a later turn without waiting.
/// Call it once done with a process, after its exit too. A process
/// that isn't is ignored. One started with `process_group` has its
/// group killed too, until its own exit is heard (then only it: its pid
/// may name another group by then).
pub fn kill(s: *Sources, p: Process) void {
    if (windows) {
        const i = s.procOf(p) orelse return;
        const x = &s.procs.items[i];
        for ([_]Pipe{ x.pipes.stdin, x.pipes.stdout, x.pipes.stderr }) |h| if (h) |fd| s.unwatchFd(fd);
        x.pipes = .{};
        x.child.closePipes();
        if (x.status == null) {
            x.child.kill(); // its job: all it started
            x.killed = true; // its handle wakes the loop to reap it
            return;
        }
        x.child.destroy(s.gpa);
        _ = s.procs.orderedRemove(i);
        return;
    }
    if (builtin.os.tag != .linux) return;
    const i = s.procOf(p) orelse return;
    const x = &s.procs.items[i];
    for ([_]i32{ x.pipes.stdin, x.pipes.stdout, x.pipes.stderr }) |fd| if (fd >= 0) {
        s.unwatchFd(fd);
        _ = linux.close(fd);
    };
    x.pipes = .{};
    if (x.status == null) {
        // Its group too (#1036): the leader not yet reaped, its pid
        // still names the group and nothing else.
        // ponytail: members still running after the leader exited and
        // was reaped aren't killed (its pid may name another by then).
        if (x.group) _ = linux.kill(-x.pid, .KILL);
        _ = linux.kill(x.pid, .KILL);
        x.killed = true; // its pidfd wakes the loop to reap it
        return;
    }
    if (x.pidfd >= 0) _ = linux.close(x.pidfd);
    _ = s.procs.orderedRemove(i);
}

/// Reaps the processes that ended, without waiting (`block`: waiting,
/// for `deinit`); those killed are forgotten once reaped.
fn reap(s: *Sources, block: bool) bool {
    if (windows) return s.reapWindows();
    var any = false;
    var i: usize = 0;
    while (i < s.procs.items.len) {
        const x = &s.procs.items[i];
        if (x.status == null) {
            var raw: i32 = 0;
            const rc = while (true) {
                const r = linux.wait4(x.pid, &raw, if (block) 0 else linux.W.NOHANG, null);
                if (linux.errno(r) != .INTR) break r;
            };
            const st: u32 = @bitCast(raw);
            if (linux.errno(rc) == .SUCCESS and rc == @as(usize, @intCast(x.pid))) {
                x.status = if (st & 0x7f == 0) .{ .exited = @intCast((st >> 8) & 0xff) } else .{ .signal = st & 0x7f };
                if (x.pidfd >= 0) _ = linux.close(x.pidfd);
                x.pidfd = -1;
            } else if (linux.errno(rc) == .CHILD) {
                x.status = .{ .signal = 0 }; // reaped elsewhere: gone
            }
        }
        if (x.killed and x.status != null) {
            if (x.pidfd >= 0) _ = linux.close(x.pidfd);
            _ = s.procs.orderedRemove(i);
            continue;
        }
        any = any or (x.status != null and !x.heard);
        i += 1;
    }
    return any;
}

fn reapWindows(s: *Sources) bool {
    var any = false;
    var i: usize = 0;
    while (i < s.procs.items.len) {
        const x = &s.procs.items[i];
        if (x.status == null) if (x.child.exitCode(0)) |code| {
            x.status = if (code <= 255) .{ .exited = @intCast(code) } else .{ .signal = code };
        };
        if (x.killed and x.status != null) {
            x.child.destroy(s.gpa);
            _ = s.procs.orderedRemove(i);
            continue;
        }
        any = any or (x.status != null and !x.heard);
        i += 1;
    }
    return any;
}

/// Windows: the watches ready now, without waiting: a child's stream
/// with something read (or ended), an app's handle signalled.
fn pollHandles(s: *Sources) bool {
    const w32 = @import("../platform/win32/api.zig");
    // Reset first: a read finishing after its look sets it again.
    if (s.pipe_event) |e| _ = w32.ResetEvent(e);
    // Twice: a read started here (`ReadFile` resets the event too) may
    // have taken the signal of one that finished after its own look; the
    // second pass starts none, only looks (review of #1064).
    for (0..2) |_| for (s.watches.items) |*w| if (w.ready.none()) {
        if (s.streamOf(w.fd)) |st| {
            if (st.poll(s.pipe_event.?)) w.ready = if (st.start < st.end) .{ .readable = true } else .{ .hangup = true };
        } else if (w.stdin) {
            if (w.want.writable and s.now_ms >= w.retry_at) {
                w.ready = .{ .writable = true };
                w.retry_at = s.now_ms +| stdin_retry_ms;
            }
        } else if (!w.owned and w32.WaitForSingleObject(w.fd, 0) == w32.WAIT_OBJECT_0) {
            w.ready = .{ .readable = true };
        }
    };
    for (s.watches.items) |w| if (!w.ready.none()) return true;
    return false;
}

/// The handles to wait on (Windows): the pipes' event while a read is
/// under way, each process not yet ended, each of the app's watches not
/// ready and unheard, in `buf`.
pub fn armedHandles(s: *Sources, buf: *[max_handles]*anyopaque) []*anyopaque {
    if (!windows) return buf[0..0];
    var n: usize = 0;
    var reading = false;
    for (s.procs.items) |x| if (!x.killed) {
        if (x.child.stdout) |st| reading = reading or st.pending;
        if (x.child.stderr) |st| reading = reading or st.pending;
    };
    if (reading) {
        buf[n] = s.pipe_event.?;
        n += 1;
    }
    for (s.procs.items) |x| if (x.status == null) {
        buf[n] = x.child.process;
        n += 1;
    };
    for (s.watches.items) |w| if (!w.owned and w.ready.none() and n < buf.len) {
        buf[n] = w.fd;
        n += 1;
    };
    return buf[0..n];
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
    if (builtin.os.tag == .linux) {
        const ready = s.pollReady();
        const ended = s.reap(false);
        any = any or ready or ended;
    }
    if (windows) {
        const ready = s.pollHandles();
        const ended = s.reapWindows();
        any = any or ready or ended;
    }
    s.acquire();
    defer s.release();
    return any or s.posted_len > 0;
}

/// Polls the armed fds without blocking; marks those ready. Returns
/// whether any watch is ready and unheard.
fn pollReady(s: *Sources) bool {
    var buf: [max_polled]linux.pollfd = undefined;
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
    for (s.watches.items) |w| if (w.stdin and w.want.writable and w.ready.none()) {
        soonest = @min(soonest, w.retry_at);
    };
    return if (soonest == std.math.maxInt(i64)) null else soonest;
}

/// The fds to wait on (those not ready-and-unheard), as poll(2) takes
/// them, in `buf`. Linux only.
pub fn armed(s: *const Sources, buf: *[max_polled]linux.pollfd) []linux.pollfd {
    var n: usize = 0;
    for (s.watches.items) |w| if (w.ready.none()) {
        var events: i16 = 0;
        if (w.want.readable) events |= linux.POLL.IN;
        if (w.want.writable) events |= linux.POLL.OUT;
        buf[n] = .{ .fd = w.fd, .events = events, .revents = 0 };
        n += 1;
    };
    for (s.procs.items) |x| if (x.status == null and x.pidfd >= 0) {
        buf[n] = .{ .fd = x.pidfd, .events = linux.POLL.IN, .revents = 0 };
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
    var ended: usize = 0;
    for (s.procs.items) |x| ended += @intFromBool(x.status != null and !x.heard);
    const exits = try arena.alloc(Exit, ended);
    errdefer arena.free(exits);
    const timers = try arena.alloc(Timer, fired);
    errdefer arena.free(timers);
    const fds = try arena.alloc(Fd, ready);
    errdefer arena.free(fds);
    const posts = try arena.alloc(Post, posted);

    var n: usize = 0;
    for (s.procs.items) |*x| if (x.status != null and !x.heard) {
        exits[n] = .{ .process = x.id, .status = x.status.? };
        x.heard = true;
        n += 1;
    };
    n = 0;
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
    return .{ .exits = exits, .timers = timers, .fds = fds, .posts = posts };
}

// ponytail: a spin lock around the post queue: held for a few stores,
// so a wait is short; std.Io.Mutex wants an `io` posters may not have.
fn acquire(s: *Sources) void {
    while (s.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn release(s: *Sources) void {
    s.lock.store(false, .release);
}

/// The app's environment `block` (NUL-ended `KEY=value` entries, as
/// /proc/self/environ) as a map without the `dropped` keys; null when
/// it has none of them (the child takes the app's as it is).
fn withoutDropped(gpa: std.mem.Allocator, block: []const u8) error{OutOfMemory}!?std.process.Environ.Map {
    var it = std.mem.splitScalar(u8, block, 0);
    const has = while (it.next()) |e| {
        if (droppedEntry(e)) break true;
    } else false;
    if (!has) return null;
    var m: std.process.Environ.Map = .init(gpa);
    errdefer m.deinit();
    it.reset();
    while (it.next()) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        if (!std.process.Environ.Map.validateKeyForPut(e[0..eq]) or droppedEntry(e)) continue;
        try m.put(e[0..eq], e[eq + 1 ..]);
    }
    return m;
}

fn droppedEntry(e: []const u8) bool {
    for (dropped) |k| {
        if (e.len > k.len and std.mem.startsWith(u8, e, k) and e[k.len] == '=') return true;
    }
    return false;
}

/// What the app's own environment never hands a child: a launcher's
/// startup id (#931), and `ZUI_DEBUG` (review of #944: a zui child would
/// start a debug server of its own, and tools finding one app find two).
const dropped = [_][]const u8{ startup_key, "ZUI_DEBUG" };

/// What a launcher's startup notification travels in (#931).
const startup_key = "DESKTOP_STARTUP_ID";

/// The environment a child starts with (#931): `given` without
/// `startup_key`, or the app's without the `dropped` keys; null when
/// that's `given` (or the app's) as it is. The app's is read from /proc/self/environ (what the process
/// started with); past `max_environ_bytes` or unreadable `SpawnFailed`,
/// so a startup id never goes on unchecked.
// ponytail: /proc holds the environment the process started with; a
// libc app's setenv after that is lost for a child, only when the
// launch had a startup id.
fn childEnviron(gpa: std.mem.Allocator, given: ?*const std.process.Environ.Map, path: [:0]const u8) error{ OutOfMemory, SpawnFailed }!?std.process.Environ.Map {
    if (given) |g| {
        if (!g.contains(startup_key)) return null;
        var m = try g.clone(gpa);
        _ = m.swapRemove(startup_key);
        return m;
    }
    // Unread, it may hold a startup id: no child rather than one taking
    // the launcher's notification over (pass `environ` then).
    const block = try files.read(gpa, path, max_environ_bytes + 1) orelse {
        log.info("spawn: the app's environment can't be read; pass SpawnOptions.environ", .{});
        return error.SpawnFailed;
    };
    defer gpa.free(block);
    if (block.len > max_environ_bytes) {
        log.info("spawn: the app's environment is past {d} bytes; pass SpawnOptions.environ", .{max_environ_bytes});
        return error.SpawnFailed;
    }
    return withoutDropped(gpa, block);
}

/// The most of the app's environment read for a child.
const max_environ_bytes = 1 << 20;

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
    var buf: [max_polled]linux.pollfd = undefined;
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

test "fds are unsupported off Linux and Windows" {
    if (builtin.os.tag == .linux or windows) return error.SkipZigTest;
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

/// Turns until `done` or a second has passed, sleeping between ticks.
fn turnUntil(s: *Sources, comptime done: fn (*Sources, Heard) bool) !void {
    return s.turnUntilFor(done, 200);
}

fn turnUntilFor(s: *Sources, comptime done: fn (*Sources, Heard) bool, turns: usize) !void {
    var k: usize = 0;
    while (k < turns) : (k += 1) {
        _ = s.tick(0);
        const h = try s.take(testing.allocator);
        defer {
            testing.allocator.free(h.exits);
            testing.allocator.free(h.timers);
            testing.allocator.free(h.fds);
            testing.allocator.free(h.posts);
        }
        if (done(s, h)) return;
        if (windows) {
            win.sleep(5);
        } else {
            const ts: linux.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
        }
    }
    return error.TimedOut;
}

var seen_exit: ?Exit = null;
var exits_heard: usize = 0;

fn heardExit(_: *Sources, h: Heard) bool {
    exits_heard += h.exits.len;
    if (h.exits.len > 0) seen_exit = h.exits[0];
    return h.exits.len > 0;
}

var stdout_buf: [64]u8 = undefined;
var stdout_len: usize = 0;

fn heardOutput(s: *Sources, h: Heard) bool {
    const fd = s.pipes(cat_process).?.stdout;
    for (h.fds) |x| if (x.fd == fd and x.ready.readable) {
        const n = linux.read(fd, stdout_buf[stdout_len..].ptr, stdout_buf.len - stdout_len);
        if (linux.errno(n) == .SUCCESS) stdout_len += n;
    };
    return stdout_len >= 3;
}

var cat_process: Process = undefined;

test "#633: a child with piped stdin and stdout: what's written comes back, heard as its stdout ready; its exit heard once, reaped" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    cat_process = try s.spawn(testing.io, &.{"cat"}, .{});
    const p = s.pipes(cat_process).?;
    try testing.expect(p.stdin >= 0 and p.stdout >= 0);
    try testing.expectEqual(-1, p.stderr);
    try testing.expectEqual(3, try s.write(cat_process, "hi\n"));
    stdout_len = 0;
    try s.turnUntil(heardOutput);
    try testing.expectEqualStrings("hi\n", stdout_buf[0..stdout_len]);
    s.closeStdin(cat_process);
    exits_heard = 0;
    try s.turnUntil(heardExit);
    try testing.expectEqual(cat_process, seen_exit.?.process);
    try testing.expectEqual(Status{ .exited = 0 }, seen_exit.?.status);
    // Reaped: no zombie left to wait for.
    var st: i32 = 0;
    try testing.expectEqual(linux.E.CHILD, linux.errno(linux.wait4(-1, &st, linux.W.NOHANG, null)));
    // Heard once.
    _ = s.tick(0);
    const h = try s.take(testing.allocator);
    try testing.expectEqual(0, h.exits.len);
    s.kill(cat_process);
    try testing.expectEqual(null, s.pipes(cat_process));
}

/// #1036: what a child wrote to stdout before it exited, read whole.
fn outputOf(s: *Sources, p: Process, out: []u8) ![]const u8 {
    try s.turnUntil(heardExit);
    const fd = s.pipes(p).?.stdout;
    var n: usize = 0;
    while (n < out.len) {
        const rc = linux.read(fd, out[n..].ptr, out.len - n);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        n += rc;
    }
    return out[0..n];
}

test "#1036: a child starts in the directory asked, a path or an opened one; a relative program found from there" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "marker", .data = "here" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tool", .data = "#!/bin/sh\nprintf tool\n" });
    try tmp.dir.setFilePermissions(testing.io, "tool", .fromMode(0o755), .{});
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var out: [64]u8 = undefined;
    exits_heard = 0;
    cat_process = try s.spawn(testing.io, &.{ "/bin/sh", "-c", "cat marker" }, .{ .stdin = .ignore, .cwd = .{ .path = path } });
    try testing.expectEqualStrings("here", try outputOf(&s, cat_process, &out));
    s.kill(cat_process);
    exits_heard = 0;
    cat_process = try s.spawn(testing.io, &.{ "/bin/sh", "-c", "cat marker" }, .{ .stdin = .ignore, .cwd = .{ .dir = tmp.dir } });
    try testing.expectEqualStrings("here", try outputOf(&s, cat_process, &out));
    s.kill(cat_process);
    exits_heard = 0;
    cat_process = try s.spawn(testing.io, &.{"./tool"}, .{ .stdin = .ignore, .cwd = .{ .dir = tmp.dir } });
    try testing.expectEqualStrings("tool", try outputOf(&s, cat_process, &out));
    s.kill(cat_process);
    // Not there: refused before anything forks.
    try testing.expectError(error.SpawnFailed, s.spawn(testing.io, &.{"./no-such-tool"}, .{ .cwd = .{ .dir = tmp.dir } }));
}

test "review of #1036: a cwd that isn't there is refused before anything is forked (no zombie left)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    try testing.expectError(error.SpawnFailed, s.spawn(testing.io, &.{"/bin/true"}, .{ .stdin = .ignore, .stdout = .ignore, .cwd = .{ .path = "/no/such/folder/zui-1036" } }));
    // No child of ours left over (ECHILD, or none ended): nothing was forked.
    // (A child std forked would exit at once, unreaped: a zombie.)
    for (0..100) |_| {
        var st: i32 = 0;
        const rc = linux.wait4(-1, &st, linux.W.NOHANG, null);
        if (linux.errno(rc) == .CHILD) return;
        try testing.expect(linux.errno(rc) == .SUCCESS and rc == 0);
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "#1036: a child in a process group of its own: kill ends what it started too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    exits_heard = 0;
    stdout_len = 0;
    cat_process = try s.spawn(testing.io, &.{ "/bin/sh", "-c", "sleep 30 & echo $!; wait" }, .{ .stdin = .ignore, .process_group = true });
    try s.turnUntil(heardOutput);
    const line = std.mem.trim(u8, stdout_buf[0..stdout_len], " \n");
    const grandchild = try std.fmt.parseInt(i32, line, 10);
    s.kill(cat_process);
    // Gone (or a zombie: dead, its reaping its new parent's, init's or a
    // subreaper's, not this process'), within two seconds.
    for (0..200) |_| {
        if (linux.errno(linux.kill(grandchild, @fromBackingInt(@intCast(0)))) == .SRCH) break;
        var b: [64]u8 = undefined;
        const st = std.fmt.bufPrint(&b, "/proc/{d}/stat", .{grandchild}) catch unreachable;
        const got = std.Io.Dir.cwd().readFile(testing.io, st, &b) catch |e| switch (e) {
            error.FileNotFound => break, // reaped meanwhile
            else => return e,
        };
        if (std.mem.indexOf(u8, got, ") Z ") != null) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestGrandchildRuns;
}

test "#931: a child's environment never holds DESKTOP_STARTUP_ID, the rest as given" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DESKTOP_STARTUP_ID", "launcher-1_TIME42");
    try env.put("FOO", "bar");
    cat_process = try s.spawn(testing.io, &.{ "/bin/sh", "-c", "printf '%s,%s' \"${DESKTOP_STARTUP_ID-none}\" \"$FOO\"" }, .{ .stdin = .ignore, .environ = &env });
    defer s.kill(cat_process);
    try s.turnUntil(heardExit);
    var out: [64]u8 = undefined;
    const n = linux.read(s.pipes(cat_process).?.stdout, &out, out.len);
    try testing.expectEqual(.SUCCESS, linux.errno(n));
    try testing.expectEqualStrings("none,bar", out[0..n]);
    // The app's own block, as /proc gives it: left alone without one.
    var m = (try withoutDropped(testing.allocator, "A=1\x00DESKTOP_STARTUP_ID=x\x00noequals\x00B=2=3\x00")).?;
    defer m.deinit();
    try testing.expectEqual(2, m.count());
    try testing.expectEqualStrings("1", m.get("A").?);
    try testing.expectEqualStrings("2=3", m.get("B").?);
    try testing.expectEqual(null, try withoutDropped(testing.allocator, "A=1\x00XDESKTOP_STARTUP_ID=x\x00DESKTOP_STARTUP_IDX=y\x00"));
}

test "#931: the app's environment unread (no /proc, past its bound): no spawn, never one with DESKTOP_STARTUP_ID unchecked; a given one still goes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try testing.expectError(error.SpawnFailed, childEnviron(testing.allocator, null, "/nonexistent/zui/environ"));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, max_environ_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "environ", .data = big });
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/environ", .{tmp.sub_path}, 0);
    try testing.expectError(error.SpawnFailed, childEnviron(testing.allocator, null, path));
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("FOO", "bar");
    try testing.expectEqual(null, try childEnviron(testing.allocator, &env, "/nonexistent/zui/environ"));
}

test "review of #944: the app's ZUI_DEBUG never reaches a child (its own debug server); a given environment's does" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var m = (try withoutDropped(testing.allocator, "A=1\x00ZUI_DEBUG=1\x00B=2\x00")).?;
    defer m.deinit();
    try testing.expectEqual(2, m.count());
    try testing.expect(!m.contains("ZUI_DEBUG"));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "environ", .data = "ZUI_DEBUG=1\x00FOO=bar\x00" });
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/environ", .{tmp.sub_path}, 0);
    var child = (try childEnviron(testing.allocator, null, path)).?;
    defer child.deinit();
    try testing.expect(!child.contains("ZUI_DEBUG"));
    try testing.expectEqualStrings("bar", child.get("FOO").?);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("ZUI_DEBUG", "1");
    try testing.expectEqual(null, try childEnviron(testing.allocator, &env, path)); // the app asked for it
}

test "#633: an exit code and a signal; a write to a child that's gone is BrokenPipe, no SIGPIPE" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const a = try s.spawn(testing.io, &.{ "sh", "-c", "exec 0<&-; exit 3" }, .{});
    try s.turnUntil(heardExit);
    try testing.expectEqual(Status{ .exited = 3 }, seen_exit.?.status);
    try testing.expectError(error.BrokenPipe, s.write(a, "x"));
    var pending = linux.sigemptyset();
    _ = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
    try testing.expect(!linux.sigismember(&pending, .PIPE));
    s.kill(a);
    const b = try s.spawn(testing.io, &.{ "sleep", "10" }, .{ .stdin = .ignore, .stdout = .ignore });
    _ = linux.kill(@intCast(s.procs.items[0].pid), .TERM);
    try s.turnUntil(heardExit);
    try testing.expectEqual(b, seen_exit.?.process);
    try testing.expectEqual(Status{ .signal = @backingInt(linux.SIG.TERM) }, seen_exit.?.status);
    s.kill(b);
}

test "#633: kill and deinit kill and reap what runs; pipes don't count against max_fds; a program not found fails" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    for (0..max_fds) |i| try s.watchFd(@intCast(1000 + i), .{ .readable = true });
    const a = try s.spawn(testing.io, &.{ "sleep", "10" }, .{});
    _ = try s.spawn(testing.io, &.{ "sleep", "10" }, .{});
    var buf: [max_polled]linux.pollfd = undefined;
    try testing.expectEqual(max_fds + 2 * 2, s.armed(&buf).len); // each: its exit and its stdout
    s.kill(a);
    try testing.expectEqual(null, s.pipes(a));
    try testing.expectError(error.SpawnFailed, s.spawn(testing.io, &.{"/nonexistent/zui-no-such-program"}, .{}));
    s.deinit();
    var st: i32 = 0;
    try testing.expectEqual(linux.E.CHILD, linux.errno(linux.wait4(-1, &st, linux.W.NOHANG, null)));
}

test "review of #719: a child's pipes are outside max_fds whichever way they're watched; closing stdin ends its watch" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    for (0..max_fds) |i| try s.watchFd(@intCast(1000 + i), .{ .readable = true });
    const p = try s.spawn(testing.io, &.{"cat"}, .{ .stderr = .pipe });
    const ps = s.pipes(p).?;
    try s.watchFd(ps.stdin, .{ .writable = true }); // after WouldBlock
    try s.watchFd(ps.stdout, .{ .readable = true, .writable = false }); // updated
    s.unwatchFd(ps.stderr);
    try s.watchFd(ps.stderr, .{ .readable = true }); // and again
    try testing.expectError(error.TooManyFds, s.watchFd(2000, .{ .readable = true }));
    var buf: [max_polled]linux.pollfd = undefined;
    try testing.expectEqual(max_fds + 4, s.armed(&buf).len);
    s.closeStdin(p);
    for (s.watches.items) |w| try testing.expect(w.fd != ps.stdin);
}

test "review of #719: kill doesn't wait: the child is reaped on a later tick, its exit never heard, the process gone at once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const p = try s.spawn(testing.io, &.{ "sleep", "10" }, .{});
    // Stopped, SIGKILL still ends it; a child that couldn't end at once
    // must not hold the frame thread: kill returns before it's reaped.
    s.kill(p);
    try testing.expectEqual(null, s.pipes(p));
    try testing.expectError(error.NoPipe, s.write(p, "x"));
    // Not reaped yet: kill didn't wait for it (peeked, not reaped).
    var info: linux.siginfo_t = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.waitid(.ALL, 0, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null)));
    try testing.expectEqual(1, s.procs.items.len);
    exits_heard = 0;
    try testing.expectError(error.TimedOut, s.turnUntilFor(heardExit, 20));
    try testing.expectEqual(0, exits_heard);
    try testing.expectEqual(0, s.procs.items.len); // reaped by the ticks
    var st: i32 = 0;
    try testing.expectEqual(linux.E.CHILD, linux.errno(linux.wait4(-1, &st, linux.W.NOHANG, null)));
}

var win_process: Process = undefined;
var win_out: [256]u8 = undefined;
var win_out_len: usize = 0;

fn heardWinOutput(s: *Sources, h: Heard) bool {
    _ = heardExit(s, h); // it may end in the turn its output comes
    for (h.fds) |x| if (x.ready.readable or x.ready.hangup) {
        const n = s.read(win_process, .stdout, win_out[win_out_len..]) catch 0;
        win_out_len += n;
    };
    return std.mem.indexOfScalar(u8, win_out[0..win_out_len], '\n') != null;
}

test "#1064: on Windows a child's stdin and stdout piped: what's written comes back, read through read; its exit heard once" {
    if (!windows) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    win_process = try s.spawn(testing.io, &.{ "findstr", "^" }, .{}); // echoes its stdin's lines
    const p = s.pipes(win_process).?;
    try testing.expect(p.stdin != null and p.stdout != null and p.stderr == null);
    try testing.expectError(error.WouldBlock, s.read(win_process, .stdout, &win_out)); // nothing yet
    try testing.expectEqual(4, try s.write(win_process, "abc\n"));
    // Its output buffered until its input ends (the C runtime's, on a
    // pipe): closed first.
    s.closeStdin(win_process);
    win_out_len = 0;
    exits_heard = 0;
    try s.turnUntilFor(heardWinOutput, 2000);
    try testing.expect(std.mem.startsWith(u8, win_out[0..win_out_len], "abc"));
    if (exits_heard == 0) try s.turnUntilFor(heardExit, 2000);
    try testing.expectEqual(1, exits_heard);
    try testing.expectEqual(win_process, seen_exit.?.process);
    try testing.expectEqual(Status{ .exited = 0 }, seen_exit.?.status);
    _ = s.tick(0);
    const h = try s.take(testing.allocator);
    defer testing.allocator.free(h.fds);
    try testing.expectEqual(0, h.exits.len); // heard once
    try testing.expectError(error.BrokenPipe, s.write(win_process, "x") catch |e| switch (e) {
        error.NoPipe => error.BrokenPipe, // stdin closed: no pipe either way
        else => e,
    });
    s.kill(win_process);
    try testing.expectEqual(null, s.pipes(win_process));
}

test "#1064: on Windows an exit code is heard; a program not found fails" {
    if (!windows) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const p = try s.spawn(testing.io, &.{ "cmd.exe", "/c", "exit 3" }, .{ .stdin = .ignore, .stdout = .ignore });
    exits_heard = 0;
    try s.turnUntilFor(heardExit, 2000);
    try testing.expectEqual(p, seen_exit.?.process);
    try testing.expectEqual(Status{ .exited = 3 }, seen_exit.?.status);
    s.kill(p);
    try testing.expectError(error.SpawnFailed, s.spawn(testing.io, &.{"zui-no-such-program-1064"}, .{}));
    try testing.expectEqual(0, s.procs.items.len);
}

test "#1064: on Windows kill ends the child and all it started; reaped later, its exit never heard" {
    if (!windows) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    // cmd starts ping: two processes in its job.
    const p = try s.spawn(testing.io, &.{ "cmd.exe", "/c", "ping -n 30 127.0.0.1 >nul" }, .{ .stdin = .ignore, .stdout = .ignore });
    const x = s.procs.items[0].child;
    var k: usize = 0;
    while (x.active() < 2 and k < 400) : (k += 1) win.sleep(5);
    try testing.expectEqual(2, x.active());
    s.kill(p);
    try testing.expectEqual(null, s.pipes(p));
    k = 0;
    while (x.active() > 0 and k < 400) : (k += 1) win.sleep(5);
    try testing.expectEqual(0, x.active()); // ping too
    exits_heard = 0;
    k = 0;
    while (s.procs.items.len > 0 and k < 400) : (k += 1) {
        _ = s.tick(0);
        const h = try s.take(testing.allocator);
        exits_heard += h.exits.len;
        testing.allocator.free(h.exits);
        testing.allocator.free(h.fds);
        win.sleep(5);
    }
    try testing.expectEqual(0, s.procs.items.len);
    try testing.expectEqual(0, exits_heard);
}

test "#1064: on Windows a watched event is heard readable once it's set, once; the handles waited on" {
    if (!windows) return error.SkipZigTest;
    const w32 = @import("../platform/win32/api.zig");
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const ev = w32.CreateEventW(null, 1, 0, null).?;
    defer _ = w32.CloseHandle(ev);
    try s.watchFd(ev, .{ .readable = true });
    var buf: [max_handles]*anyopaque = undefined;
    try testing.expectEqual(1, s.armedHandles(&buf).len);
    try testing.expect(!s.tick(0));
    _ = w32.SetEvent(ev);
    try testing.expect(s.tick(0));
    try testing.expectEqual(0, s.armedHandles(&buf).len); // ready, unheard: not waited on
    const h = try s.take(testing.allocator);
    defer testing.allocator.free(h.fds);
    try testing.expectEqual(1, h.fds.len);
    try testing.expectEqual(@as(*anyopaque, ev), h.fds[0].fd);
    try testing.expect(h.fds[0].ready.readable);
    _ = w32.ResetEvent(ev);
    try testing.expect(!s.tick(0)); // armed again, not signalled
    try testing.expectEqual(1, s.armedHandles(&buf).len);
    s.unwatchFd(ev);
    try testing.expectEqual(0, s.armedHandles(&buf).len);
}

test "#1064 review: on Windows a child's stdin watched writable is heard so, again after stdin_retry_ms" {
    if (!windows) return error.SkipZigTest;
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const p = try s.spawn(testing.io, &.{ "findstr", "^" }, .{ .stdout = .ignore });
    try s.watchFd(s.pipes(p).?.stdin.?, .{ .writable = true });
    try testing.expect(s.tick(100));
    var h = try s.take(testing.allocator);
    try testing.expectEqual(1, h.fds.len);
    try testing.expect(h.fds[0].ready.writable);
    testing.allocator.free(h.fds);
    try testing.expectEqual(100 + stdin_retry_ms, s.nextDue().?); // the loop wakes for it
    try testing.expect(!s.tick(100 + stdin_retry_ms - 1));
    try testing.expect(s.tick(100 + stdin_retry_ms));
    h = try s.take(testing.allocator);
    testing.allocator.free(h.fds);
    s.kill(p);
}

test "#1064 review: on Windows an auto-reset event whose signal a wait took is still heard" {
    if (!windows) return error.SkipZigTest;
    const w32 = @import("../platform/win32/api.zig");
    var s: Sources = .init(testing.allocator);
    defer s.deinit();
    const ev = w32.CreateEventW(null, 0, 1, null).?; // auto-reset, set
    defer _ = w32.CloseHandle(ev);
    try s.watchFd(ev, .{ .readable = true });
    try testing.expectEqual(w32.WAIT_OBJECT_0, w32.WaitForSingleObject(ev, 0)); // the window's wait took it
    s.signalled(ev);
    try testing.expect(s.tick(0));
    const h = try s.take(testing.allocator);
    defer testing.allocator.free(h.fds);
    try testing.expectEqual(1, h.fds.len);
}
