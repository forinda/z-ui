// SPDX-License-Identifier: MIT

//! Running zui apps found by their debug sockets (#944), as `adb devices`
//! lists devices: each app's debug server listens at
//! `$XDG_RUNTIME_DIR/zui/<app-id>-<pid>.sock`, in a directory only the
//! user can enter (0700), the socket only the user can open (0600).
//!
//! The runtime directory is the user's (XDG Base Directory spec: owned by
//! the user, 0700, on a local file system); without one there's no
//! socket, never one in `/tmp`. The `zui` directory in it is made 0700,
//! and refused when it isn't ours, isn't a directory, is a link or lets
//! anyone else in.
//!
//! What a listing finds is untrusted: names that aren't `<app-id>-<pid>
//! .sock` (an app id of `[A-Za-z0-9._-]`, 1 to `max_app_id` bytes; a pid
//! of 1 to 10 digits) are passed over, so is anything not a socket of the
//! user's (looked at without following links); a socket whose pid is
//! gone is removed, and nothing else ever is.
//! Spec: XDG Base Directory (`XDG_RUNTIME_DIR`),
//! https://specifications.freedesktop.org/basedir-spec/latest/; unix(7);
//! kill(2) (signal 0: is the pid there).
// ponytail: a pid reused by another process keeps a dead app's socket
// listed until that process goes (a connect probe per socket if that
// shows); Linux only (off Linux: nothing found, no directory).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const log = std.log.scoped(.core);

/// Most apps a listing gives.
pub const max_found = 64;
/// Longest app id in a socket's name; longer ones are cut.
pub const max_app_id = 64;
/// Most directory entries a listing looks at.
pub const max_scan = 1024;
/// A Unix socket path's room, its nul included (`sockaddr_un.sun_path`).
pub const max_path = 108;

/// A running app's socket.
pub const Found = struct {
    path_buf: [max_path]u8 = undefined,
    path_len: usize = 0,
    app_id_buf: [max_app_id]u8 = undefined,
    app_id_len: usize = 0,
    pid: i32 = 0,

    /// The socket's path.
    pub fn path(f: *const Found) []const u8 {
        return f.path_buf[0..f.path_len];
    }

    /// The app id its name gives.
    pub fn appId(f: *const Found) []const u8 {
        return f.app_id_buf[0..f.app_id_len];
    }

    fn lessThan(_: void, a: Found, b: Found) bool {
        return switch (std.mem.order(u8, a.appId(), b.appId())) {
            .lt => true,
            .gt => false,
            .eq => a.pid < b.pid,
        };
    }
};

/// `$XDG_RUNTIME_DIR` when set to an absolute path, else null.
pub fn runtimeDir(env: *const std.process.Environ.Map) ?[]const u8 {
    const dir = env.get("XDG_RUNTIME_DIR") orelse return null;
    if (dir.len == 0 or dir[0] != '/') return null;
    return dir;
}

fn allowed(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
}

/// `id` as a socket's name has it: bytes outside `[A-Za-z0-9._-]` as
/// `_`, cut at `max_app_id`; empty, the program's name
/// (`/proc/self/comm`) the same way, else "zui".
pub fn appIdOf(buf: *[max_app_id]u8, id: []const u8) []const u8 {
    if (id.len > 0) return clean(buf, id);
    var comm: [max_app_id]u8 = undefined;
    const name = programName(&comm);
    if (name.len > 0) return clean(buf, name);
    @memcpy(buf[0..3], "zui");
    return buf[0..3];
}

fn clean(buf: *[max_app_id]u8, id: []const u8) []const u8 {
    const n = @min(id.len, max_app_id);
    for (id[0..n], buf[0..n]) |c, *o| o.* = if (allowed(c)) c else '_';
    return buf[0..n];
}

