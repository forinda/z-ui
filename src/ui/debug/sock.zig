// SPDX-License-Identifier: MIT

//! The debug server's transport (#467): a Unix-domain stream socket on
//! Linux and on Windows (AF_UNIX, Windows 10 1803 on), each connection
//! nonblocking, and what the frame loop waits on to hear them.
//!
//! The server never blocks on its sockets: every `poll` accepts and reads
//! all that is waiting. What wakes the loop is a readiness `Handle`: on
//! Linux an epoll fd holding the listener, each client (for input, and
//! room while replies wait) and an eventfd log rings write (`wake`); on
//! Windows one event object, manual reset, every socket tied to it by
//! `WSAEventSelect` (accept, read, close, and write while replies wait),
//! the log rings setting it too. It is reset as a poll starts (`reset`);
//! accepting, reading and writing until they would block arm Winsock's
//! notices again, so what comes after sets it anew.
//!
//! Spec: https://man7.org/linux/man-pages/man7/unix.7.html
//! https://devblogs.microsoft.com/commandline/af_unix-comes-to-windows/
//! https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsaeventselect
//!
//! Whoever connects drives the app, so the socket is the user's alone:
//! 0600 on Linux; on Windows a protected DACL granting only the current
//! user's SID, set before it listens (connecting needs write access to
//! the file); one that can't be set fails the listen.

const std = @import("std");
const builtin = @import("builtin");
const acl = @import("../platform/win32/acl.zig");
const linux = std.os.linux;

const windows = builtin.os.tag == .windows;

/// A socket.
pub const Fd = if (windows) usize else linux.fd_t;
/// No socket.
pub const no_fd: Fd = if (windows) ~@as(usize, 0) else -1;
/// What the loop waits on: an epoll fd or an event object.
pub const Handle = if (windows) ?*anyopaque else linux.fd_t;
/// None.
pub const no_handle: Handle = if (windows) null else -1;

/// Why listening failed.
pub const ListenError = error{ NameTooLong, SystemResources, AddressInUse, AccessDenied, OutOfMemory, Unexpected };

/// The longest socket path (`sun_path`, its NUL left out).
pub const max_path = 107;

const SockaddrUn = extern struct { family: u16 = 1, path: [108]u8 = @splat(0) };

fn addrOf(path: []const u8) ListenError!SockaddrUn {
    if (path.len > max_path) return error.NameTooLong;
    var a: SockaddrUn = .{};
    @memcpy(a.path[0..path.len], path);
    return a;
}

/// A listening socket at `path`, a new socket file. One already there
/// that nobody listens on (left by a crash) is replaced; anything else
/// there (a file, a live server) is `AddressInUse`.
pub fn listenAt(path: [:0]const u8) ListenError!Fd {
    const addr = try addrOf(path);
    if (windows) return win.listenAt(path, &addr);
    try removeStale(path, &addr);
    const fd: linux.fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
    errdefer _ = linux.close(fd);
    _ = try check(linux.bind(fd, @ptrCast(&addr), @sizeOf(SockaddrUn)));
    errdefer _ = linux.unlink(path);
    // XDG_RUNTIME_DIR is the user's already; the socket is too.
    _ = try check(linux.fchmodat(linux.AT.FDCWD, path, 0o600));
    _ = try check(linux.listen(fd, 4));
    return fd;
}

fn removeStale(path: [:0]const u8, addr: *const SockaddrUn) ListenError!void {
    var st: linux.Statx = undefined;
    switch (linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st))) {
        .NOENT => return,
        .SUCCESS => {},
        .ACCES, .PERM => return error.AccessDenied,
        .NAMETOOLONG => return error.NameTooLong,
        else => return error.Unexpected,
    }
    if (st.mode & linux.S.IFMT != linux.S.IFSOCK) return error.AddressInUse;
    const probe: linux.fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer _ = linux.close(probe);
    // A live server takes the connection; a stale socket refuses it.
    if (linux.errno(linux.connect(probe, @ptrCast(addr), @sizeOf(SockaddrUn))) != .CONNREFUSED) return error.AddressInUse;
    _ = linux.unlink(path);
}

/// Removes the socket file.
pub fn unlink(path: [:0]const u8) void {
    if (windows) return win.unlink(path);
    _ = linux.unlink(path);
}

/// Closes socket `fd` (the listener or a client); `no_fd` nothing.
pub fn close(fd: Fd) void {
    if (windows) {
        _ = win.closesocket(fd);
        return;
    }
    _ = linux.close(fd);
}

/// This process's id.
pub fn pid() i32 {
    if (windows) return @bitCast(win.GetCurrentProcessId());
    return linux.getpid();
}

/// The process at the other end of client `fd`, by SO_PEERCRED; 0 not
/// known.
// ponytail: 0 on Windows; SIO_AF_UNIX_GETPEERPID through WSAIoctl when a
// tool there needs it.
pub fn peerPid(fd: Fd) i32 {
    if (windows) return 0;
    const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len)) != .SUCCESS or len != @sizeOf(Ucred)) return 0;
    return @max(cred.pid, 0);
}

/// What `accept` got.
pub const Accepted = union(enum) {
    fd: Fd,
    /// None waiting.
    none,
    /// Out of fds or memory: the connection stays queued.
    exhausted,
};

/// A connection waiting, nonblocking; never blocks.
pub fn accept(listener: Fd) Accepted {
    if (windows) {
        const s = win.accept(listener, null, null);
        if (s == no_fd) return switch (win.WSAGetLastError()) {
            win.WSAEMFILE, win.WSAENOBUFS => .exhausted,
            else => .none,
        };
        return .{ .fd = s };
    }
    while (true) {
        const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .fd = @intCast(rc) },
            .INTR => continue,
            .MFILE, .NFILE, .NOBUFS, .NOMEM => return .exhausted,
            else => return .none, // EAGAIN: no more
        }
    }
}

/// What `recv` got.
pub const Received = union(enum) {
    bytes: usize,
    /// The other end closed it.
    eof,
    /// Nothing more now.
    again,
    failed,
};

/// Reads what client `fd` sent into `buf`, never blocking: the bytes,
/// `eof` once it shut down its end, `again` when nothing waits, `failed`
/// when the connection is broken.
pub fn recv(fd: Fd, buf: []u8) Received {
    if (windows) {
        const n = win.recv(fd, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(i32))), 0);
        if (n > 0) return .{ .bytes = @intCast(n) };
        if (n == 0) return .eof;
        return if (win.WSAGetLastError() == win.WSAEWOULDBLOCK) .again else .failed;
    }
    while (true) {
        const rc = linux.recvfrom(fd, buf.ptr, buf.len, linux.MSG.DONTWAIT, null, null);
        switch (linux.errno(rc)) {
            .SUCCESS => return if (rc == 0) .eof else .{ .bytes = rc },
            .INTR => continue,
            .AGAIN => return .again,
            else => return .failed,
        }
    }
}

/// What `send` did.
pub const Sent = union(enum) {
    bytes: usize,
    /// No room now.
    again,
    /// The other end isn't reading (or went): its error, to log.
    failed: []const u8,
};

/// Writes what client `fd` takes of `bytes` now, never blocking: how many
/// went, `again` when none could, `failed` (the reason, for the log) when
/// the connection is broken.
pub fn send(fd: Fd, bytes: []const u8) Sent {
    if (windows) {
        const n = win.send(fd, bytes.ptr, @intCast(@min(bytes.len, std.math.maxInt(i32))), 0);
        if (n >= 0) return .{ .bytes = @intCast(n) };
        const e = win.WSAGetLastError();
        return if (e == win.WSAEWOULDBLOCK) .again else .{ .failed = "WSA error" };
    }
    while (true) {
        const rc = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .bytes = rc },
            .INTR => continue,
            .AGAIN => return .again,
            else => |e| return .{ .failed = @tagName(e) },
        }
    }
}

/// Whether the other end closed the connection altogether (after its
/// end of input). Windows can't tell that from a half close: false,
/// and a send that fails ends it instead.
pub fn hungUp(fd: Fd) bool {
    if (windows) return false;
    var pfd = [_]linux.pollfd{.{ .fd = fd, .events = 0, .revents = 0 }};
    if (linux.poll(&pfd, 1, 0) != 1) return false;
    return pfd[0].revents & (linux.POLL.HUP | linux.POLL.ERR) != 0;
}