/// The program's name, from `/proc/self/comm` (Linux); empty elsewhere
/// or unread.
fn programName(buf: *[max_app_id]u8) []const u8 {
    if (builtin.os.tag != .linux) return "";
    const rc = linux.openat(linux.AT.FDCWD, "/proc/self/comm", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return "";
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const got = linux.read(fd, buf, buf.len);
    if (linux.errno(got) != .SUCCESS) return "";
    return std.mem.trimEnd(u8, buf[0..got], "\n");
}

/// `<runtime>/zui/<app id>-<pid>.sock` in `buf` (`app_id` through
/// `appIdOf`'s cleaning, not its fallback: empty is "zui"); past a
/// socket path's room `NameTooLong`.
pub fn socketPath(buf: *[max_path]u8, runtime: []const u8, app_id: []const u8, pid: i32) error{NameTooLong}![:0]const u8 {
    var id_buf: [max_app_id]u8 = undefined;
    const id = if (app_id.len == 0) "zui" else clean(&id_buf, app_id);
    return std.fmt.bufPrintSentinel(buf, "{s}/zui/{s}-{d}.sock", .{ runtime, id, pid }, 0) catch error.NameTooLong;
}

/// The name `parseName` reads: app id and pid.
pub const Name = struct { app_id: []const u8, pid: i32 };

/// A socket's name read back: `<app id>-<pid>.sock`, else null.
pub fn parseName(name: []const u8) ?Name {
    const stem = if (std.mem.endsWith(u8, name, ".sock")) name[0 .. name.len - 5] else return null;
    const dash = std.mem.lastIndexOfScalar(u8, stem, '-') orelse return null;
    const id = stem[0..dash];
    const digits = stem[dash + 1 ..];
    if (id.len == 0 or id.len > max_app_id) return null;
    for (id) |c| if (!allowed(c)) return null;
    if (digits.len == 0 or digits.len > 10) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    const pid = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (pid == 0 or pid > std.math.maxInt(i32)) return null;
    return .{ .app_id = id, .pid = @intCast(pid) };
}

/// Why `ensureDir` refused.
pub const DirError = error{ AccessDenied, NameTooLong, Unexpected };

/// Makes `<runtime>/zui` (0700) if it isn't there; one that is must be
/// a directory (not a link to one) of ours that no one else may enter
/// (no group or other bits), else `AccessDenied`; so too a runtime
/// directory not ours or that others may write in.
pub fn ensureDir(runtime: []const u8) DirError!void {
    if (builtin.os.tag != .linux) return error.AccessDenied;
    if (!runtimeOk(runtime)) return error.AccessDenied;
    var buf: [max_path]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&buf, "{s}/zui", .{runtime}, 0) catch return error.NameTooLong;
    switch (linux.errno(linux.mkdirat(linux.AT.FDCWD, dir, 0o700))) {
        .SUCCESS, .EXIST => {},
        .ACCES, .PERM, .ROFS, .NOENT, .NOTDIR => return error.AccessDenied,
        .NAMETOOLONG => return error.NameTooLong,
        else => return error.Unexpected,
    }
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, dir, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st)) != .SUCCESS) return error.AccessDenied;
    if (!ours(st, linux.S.IFDIR) or st.mode & 0o077 != 0) return error.AccessDenied;
}

/// The runtime directory is a directory of ours no one else may write
/// in (the spec says 0700; group or other write would let another user
/// swap `zui` for theirs).
fn runtimeOk(runtime: []const u8) bool {
    var buf: [max_path]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{runtime}, 0) catch return false;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .TYPE = true, .MODE = true, .UID = true }, &st)) != .SUCCESS) return false;
    return ours(st, linux.S.IFDIR) and st.mode & 0o022 == 0;
}

/// `st` is of kind `kind` (`S.IFDIR`, `S.IFSOCK`) and the user's.
fn ours(st: linux.Statx, kind: u32) bool {
    return st.mode & linux.S.IFMT == kind and st.uid == linux.getuid();
}