/// A readiness handle.
pub fn readyInit() ListenError!Handle {
    if (windows) return win.CreateEventW(null, 1, 0, null) orelse error.SystemResources;
    return @intCast(try check(linux.epoll_create1(linux.EPOLL.CLOEXEC)));
}

/// Frees readiness handle `h` (`readyInit`'s): the epoll fd, the Windows
/// event; `no_handle` nothing. After `wakeClose`, which may share it.
pub fn readyClose(h: Handle) void {
    if (windows) {
        if (h) |e| _ = win.CloseHandle(e);
        return;
    }
    if (h >= 0) _ = linux.close(h);
}

/// A poll starts: what came before it is handled now (Windows: the
/// event cleared; epoll is level-triggered, nothing to do).
pub fn reset(h: Handle) void {
    if (windows) if (h) |e| {
        _ = win.ResetEvent(e);
    };
}

/// `fd` (the listener, or a new client) wakes the loop when it has input.
pub fn watch(h: Handle, fd: Fd) ListenError!void {
    if (windows) {
        if (win.WSAEventSelect(fd, h, win.FD_READ | win.FD_ACCEPT | win.FD_CLOSE) != 0) return error.SystemResources;
        return;
    }
    var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .fd = fd } };
    _ = try check(linux.epoll_ctl(h, linux.EPOLL.CTL_ADD, fd, &ev));
}

/// `fd` wakes the loop no more.
pub fn unwatch(h: Handle, fd: Fd) void {
    if (windows) {
        _ = win.WSAEventSelect(fd, h, 0);
        return;
    }
    _ = linux.epoll_ctl(h, linux.EPOLL.CTL_DEL, fd, null);
}

/// What wakes the loop for a client: input until its end, room while
/// replies wait.
pub fn rewatch(h: Handle, fd: Fd, input: bool, room: bool) void {
    if (windows) {
        var mask: i32 = win.FD_CLOSE;
        if (input) mask |= win.FD_READ;
        if (room) mask |= win.FD_WRITE;
        _ = win.WSAEventSelect(fd, h, mask);
        return;
    }
    var events: u32 = if (input) linux.EPOLL.IN else 0;
    if (room) events |= linux.EPOLL.OUT;
    var ev: linux.epoll_event = .{ .events = events, .data = .{ .fd = fd } };
    _ = linux.epoll_ctl(h, linux.EPOLL.CTL_MOD, fd, &ev);
}

/// What log rings write to wake the loop: on Linux an eventfd in the
/// epoll set; on Windows the readiness event itself. `no_handle` when
/// none could be made (lines from other threads then wait for the loop).
pub fn wakeInit(ready: Handle) Handle {
    if (windows) return ready;
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return -1;
    const fd: linux.fd_t = @intCast(rc);
    watch(ready, fd) catch {
        _ = linux.close(fd);
        return -1;
    };
    return fd;
}

/// Frees `wakeInit`'s handle: Linux's eventfd; on Windows nothing, the
/// handle being the readiness event `readyClose` frees.
pub fn wakeClose(wake: Handle) void {
    if (windows) return; // the readiness event's, closed with it
    if (wake >= 0) _ = linux.close(wake);
}

/// Wakes the loop (a log ring, from any thread).
pub fn signal(wake: Handle) void {
    if (windows) {
        if (wake) |e| _ = win.SetEvent(e);
        return;
    }
    if (wake < 0) return;
    const one: u64 = 1;
    _ = linux.write(wake, std.mem.asBytes(&one), 8);
}

/// The wake was heard: an eventfd drained (Windows: `reset` did it).
pub fn drain(wake: Handle) void {
    if (windows) return;
    if (wake < 0) return;
    var n: u64 = 0;
    _ = linux.read(wake, std.mem.asBytes(&n), 8); // nonblocking
}

fn check(rc: usize) ListenError!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .ADDRINUSE => error.AddressInUse,
        .ACCES, .PERM => error.AccessDenied,
        .NOMEM, .NOBUFS, .MFILE, .NFILE => error.SystemResources,
        .NAMETOOLONG => error.NameTooLong,
        else => error.Unexpected,
    };
}