/// The running apps' sockets in `<runtime>/zui`, into `out` (at most
/// `max_found` matter), sorted by app id then pid: how many. Sockets of
/// gone pids are removed. A directory that isn't ours, a link, open to
/// others or not there: none (a runtime directory as `ensureDir` wants it
/// too).
pub fn list(runtime: []const u8, out: []Found) usize {
    if (builtin.os.tag != .linux) return 0;
    if (!runtimeOk(runtime)) return 0;
    var buf: [max_path]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&buf, "{s}/zui", .{runtime}, 0) catch return 0;
    const rc = linux.openat(linux.AT.FDCWD, dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return 0;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .UID = true }, &st)) != .SUCCESS) return 0;
    if (!ours(st, linux.S.IFDIR) or st.mode & 0o077 != 0) {
        log.info("debug sockets: {s} isn't the user's alone: not listed", .{dir});
        return 0;
    }
    var n: usize = 0;
    var scanned: usize = 0;
    var ents: [4096]u8 align(@alignOf(linux.dirent64)) = undefined;
    scan: while (true) {
        const got = linux.getdents64(fd, &ents, ents.len);
        if (linux.errno(got) != .SUCCESS or got == 0) break;
        var at: usize = 0;
        while (at < got) {
            const e: *align(1) const linux.dirent64 = @ptrCast(&ents[at]);
            const reclen = e.reclen;
            if (reclen < @offsetOf(linux.dirent64, "name") or at + reclen > got) break :scan;
            const raw = ents[at + @offsetOf(linux.dirent64, "name") .. at + reclen];
            at += reclen;
            scanned += 1;
            if (scanned > max_scan) break :scan;
            const name = raw[0 .. std.mem.indexOfScalar(u8, raw, 0) orelse continue];
            const parsed = parseName(name) orelse continue;
            var name_buf: [256]u8 = undefined;
            const name_z = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{name}, 0) catch continue;
            var est: linux.Statx = undefined;
            if (linux.errno(linux.statx(fd, name_z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .UID = true }, &est)) != .SUCCESS) continue;
            if (!ours(est, linux.S.IFSOCK)) continue;
            if (linux.errno(linux.syscall2(.kill, @as(u32, @bitCast(parsed.pid)), 0)) == .SRCH) {
                _ = linux.unlinkat(fd, name_z, 0); // a socket of ours its app left
                continue;
            }
            if (n == out.len or n == max_found) continue;
            var f: Found = .{ .pid = parsed.pid };
            const p = std.fmt.bufPrint(&f.path_buf, "{s}/{s}", .{ dir, name }) catch continue;
            f.path_len = p.len;
            @memcpy(f.app_id_buf[0..parsed.app_id.len], parsed.app_id);
            f.app_id_len = parsed.app_id.len;
            out[n] = f;
            n += 1;
        }
    }
    std.mem.sort(Found, out[0..n], {}, Found.lessThan);
    return n;
}

const testing = std.testing;

/// A runtime directory of a test's own, 0700, removed by `deinit`.
pub const TestRuntime = struct {
    buf: [64]u8 = undefined,
    path: [:0]const u8 = "",

    var counter: std.atomic.Value(u32) = .init(0);

    pub fn init(t: *TestRuntime) !void {
        const n = counter.fetchAdd(1, .monotonic);
        t.path = try std.fmt.bufPrintSentinel(&t.buf, "/tmp/zui-rt-{d}-{d}", .{ linux.getpid(), n }, 0);
        if (linux.errno(linux.mkdirat(linux.AT.FDCWD, t.path, 0o700)) != .SUCCESS) return error.TestUnexpectedResult;
    }

    /// Removes what's in it (and `zui` in it), then it.
    pub fn deinit(t: *TestRuntime) void {
        var buf: [max_path]u8 = undefined;
        const zui = std.fmt.bufPrintSentinel(&buf, "{s}/zui", .{t.path}, 0) catch return;
        empty(zui);
        _ = linux.unlinkat(linux.AT.FDCWD, zui, linux.AT.REMOVEDIR);
        _ = linux.unlinkat(linux.AT.FDCWD, zui, 0); // a link or file put there
        empty(t.path);
        _ = linux.unlinkat(linux.AT.FDCWD, t.path, linux.AT.REMOVEDIR);
    }

    fn empty(dir: [:0]const u8) void {
        const rc = linux.openat(linux.AT.FDCWD, dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var ents: [4096]u8 align(@alignOf(linux.dirent64)) = undefined;
        while (true) {
            const got = linux.getdents64(fd, &ents, ents.len);
            if (linux.errno(got) != .SUCCESS or got == 0) break;
            var at: usize = 0;
            while (at < got) {
                const e: *align(1) const linux.dirent64 = @ptrCast(&ents[at]);
                const raw = ents[at + @offsetOf(linux.dirent64, "name") .. at + e.reclen];
                at += e.reclen;
                const name = raw[0 .. std.mem.indexOfScalar(u8, raw, 0) orelse continue];
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, "zui")) continue;
                var nb: [256]u8 = undefined;
                const z = std.fmt.bufPrintSentinel(&nb, "{s}", .{name}, 0) catch continue;
                _ = linux.unlinkat(fd, z, 0);
            }
        }
    }

    /// `<it>/<rel>`.
    pub fn sub(t: *const TestRuntime, buf: *[max_path]u8, rel: []const u8) ![:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ t.path, rel }, 0);
    }
};

/// A socket bound at `path` (listening when `live`); its fd.
fn bindAt(path: [:0]const u8, live: bool) !linux.fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const fd: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.TestUnexpectedResult;
    if (live) _ = linux.listen(fd, 1);
    return fd;
}

fn exists(path: [:0]const u8) bool {
    var st: linux.Statx = undefined;
    return linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .SUCCESS;
}

/// A pid no process has: a child reaped.
fn deadPid() !i32 {
    // The highest pid the kernel could give is far above what's in use;
    // one that isn't there (ESRCH) will do.
    var pid: i32 = std.math.maxInt(i32) - 1;
    while (linux.errno(linux.syscall2(.kill, @as(u32, @bitCast(pid)), 0)) != .SRCH) pid -= 1;
    return pid;
}

test "#944: socketPath names <runtime>/zui/<app id>-<pid>.sock, the id cleaned and cut; too long NameTooLong" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buf: [max_path]u8 = undefined;
    try testing.expectEqualStrings("/run/user/1000/zui/org.example.Edit-42.sock", try socketPath(&buf, "/run/user/1000", "org.example.Edit", 42));
    try testing.expectEqualStrings("/r/zui/a_b__c-7.sock", try socketPath(&buf, "/r", "a/b  c", 7));
    try testing.expectEqualStrings("/r/zui/zui-7.sock", try socketPath(&buf, "/r", "", 7));
    const long: [100]u8 = @splat('x');
    const p = try socketPath(&buf, "/r", &long, 7);
    try testing.expectEqual(max_app_id, parseName(p["/r/zui/".len..]).?.app_id.len);
    const deep: [80]u8 = @splat('d');
    try testing.expectError(error.NameTooLong, socketPath(&buf, &deep, &long, 7));
}

test "#944: parseName reads only <app id>-<pid>.sock" {
    const long_name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-1.sock";
    try testing.expectEqualDeep(Name{ .app_id = "org.ex-ample", .pid = 12 }, parseName("org.ex-ample-12.sock").?);
    for ([_][]const u8{ "x-12", "-12.sock", "x-.sock", "x-0.sock", "x-12345678901.sock", "x-4294967295.sock", "x y-1.sock", "x-1a.sock", "a/b-1.sock", long_name, ".sock", "", "x-+1.sock" }) |bad| {
        try testing.expectEqual(null, parseName(bad));
    }
}

test "#944: runtimeDir is XDG_RUNTIME_DIR only when absolute" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(null, runtimeDir(&env));
    try env.put("XDG_RUNTIME_DIR", "run/user");
    try testing.expectEqual(null, runtimeDir(&env));
    try env.put("XDG_RUNTIME_DIR", "");
    try testing.expectEqual(null, runtimeDir(&env));
    try env.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try testing.expectEqualStrings("/run/user/1000", runtimeDir(&env).?);
}

test "#944: appIdOf cleans the app's id; none: the program's name" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buf: [max_app_id]u8 = undefined;
    try testing.expectEqualStrings("org.example.App", appIdOf(&buf, "org.example.App"));
    try testing.expectEqualStrings("a_b", appIdOf(&buf, "a\nb"));
    const own = appIdOf(&buf, "");
    try testing.expect(own.len > 0);
    for (own) |c| try testing.expect(allowed(c));
}

test "#944: ensureDir makes zui 0700; refuses one open to others, a link, a file" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var rt: TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    var buf: [max_path]u8 = undefined;
    const dir = try rt.sub(&buf, "zui");
    try ensureDir(rt.path);
    var st: linux.Statx = undefined;
    try testing.expectEqual(0, linux.statx(linux.AT.FDCWD, dir, 0, .{ .MODE = true }, &st));
    try testing.expectEqual(0o700, st.mode & 0o777);
    try ensureDir(rt.path); // there already: fine

    _ = linux.fchmodat(linux.AT.FDCWD, dir, 0o755);
    try testing.expectError(error.AccessDenied, ensureDir(rt.path));
    _ = linux.unlinkat(linux.AT.FDCWD, dir, linux.AT.REMOVEDIR);

    // A link to a directory of ours, 0700 too: still refused.
    var tbuf: [max_path]u8 = undefined;
    const target = try rt.sub(&tbuf, "elsewhere");
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, target, 0o700)));
    defer _ = linux.unlinkat(linux.AT.FDCWD, target, linux.AT.REMOVEDIR);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.symlinkat(target, linux.AT.FDCWD, dir)));
    try testing.expectError(error.AccessDenied, ensureDir(rt.path));
    var sb: [max_path]u8 = undefined;
    const behind = try std.fmt.bufPrintSentinel(&sb, "{s}/org.a-{d}.sock", .{ target, linux.getpid() }, 0);
    const sfd = try bindAt(behind, true);
    defer _ = linux.close(sfd);
    defer _ = linux.unlinkat(linux.AT.FDCWD, behind, 0);
    var out: [max_found]Found = undefined;
    try testing.expectEqual(0, list(rt.path, &out)); // not listed through the link
    _ = linux.unlinkat(linux.AT.FDCWD, dir, 0);

    const fd: linux.fd_t = @intCast(linux.openat(linux.AT.FDCWD, dir, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600));
    _ = linux.close(fd);
    try testing.expectError(error.AccessDenied, ensureDir(rt.path));
}