/// Winsock and the kernel32 calls it needs.
const win = struct {
    const HANDLE = *anyopaque;
    const WSAEWOULDBLOCK = 10035;
    const WSAECONNREFUSED = 10061;
    const WSAEMFILE = 10024;
    const WSAENOBUFS = 10055;
    const WSAEADDRINUSE = 10048;
    const WSAEACCES = 10013;
    const FD_READ = 0x01;
    const FD_WRITE = 0x02;
    const FD_ACCEPT = 0x08;
    const FD_CLOSE = 0x20;
    const FIONBIO: i32 = @bitCast(@as(u32, 0x8004667E));
    const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFFFFFF;

    extern "ws2_32" fn WSAStartup(version: u16, data: *[512]u8) callconv(.winapi) i32;
    extern "ws2_32" fn socket(af: i32, kind: i32, protocol: i32) callconv(.winapi) usize;
    extern "ws2_32" fn bind(s: usize, addr: *const anyopaque, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(s: usize, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(s: usize, addr: ?*anyopaque, len: ?*i32) callconv(.winapi) usize;
    extern "ws2_32" fn connect(s: usize, addr: *const anyopaque, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
    extern "ws2_32" fn ioctlsocket(s: usize, cmd: i32, arg: *u32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn WSAEventSelect(s: usize, event: ?HANDLE, mask: i32) callconv(.winapi) i32;
    extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual: c_int, initial: c_int, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetEvent(HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn ResetEvent(HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    const WSAPOLLFD = extern struct { fd: usize, events: i16, revents: i16 };
    const POLLRDNORM: i16 = 0x0100;
    const POLLWRNORM: i16 = 0x0010;
    extern "ws2_32" fn WSAPoll(fds: [*]WSAPOLLFD, n: u32, timeout: i32) callconv(.winapi) i32;

    var started: std.atomic.Value(bool) = .init(false);

    fn startup() ListenError!void {
        if (started.load(.acquire)) return;
        var data: [512]u8 = undefined;
        if (WSAStartup(0x0202, &data) != 0) return error.SystemResources;
        started.store(true, .release);
    }

    fn wide(buf: *[max_path + 1]u16, path: []const u8) ListenError![*:0]const u16 {
        return acl.wide(buf, path) orelse error.NameTooLong;
    }

    fn unlink(path: [:0]const u8) void {
        var buf: [max_path + 1]u16 = undefined;
        _ = DeleteFileW(wide(&buf, path) catch return);
    }

    fn listenAt(path: [:0]const u8, addr: *const SockaddrUn) ListenError!usize {
        try startup();
        var buf: [max_path + 1]u16 = undefined;
        const w = try wide(&buf, path);
        if (GetFileAttributesW(w) != INVALID_FILE_ATTRIBUTES) {
            // There: a live server takes a connection, a stale socket
            // (or a file) refuses it.
            const probe = socket(1, 1, 0);
            if (probe == no_fd) return error.SystemResources;
            defer _ = closesocket(probe);
            if (connect(probe, addr, @sizeOf(SockaddrUn)) == 0 or WSAGetLastError() != WSAECONNREFUSED) return error.AddressInUse;
            if (DeleteFileW(w) == 0) return error.AddressInUse;
        }
        const s = socket(1, 1, 0); // AF_UNIX, SOCK_STREAM
        if (s == no_fd) return error.SystemResources;
        errdefer _ = closesocket(s);
        if (bind(s, addr, @sizeOf(SockaddrUn)) != 0) return switch (WSAGetLastError()) {
            WSAEADDRINUSE => error.AddressInUse,
            WSAEACCES => error.AccessDenied,
            else => error.Unexpected,
        };
        errdefer _ = DeleteFileW(w);
        try acl.ownerOnly(w, .{});
        if (listen(s, 4) != 0) return error.Unexpected;
        var on: u32 = 1;
        if (ioctlsocket(s, FIONBIO, &on) != 0) return error.Unexpected;
        return s;
    }
};

/// #1067: a tool's connection to an app's debug server (`zui`, `zui-mcp`), on Linux and Windows: nonblocking, each
/// wait to a deadline (ms on `nowMs`'s clock), so an app that stops reading can't hold a tool.
pub const Client = struct {
    fd: Fd,

    pub const Error = error{ TimedOut, DebugServerGone };

    /// Connected to `path` by `deadline`. Windows connects at once or not at all (`ponytail:` no wait for a full
    /// backlog there).
    pub fn connect(path: []const u8, deadline: i64) Error!Client {
        const addr = addrOf(path) catch return error.DebugServerGone;
        if (windows) {
            win.startup() catch return error.DebugServerGone;
            const s = win.socket(1, 1, 0);
            if (s == no_fd) return error.DebugServerGone;
            errdefer _ = win.closesocket(s);
            if (win.connect(s, &addr, @sizeOf(SockaddrUn)) != 0) return error.DebugServerGone;
            var on: u32 = 1;
            if (win.ioctlsocket(s, win.FIONBIO, &on) != 0) return error.DebugServerGone;
            return .{ .fd = s };
        }
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.errno(rc) != .SUCCESS) return error.DebugServerGone;
        const c: Client = .{ .fd = @intCast(rc) };
        errdefer c.close();
        while (true) switch (linux.errno(linux.connect(c.fd, @ptrCast(&addr), @sizeOf(SockaddrUn)))) {
            .SUCCESS => break,
            .INTR => {},
            .AGAIN => try c.waitFor(true, deadline), // its backlog is full
            else => return error.DebugServerGone,
        };
        return c;
    }

    pub fn close(c: Client) void {
        sock_close(c.fd);
    }

    /// All of `bytes` sent by `deadline`.
    pub fn writeAll(c: Client, bytes: []const u8, deadline: i64) Error!void {
        var done: usize = 0;
        while (done < bytes.len) switch (send(c.fd, bytes[done..])) {
            .bytes => |n| done += n,
            .again => try c.waitFor(true, deadline),
            .failed => return error.DebugServerGone,
        };
    }

    /// What came, into `buf`, waiting until `deadline` (null: for as long as it takes); 0 once the app hung up.
    pub fn read(c: Client, buf: []u8, deadline: ?i64) Error!usize {
        // Review of #1078: past it, even with bytes waiting (an app sending lines but never the reply).
        while (true) switch (if (deadline != null and nowMs() >= deadline.?) return error.TimedOut else recv(c.fd, buf)) {
            .bytes => |n| return n,
            .eof => return 0,
            .again => try c.waitFor(false, deadline),
            .failed => return error.DebugServerGone,
        };
    }

    fn waitFor(c: Client, out: bool, deadline: ?i64) Error!void {
        while (true) {
            const left: i32 = if (deadline) |d| @intCast(std.math.clamp(d - nowMs(), 0, std.math.maxInt(i32))) else -1;
            if (left == 0) return error.TimedOut;
            if (windows) {
                var pfd = [_]win.WSAPOLLFD{.{ .fd = c.fd, .events = if (out) win.POLLWRNORM else win.POLLRDNORM, .revents = 0 }};
                const ready = win.WSAPoll(&pfd, 1, left);
                if (ready < 0) return error.DebugServerGone;
                if (ready > 0) return;
                continue;
            }
            var pfd = [_]linux.pollfd{.{ .fd = c.fd, .events = if (out) linux.POLL.OUT else linux.POLL.IN, .revents = 0 }};
            const ready = linux.poll(&pfd, 1, left);
            switch (linux.errno(ready)) {
                .SUCCESS => if (ready > 0) return,
                .INTR => {},
                else => return error.DebugServerGone,
            }
        }
    }
};

const sock_close = close;

/// The monotonic clock in ms: `Client`'s deadlines.
pub fn nowMs() i64 {
    if (windows) return @intCast(win.GetTickCount64());
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

/// Test-only: a client connected to `path`; its reads never block.
pub fn testConnect(path: []const u8) !Fd {
    const addr = try addrOf(path);
    if (windows) {
        try win.startup();
        const s = win.socket(1, 1, 0);
        if (s == no_fd) return error.SystemResources;
        if (win.connect(s, &addr, @sizeOf(SockaddrUn)) != 0) {
            _ = win.closesocket(s);
            return error.ConnectionRefused;
        }
        var on: u32 = 1; // as Linux's MSG_DONTWAIT reads: never blocking a test
        _ = win.ioctlsocket(s, win.FIONBIO, &on);
        return s;
    }
    const fd: linux.fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    errdefer _ = linux.close(fd);
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(SockaddrUn))) != .SUCCESS) return error.ConnectionRefused;
    return fd;
}

const testing = std.testing;

fn tempSocket(tmp: *testing.TmpDir, buf: *[max_path + 1]u8) ![:0]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &dir_buf);
    return std.fmt.bufPrintSentinel(buf, "{s}{c}t.sock", .{ dir_buf[0..n], std.fs.path.sep }, 0) catch error.NameTooLong;
}

test "#467: a client connects, sends and is answered without blocking; a live socket kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [max_path + 1]u8 = undefined;
    const path = tempSocket(&tmp, &path_buf) catch return error.SkipZigTest; // a temp dir past sun_path
    const l = try listenAt(path);
    defer {
        close(l);
        unlink(path);
    }
    const ready = try readyInit();
    defer readyClose(ready);
    try watch(ready, l);
    try testing.expect(accept(l) == .none);
    const c = try testConnect(path);
    defer close(c);
    // Accepted once it's there (Windows may take a moment to queue it).
    var got: ?Fd = null;
    var tries: usize = 0;
    while (got == null and tries < 1000) : (tries += 1) switch (accept(l)) {
        .fd => |fd| got = fd,
        else => std.Thread.yield() catch {},
    };
    const s = got orelse return error.NotAccepted;
    defer close(s);
    try watch(ready, s);
    try testing.expect(send(c, "{\"id\":1}\n") == .bytes);
    var buf: [64]u8 = undefined;
    var read: usize = 0;
    tries = 0;
    while (read < 9 and tries < 1000) : (tries += 1) switch (recv(s, buf[read..])) {
        .bytes => |n| read += n,
        .again => std.Thread.yield() catch {},
        else => return error.RecvFailed,
    };
    try testing.expectEqualStrings("{\"id\":1}\n", buf[0..read]);
    try testing.expect(recv(s, &buf) == .again);
    try testing.expect(send(s, "ok\n") == .bytes);
    reset(ready);
    rewatch(ready, s, true, false);
    unwatch(ready, s);
    try testing.expectError(error.AddressInUse, listenAt(path)); // a live one stays (its probe queued, last)
}