test "#944: list finds live sockets sorted; removes a gone pid's; leaves files, links and other names" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var rt: TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    try ensureDir(rt.path);
    const me = linux.getpid();
    var b1: [max_path]u8 = undefined;
    var b2: [max_path]u8 = undefined;
    var b3: [max_path]u8 = undefined;
    var b4: [max_path]u8 = undefined;
    var b5: [max_path]u8 = undefined;
    var b6: [max_path]u8 = undefined;
    const live_b = try socketPath(&b1, rt.path, "org.b", me);
    const live_a = try socketPath(&b2, rt.path, "org.a", me);
    const stale = try socketPath(&b3, rt.path, "org.c", try deadPid());
    const junk = try rt.sub(&b4, "zui/not a socket name.sock");
    const file = try socketPath(&b5, rt.path, "org.file", me);
    const link = try socketPath(&b6, rt.path, "org.link", me);
    var b7: [max_path]u8 = undefined;
    var b8: [max_path]u8 = undefined;
    var b9: [max_path]u8 = undefined;
    const init_a = try socketPath(&b7, rt.path, "org.a", 1); // pid 1 is there (not ours to signal: still there)
    const live_d = try socketPath(&b8, rt.path, "org.d", me);
    const live_c = try socketPath(&b9, rt.path, "org.c", me);
    const fds = [_]linux.fd_t{ try bindAt(live_d, true), try bindAt(live_b, true), try bindAt(init_a, true), try bindAt(live_c, true), try bindAt(live_a, true), try bindAt(stale, false), try bindAt(junk, false) };
    defer for (fds) |fd| {
        _ = linux.close(fd);
    };
    _ = linux.close(@intCast(linux.openat(linux.AT.FDCWD, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600)));
    try testing.expectEqual(.SUCCESS, linux.errno(linux.symlinkat(live_a, linux.AT.FDCWD, link)));

    var out: [max_found]Found = undefined;
    const n = list(rt.path, &out);
    try testing.expectEqual(5, n);
    try testing.expectEqualStrings(init_a, out[0].path());
    try testing.expectEqual(1, out[0].pid);
    try testing.expectEqualStrings("org.a", out[1].appId());
    try testing.expectEqualStrings(live_a, out[1].path());
    try testing.expectEqual(me, out[1].pid);
    for ([_][]const u8{ "org.b", "org.c", "org.d" }, out[2..5]) |id, f| try testing.expectEqualStrings(id, f.appId());
    try testing.expect(!exists(stale));
    try testing.expect(exists(junk) and exists(file) and exists(link));

    // Room for one: one.
    try testing.expectEqual(1, list(rt.path, out[0..1]));
}

test "#944: a runtime directory others may write in: no zui directory made, none listed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var rt: TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    try ensureDir(rt.path);
    var b: [max_path]u8 = undefined;
    const fd = try bindAt(try socketPath(&b, rt.path, "org.a", linux.getpid()), true);
    defer _ = linux.close(fd);
    _ = linux.fchmodat(linux.AT.FDCWD, rt.path, 0o730);
    defer _ = linux.fchmodat(linux.AT.FDCWD, rt.path, 0o700);
    try testing.expectError(error.AccessDenied, ensureDir(rt.path));
    var out: [max_found]Found = undefined;
    try testing.expectEqual(0, list(rt.path, &out));
    _ = linux.fchmodat(linux.AT.FDCWD, rt.path, 0o711); // others may enter, not write: fine
    try ensureDir(rt.path);
    try testing.expectEqual(1, list(rt.path, &out));
}

test "#944: a zui directory open to others is not listed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var rt: TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    try ensureDir(rt.path);
    var b: [max_path]u8 = undefined;
    const fd = try bindAt(try socketPath(&b, rt.path, "org.a", linux.getpid()), true);
    defer _ = linux.close(fd);
    var out: [max_found]Found = undefined;
    try testing.expectEqual(1, list(rt.path, &out));
    var db: [max_path]u8 = undefined;
    _ = linux.fchmodat(linux.AT.FDCWD, try rt.sub(&db, "zui"), 0o750);
    try testing.expectEqual(0, list(rt.path, &out));
}