test "#467: the wake handle wakes from another thread" {
    const ready = try readyInit();
    defer readyClose(ready);
    const wake = wakeInit(ready);
    defer wakeClose(wake);
    if (wake == no_handle) return error.SkipZigTest;
    const t = try std.Thread.spawn(.{}, signal, .{wake});
    t.join();
    drain(wake);
    reset(ready);
}

test "#467: a socket left by a crash (nobody listening) is replaced" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [max_path + 1]u8 = undefined;
    const path = tempSocket(&tmp, &path_buf) catch return error.SkipZigTest;
    close(try listenAt(path)); // its file stays: stale
    const l = try listenAt(path);
    close(l);
    unlink(path);
}

test "#1067: a tool's client connects, writes and reads its answer to a deadline; one past it TimedOut, none listening gone" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [max_path + 1]u8 = undefined;
    const path = tempSocket(&tmp, &path_buf) catch return error.SkipZigTest;
    const l = try listenAt(path);
    defer {
        close(l);
        unlink(path);
    }
    const c = try Client.connect(path, nowMs() + 2000);
    defer c.close();
    var server: Fd = no_fd;
    var tries: usize = 0;
    while (server == no_fd and tries < 1000) : (tries += 1) switch (accept(l)) {
        .fd => |fd| server = fd,
        else => testing.io.sleep(.fromMilliseconds(1), .awake) catch {},
    };
    try testing.expect(server != no_fd);
    defer close(server);
    try c.writeAll("ping\n", nowMs() + 2000);
    var buf: [16]u8 = undefined;
    var got: usize = 0;
    tries = 0;
    while (got < 5 and tries < 1000) : (tries += 1) switch (recv(server, buf[got..])) {
        .bytes => |n| got += n,
        else => testing.io.sleep(.fromMilliseconds(1), .awake) catch {},
    };
    try testing.expectEqualStrings("ping\n", buf[0..got]);
    try testing.expectError(error.TimedOut, c.read(&buf, nowMs() + 30));
    _ = send(server, "pong");
    try testing.expectEqualStrings("pong", buf[0..try c.read(&buf, nowMs() + 2000)]);
    close(server);
    server = no_fd;
    try testing.expectEqual(0, try c.read(&buf, nowMs() + 2000));
    unlink(path);
    try testing.expectError(error.DebugServerGone, Client.connect(path, nowMs() + 100));
}
