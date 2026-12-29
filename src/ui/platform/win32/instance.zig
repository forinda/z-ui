// SPDX-License-Identifier: MIT

//! #1060: one instance of an app per user on Windows (`Ui.singleInstance`). The first launch makes a named pipe
//! for its app id (`\\.\pipe\zui-<user SID>-<app id>`, `FILE_FLAG_FIRST_PIPE_INSTANCE`, a DACL of the user
//! alone, local clients only); a second finds it taken, checks the pipe's server runs as the same user, lets it
//! come to the front (`AllowSetForegroundWindow`) and hands it its files and links as the Linux launch does: an
//! `org.freedesktop.Application` `Open` (or `Activate`) call, the same D-Bus message bytes, read by the first
//! through `application.readFor` (untrusted: `wire.decode`'s checks, `application`'s limits). The first answers
//! each with one byte. Paths travel as `file:///C:/...` URIs and come back as drive paths (`dialog.drivePath`).
//!
//! The first's server is a thread blocking on the pipe, its activations queued for `poll` and the loop woken.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/ipc/named-pipe-security-and-access-rights,
//! https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-createnamedpipew,
//! https://specifications.freedesktop.org/desktop-entry-spec/latest/dbus.html

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("../dbus/wire.zig");
const application = @import("../portal/application.zig");
const open_uri = @import("../portal/open_uri.zig");
const dialog = @import("dialog.zig");
const dragdrop = @import("dragdrop.zig");
const Waker = @import("../../core/wake.zig");

const log = std.log.scoped(.win32);

/// The longest hand-off message taken.
pub const max_message = 1 << 20;
/// How long a second launch waits for the first to answer, in ms.
pub const answer_ms = 5000;

/// A second launch's argument as the URI it hands on: a drive's path (made absolute before, by Windows) a
/// `file:///C:/...` URI; a link the app takes (`open_uri.check`'s, or one of its `schemes`) as it is. Anything
/// else (a share, a device) isn't handed on: false.
pub fn appendArg(gpa: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8, schemes: []const []const u8) error{OutOfMemory}!bool {
    if (dragdrop.isDrivePath(arg)) {
        try dragdrop.fileUri(gpa, out, arg);
        return true;
    }
    if (arg.len < 3 or std.mem.indexOfScalar(u8, arg, ':') == null) return false;
    if (application.isAppUri(arg, schemes)) {
        application.appendUriFor(gpa, out, "", arg, schemes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotAppUri => return false,
        };
        return true;
    }
    const kind = open_uri.check(arg) catch return false;
    if (kind == .file) return false; // a file link from the command line: a path's job
    try out.appendSlice(gpa, arg);
    return true;
}

/// A hand-off as one D-Bus method call: `Open` with `uris`, else `Activate`; `cwd` (a drive's path) as a
/// `/C:/...` path so the Linux reader takes it.
pub fn writeMessage(gpa: std.mem.Allocator, out: *std.ArrayList(u8), uris: []const []const u8, cwd: []const u8) error{OutOfMemory}!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var cwd_buf: [application.max_uri]u8 = undefined;
    const slashed: []const u8 = if (dragdrop.isDrivePath(cwd) and cwd.len < cwd_buf.len) blk: {
        cwd_buf[0] = '/';
        @memcpy(cwd_buf[1..][0..cwd.len], cwd);
        for (cwd_buf[1..][0..cwd.len]) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        break :blk cwd_buf[0 .. cwd.len + 1];
    } else "";
    var w: wire.Writer = .init(gpa, &body);
    const data: application.PlatformData = .{ .cwd = slashed };
    if (uris.len > 0) application.writeOpenWith(&w, uris, data) catch |e| return oom(e) else application.writePlatformDataWith(&w, data) catch |e| return oom(e);
    wire.encode(gpa, out, .{
        .header = .{ .kind = .method_call, .serial = 1, .fields = .{
            .path = "/",
            .interface = application.interface,
            .member = if (uris.len > 0) "Open" else "Activate",
            .signature = if (uris.len > 0) "asa{sv}" else "a{sv}",
        } },
        .body = body.items,
    }) catch |e| return oom(e);
}

fn oom(e: anyerror) error{OutOfMemory} {
    // The writer fails only for memory, or values past D-Bus' limits the callers keep within.
    if (e != error.OutOfMemory) log.info("a hand-off message couldn't be written: {t}", .{e});
    return error.OutOfMemory;
}

/// A hand-off message read (untrusted) into an `Activation` in `arena`: files as drive paths (others' paths
/// left out), links as they came, the cwd a drive's path or none.
pub fn readMessage(arena: std.mem.Allocator, bytes: []const u8, schemes: []const []const u8) (application.Error || error{Malformed})!application.Activation {
    if (bytes.len > max_message) return error.Malformed;
    const m = wire.decode(bytes) catch return error.Malformed;
    if (m.header.kind != .method_call) return error.Malformed;
    const iface = m.header.fields.interface orelse return error.Malformed;
    if (!std.mem.eql(u8, iface, application.interface)) return error.Malformed;
    var a = try application.readFor(arena, m, schemes);
    // Review: what the Windows hand-off never sends isn't taken: actions, the environment.
    if (a.kind == .action) return error.Malformed;
    a.environ = &.{};
    var files: std.ArrayList([]const u8) = .empty;
    for (a.files) |f| {
        if (f.len > 0 and f[0] == '/') {
            const copy = try arena.dupe(u8, f);
            if (dialog.drivePath(copy)) |p| try files.append(arena, p);
        } else try files.append(arena, f);
    }
    a.files = files.items;
    if (a.cwd.len > 0) a.cwd = dialog.drivePath(try arena.dupe(u8, a.cwd)) orelse "";
    return a;
}

const HANDLE = *anyopaque;
const invalid: usize = std.math.maxInt(usize);
const k32 = struct {
    extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open: u32, mode: u32, max: u32, out: u32, in: u32, timeout: u32, sa: ?*const SecurityAttributes) callconv(.winapi) usize;
    extern "kernel32" fn ConnectNamedPipe(pipe: HANDLE, ov: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn DisconnectNamedPipe(pipe: HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) usize;
    extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, len: u32, read: *u32, ov: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, len: u32, written: *u32, ov: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn PeekNamedPipe(h: HANDLE, buf: ?[*]u8, len: u32, read: ?*u32, avail: ?*u32, left: ?*u32) callconv(.winapi) i32;
    extern "kernel32" fn WaitNamedPipeW(name: [*:0]const u16, ms: u32) callconv(.winapi) i32;
    extern "kernel32" fn GetNamedPipeServerProcessId(pipe: HANDLE, pid: *u32) callconv(.winapi) i32;
    extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
    extern "kernel32" fn GetFullPathNameW(name: [*:0]const u16, len: u32, buf: [*]u16, file: ?*?[*:0]u16) callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentDirectoryW(len: u32, buf: [*]u16) callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    extern "advapi32" fn OpenProcessToken(process: HANDLE, access: u32, token: *HANDLE) callconv(.winapi) i32;
    extern "advapi32" fn GetTokenInformation(token: HANDLE, class: u32, info: *anyopaque, len: u32, ret: *u32) callconv(.winapi) i32;
    extern "advapi32" fn EqualSid(a: *anyopaque, b: *anyopaque) callconv(.winapi) i32;
    extern "advapi32" fn GetLengthSid(sid: *anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn ConvertSidToStringSidW(sid: *anyopaque, out: *?[*:0]u16) callconv(.winapi) i32;
    extern "advapi32" fn InitializeAcl(acl: *anyopaque, len: u32, revision: u32) callconv(.winapi) i32;
    extern "advapi32" fn AddAccessAllowedAce(acl: *anyopaque, revision: u32, mask: u32, sid: *anyopaque) callconv(.winapi) i32;
    extern "advapi32" fn InitializeSecurityDescriptor(sd: *anyopaque, revision: u32) callconv(.winapi) i32;
    extern "advapi32" fn SetSecurityDescriptorDacl(sd: *anyopaque, present: i32, acl: *anyopaque, defaulted: i32) callconv(.winapi) i32;
    extern "kernel32" fn LocalFree(p: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "advapi32" fn GetSidSubAuthorityCount(sid: *anyopaque) callconv(.winapi) *u8;
    extern "advapi32" fn GetSidSubAuthority(sid: *anyopaque, n: u32) callconv(.winapi) *u32;
    extern "kernel32" fn CancelSynchronousIo(thread: HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetNamedPipeClientProcessId(pipe: HANDLE, pid: *u32) callconv(.winapi) i32;
    extern "user32" fn AllowSetForegroundWindow(pid: u32) callconv(.winapi) i32;
};
const SecurityAttributes = extern struct { len: u32 = @sizeOf(SecurityAttributes), sd: ?*anyopaque, inherit: i32 = 0 };

const PIPE_ACCESS_DUPLEX = 0x3;
const FILE_FLAG_FIRST_PIPE_INSTANCE = 0x00080000;
const PIPE_TYPE_BYTE = 0;
const PIPE_WAIT = 0;
const PIPE_REJECT_REMOTE_CLIENTS = 0x8;
const GENERIC_READ = 0x80000000;
const GENERIC_WRITE = 0x40000000;
const OPEN_EXISTING = 3;
const SECURITY_SQOS_PRESENT = 0x00100000; // with SECURITY_ANONYMOUS (0): the server can't act as us
const ERROR_ACCESS_DENIED = 5;
const ERROR_PIPE_BUSY = 231;
const ERROR_PIPE_CONNECTED = 535;
const PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
const TOKEN_QUERY = 0x8;
const FILE_ALL_ACCESS = 0x001F01FF;

/// The SID of the user a process runs as, into `buf` (a `TOKEN_USER`); null when it can't be read.
fn userOf(process: HANDLE, buf: *align(8) [256]u8) ?*anyopaque {
    var token: HANDLE = undefined;
    if (k32.OpenProcessToken(process, TOKEN_QUERY, &token) == 0) return null;
    defer _ = k32.CloseHandle(token);
    var len: u32 = 0;
    if (k32.GetTokenInformation(token, 1, buf, buf.len, &len) == 0) return null;
    return @as(*const *anyopaque, @ptrCast(buf)).*;
}

/// A process's integrity level (its mandatory label's RID: low 0x1000, medium 0x2000, high 0x3000); null when it
/// can't be read.
fn integrityOf(process: HANDLE) ?u32 {
    var token: HANDLE = undefined;
    if (k32.OpenProcessToken(process, TOKEN_QUERY, &token) == 0) return null;
    defer _ = k32.CloseHandle(token);
    var buf: [128]u8 align(8) = undefined;
    var len: u32 = 0;
    if (k32.GetTokenInformation(token, 25, &buf, buf.len, &len) == 0) return null; // TokenIntegrityLevel
    const sid: *anyopaque = @as(*const *anyopaque, @ptrCast(&buf)).*;
    const n = k32.GetSidSubAuthorityCount(sid).*;
    if (n == 0) return null;
    return k32.GetSidSubAuthority(sid, n - 1).*;
}

/// `\\.\pipe\zui-<SID>-<app id>` for this user; null when the SID can't be read or the name is too long.
fn pipeName(buf: *[256:0]u16, app_id: []const u8) ?[:0]const u16 {
    var user: [256]u8 align(8) = undefined;
    const sid = userOf(k32.GetCurrentProcess(), &user) orelse return null;
    var text: ?[*:0]u16 = null;
    if (k32.ConvertSidToStringSidW(sid, &text) == 0) return null;
    defer _ = k32.LocalFree(text);
    const sid_text = std.mem.span(text.?);
    // Review: each integrity level its own pipe: an elevated instance and a normal one never meet.
    const level = integrityOf(k32.GetCurrentProcess()) orelse return null;
    var level_buf: [16]u8 = undefined;
    const level_text = std.fmt.bufPrint(&level_buf, "-{x}-", .{level}) catch return null;
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\pipe\\zui-");
    const n = prefix.len + sid_text.len + level_text.len + app_id.len;
    if (n > buf.len) return null;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..sid_text.len], sid_text);
    var at = prefix.len + sid_text.len;
    for (level_text) |c| {
        buf[at] = c;
        at += 1;
    }
    for (app_id) |c| {
        buf[at] = c; // app ids are ASCII (`app_id.valid`)
        at += 1;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

/// The first launch's server: the pipe, read on a thread of its own; activations queued for `take`.
pub const Server = struct {
    gpa: std.mem.Allocator,
    pipe: HANDLE,
    name: [256:0]u16,
    name_len: usize,
    waker: *Waker,
    schemes: []const []const u8,
    lock: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(2), // the app's and the thread's
    thread: ?std.Thread = null,
    closed: bool = false,
    queue: std.ArrayList(Queued) = .empty,

    /// An activation in an arena of its own.
    pub const Queued = struct { arena: std.heap.ArenaAllocator, activation: application.Activation };

    fn hold(s: *Server) void {
        while (s.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn release(s: *Server) void {
        s.lock.store(false, .release);
    }

    fn unref(s: *Server) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        for (s.queue.items) |*q| q.arena.deinit();
        s.queue.deinit(s.gpa);
        _ = k32.CloseHandle(s.pipe);
        s.gpa.destroy(s);
    }

    /// The activations heard since the last `take`, for the caller to free (`Queued.arena`).
    pub fn take(s: *Server, gpa: std.mem.Allocator) error{OutOfMemory}![]Queued {
        s.hold();
        defer s.release();
        const out = try gpa.dupe(Queued, s.queue.items);
        s.queue.clearRetainingCapacity();
        return out;
    }

    /// Stops the server: the thread let go of (unblocked by a connection of our own), the pipe closed by the last.
    pub fn stop(s: *Server) void {
        s.hold();
        s.closed = true;
        s.release();
        const h = k32.CreateFileW(s.name[0..s.name_len :0], GENERIC_WRITE, 0, null, OPEN_EXISTING, SECURITY_SQOS_PRESENT, null);
        if (h != invalid and h != 0) _ = k32.CloseHandle(@ptrFromInt(h));
        // The thread ends before this does (it would touch `s`, and the app's allocator, after).
        // A client that connected and sends nothing holds a read: cancelled until the thread is out.
        if (s.thread) |t| {
            while (k32.WaitForSingleObject(t.getHandle(), 20) != 0) _ = k32.CancelSynchronousIo(t.getHandle());
            t.join();
        }
        s.unref();
    }

    fn run(s: *Server) void {
        defer s.unref();
        while (true) {
            if (k32.ConnectNamedPipe(s.pipe, null) == 0 and k32.GetLastError() != ERROR_PIPE_CONNECTED) {
                log.info("single instance: the pipe failed ({d}); later launches run as their own", .{k32.GetLastError()});
                return;
            }
            s.hold();
            const closed = s.closed;
            s.release();
            if (closed) return;
            if (s.trusted()) s.serve() else log.warn("single instance: a launch at a lower integrity level refused", .{});
            _ = k32.DisconnectNamedPipe(s.pipe);
        }
    }

    /// Review: the client runs at no lower integrity level than this instance (the DACL already holds it to
    /// this user).
    fn trusted(s: *Server) bool {
        var pid: u32 = 0;
        if (k32.GetNamedPipeClientProcessId(s.pipe, &pid) == 0) return false;
        const proc = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return false;
        defer _ = k32.CloseHandle(proc);
        const theirs = integrityOf(proc) orelse return false;
        const ours = integrityOf(k32.GetCurrentProcess()) orelse return false;
        return theirs >= ours;
    }

    /// One client's messages: each read, queued and answered with a byte, until it closes.
    fn serve(s: *Server) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(s.gpa);
        while (true) {
            buf.clearRetainingCapacity();
            buf.resize(s.gpa, 16) catch return;
            if (!readAll(s.pipe, buf.items)) return;
            const len = (wire.messageLength(buf.items, max_message) catch return) orelse return;
            if (len < 16) return;
            buf.resize(s.gpa, len) catch return;
            if (!readAll(s.pipe, buf.items[16..])) return;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            const a = readMessage(arena.allocator(), buf.items, s.schemes) catch |e| {
                arena.deinit();
                log.info("single instance: a launch's message refused ({t})", .{e});
                return;
            };
            s.hold();
            const kept = !s.closed and if (s.queue.append(s.gpa, .{ .arena = arena, .activation = a })) true else |_| false;
            if (kept) s.waker.wake();
            s.release();
            if (!kept) arena.deinit();
            var w: u32 = 0;
            _ = k32.WriteFile(s.pipe, "\x01", 1, &w, null);
        }
    }
};

fn readAll(h: HANDLE, out: []u8) bool {
    var got: usize = 0;
    while (got < out.len) {
        var n: u32 = 0;
        if (k32.ReadFile(h, out[got..].ptr, @intCast(@min(out.len - got, 1 << 16)), &n, null) == 0 or n == 0) return false;
        got += n;
    }
    return true;
}

/// What `claim` found: this launch is the first (its server, null when none could be made: it runs alone), or it
/// handed off to the first.
pub const Claim = union(enum) { first: ?*Server, handed_off };

/// Takes the app id for this user, or hands `args` to the launch that has it (Windows only).
pub fn claim(gpa: std.mem.Allocator, waker: *Waker, app_id: []const u8, args: []const []const u8, schemes: []const []const u8) error{OutOfMemory}!Claim {
    var name_buf: [256:0]u16 = undefined;
    const name = pipeName(&name_buf, app_id) orelse {
        log.info("single instance: no pipe name; {s} runs as an instance of its own", .{app_id});
        return .{ .first = null };
    };
    // A DACL of this user alone.
    var user: [256]u8 align(8) = undefined;
    const sid = userOf(k32.GetCurrentProcess(), &user) orelse return .{ .first = null };
    var acl: [256]u8 align(4) = undefined;
    var sd: [64]u8 align(8) = undefined;
    const acl_len: u32 = 8 + 8 + k32.GetLengthSid(sid);
    if (acl_len > acl.len or k32.InitializeAcl(&acl, acl_len, 2) == 0 or k32.AddAccessAllowedAce(&acl, 2, FILE_ALL_ACCESS, sid) == 0 or
        k32.InitializeSecurityDescriptor(&sd, 1) == 0 or k32.SetSecurityDescriptorDacl(&sd, 1, &acl, 0) == 0) return .{ .first = null };
    const sa: SecurityAttributes = .{ .sd = &sd };
    const h = k32.CreateNamedPipeW(name, PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_TYPE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 4096, 1 << 16, 0, &sa);
    if (h != invalid) {
        const s = try gpa.create(Server);
        s.* = .{ .gpa = gpa, .pipe = @ptrFromInt(h), .name = name_buf, .name_len = name.len, .waker = waker, .schemes = schemes };
        const t = std.Thread.spawn(.{}, Server.run, .{s}) catch {
            s.refs.store(1, .monotonic);
            s.unref();
            return .{ .first = null };
        };
        s.thread = t;
        return .{ .first = s };
    }
    const err = k32.GetLastError();
    if (err != ERROR_ACCESS_DENIED and err != ERROR_PIPE_BUSY) {
        log.info("single instance: the pipe couldn't be made ({d}); {s} runs as an instance of its own", .{ err, app_id });
        return .{ .first = null };
    }
    if (handOff(gpa, name, sid, args, schemes)) return .handed_off;
    log.info("single instance: {s}'s running instance didn't take the launch; this one runs as its own", .{app_id});
    return .{ .first = null };
}

fn handOff(gpa: std.mem.Allocator, name: [:0]const u16, sid: *anyopaque, args: []const []const u8, schemes: []const []const u8) bool {
    var c = k32.CreateFileW(name, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, SECURITY_SQOS_PRESENT, null);
    if (c == invalid and k32.GetLastError() == ERROR_PIPE_BUSY) {
        _ = k32.WaitNamedPipeW(name, 2000);
        c = k32.CreateFileW(name, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, SECURITY_SQOS_PRESENT, null);
    }
    if (c == invalid or c == 0) return false;
    const pipe: HANDLE = @ptrFromInt(c);
    defer _ = k32.CloseHandle(pipe);
    // The server must be this user's: another's could have taken the name first.
    var pid: u32 = 0;
    if (k32.GetNamedPipeServerProcessId(pipe, &pid) == 0) return false;
    const proc = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return false;
    defer _ = k32.CloseHandle(proc);
    var theirs: [256]u8 align(8) = undefined;
    const their_sid = userOf(proc, &theirs) orelse return false;
    if (k32.EqualSid(sid, their_sid) == 0) {
        log.warn("single instance: the app's pipe is another user's; not handed to it", .{});
        return false;
    }
    // Review: and at no lower integrity level than this launch (a sandboxed process squatting the name).
    const ours = integrityOf(k32.GetCurrentProcess()) orelse return false;
    const level = integrityOf(proc) orelse return false;
    if (level < ours) {
        log.warn("single instance: the app's pipe is held at a lower integrity level; not handed to it", .{});
        return false;
    }
    _ = k32.AllowSetForegroundWindow(pid);
    var cwd_w: [32768]u16 = undefined;
    const cn = k32.GetCurrentDirectoryW(cwd_w.len, &cwd_w);
    var cwd_buf: [4 * 32768]u8 = undefined;
    const cwd = if (cn > 0 and cn < cwd_w.len) cwd_buf[0..std.unicode.wtf16LeToWtf8(&cwd_buf, cwd_w[0..cn])] else "";
    // The arguments in batches of `application.max_files`, each a message and an answer.
    var uris: std.ArrayList(u8) = .empty;
    defer uris.deinit(gpa);
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(gpa);
    var i: usize = 0;
    while (true) {
        uris.clearRetainingCapacity();
        var ends: [application.max_files]usize = undefined;
        var n: usize = 0;
        while (i < args.len and n < ends.len) : (i += 1) {
            const arg = fullPath(args[i]) orelse args[i];
            const from = uris.items.len;
            const ok = appendArg(gpa, &uris, arg, schemes) catch return false;
            if (!ok or uris.items.len - from > application.max_uri) {
                uris.shrinkRetainingCapacity(from);
                log.info("argument {d} isn't handed on: not a file or a link the app takes", .{i});
                continue;
            }
            ends[n] = uris.items.len;
            n += 1;
        }
        var list: [application.max_files][]const u8 = undefined;
        var from: usize = 0;
        for (ends[0..n], 0..) |e, j| {
            list[j] = uris.items[from..e];
            from = e;
        }
        msg.clearRetainingCapacity();
        writeMessage(gpa, &msg, list[0..n], cwd) catch return false;
        var w: u32 = 0;
        if (k32.WriteFile(pipe, msg.items.ptr, @intCast(msg.items.len), &w, null) == 0 or w != msg.items.len) return false;
        if (!answered(pipe)) return false;
        if (i >= args.len) return true;
    }
}

/// The first's one-byte answer, within `answer_ms`.
fn answered(pipe: HANDLE) bool {
    var waited: u32 = 0;
    while (waited < answer_ms) : (waited += 10) {
        var avail: u32 = 0;
        if (k32.PeekNamedPipe(pipe, null, 0, null, &avail, null) == 0) return false;
        if (avail > 0) {
            var b: [1]u8 = undefined;
            return readAll(pipe, &b) and b[0] == 1;
        }
        k32.Sleep(10);
    }
    return false;
}

/// A path argument made absolute by Windows (from the working directory), in WTF-8 in a static buffer; null for
/// a link or what doesn't resolve.
fn fullPath(arg: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, arg, "://") != null) return null;
    if (arg.len >= 2 and arg[1] != ':' and std.mem.indexOfScalar(u8, arg, ':') != null) return null; // a scheme
    const S = struct {
        threadlocal var wide_in: [32768:0]u16 = undefined;
        threadlocal var wide_out: [32768]u16 = undefined;
        threadlocal var out: [4 * 32768]u8 = undefined;
    };
    const n = std.unicode.wtf8ToWtf16Le(&S.wide_in, arg) catch return null;
    if (n >= S.wide_in.len) return null;
    S.wide_in[n] = 0;
    const m = k32.GetFullPathNameW(S.wide_in[0..n :0], S.wide_out.len, &S.wide_out, null);
    if (m == 0 or m >= S.wide_out.len) return null;
    return S.out[0..std.unicode.wtf16LeToWtf8(&S.out, S.wide_out[0..m])];
}

test "#1060: on Windows, the first launch owns the app id; a second in the same process hands its files over" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var waker: Waker = .init();
    defer waker.deinit();
    const id = "org.zui.Test1060";
    const first = try claim(testing.allocator, &waker, id, &.{}, &.{});
    const s = first.first orelse return error.TestUnexpectedResult;
    defer s.stop();
    try testing.expectEqual(Claim.handed_off, try claim(testing.allocator, &waker, id, &.{ "C:\\a b.txt", "https://example.com" }, &.{}));
    const got = try s.take(testing.allocator);
    defer {
        for (got) |*q| q.arena.deinit();
        testing.allocator.free(got);
    }
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(.open, got[0].activation.kind);
    try testing.expectEqualStrings("C:\\a b.txt", got[0].activation.files[0]);
    try testing.expectEqualStrings("https://example.com", got[0].activation.files[1]);
}

const testing = std.testing;

test "#1060: a hand-off's paths, links and cwd round trip; shares and others' links left out" {
    const gpa = testing.allocator;
    var uris: std.ArrayList(u8) = .empty;
    defer uris.deinit(gpa);
    var ends: [6]usize = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "C:\\Users\\ada\\a b.txt", "https://example.com/x", "com.example.app:/cb?code=1", "\\\\server\\share\\x", "ftp://x", "D:/notes.md" }) |arg| {
        if (try appendArg(gpa, &uris, arg, &.{"com.example.app"})) {
            ends[n] = uris.items.len;
            n += 1;
        }
    }
    try testing.expectEqual(4, n);
    var list: [6][]const u8 = undefined;
    var from: usize = 0;
    for (ends[0..n], 0..) |e, i| {
        list[i] = uris.items[from..e];
        from = e;
    }
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(gpa);
    try writeMessage(gpa, &msg, list[0..n], "C:\\work");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = try readMessage(arena.allocator(), msg.items, &.{"com.example.app"});
    try testing.expectEqual(.open, a.kind);
    try testing.expectEqual(4, a.files.len);
    try testing.expectEqualStrings("C:\\Users\\ada\\a b.txt", a.files[0]);
    try testing.expectEqualStrings("https://example.com/x", a.files[1]);
    try testing.expectEqualStrings("com.example.app:/cb?code=1", a.files[2]);
    try testing.expectEqualStrings("D:\\notes.md", a.files[3]);
    try testing.expectEqualStrings("C:\\work", a.cwd);
}

test "#1060: no arguments an Activate; a hostile message refused, every prefix and byte flip" {
    const gpa = testing.allocator;
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(gpa);
    try writeMessage(gpa, &msg, &.{}, "");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try testing.expectEqual(.activate, (try readMessage(arena.allocator(), msg.items, &.{})).kind);
    var two: std.ArrayList(u8) = .empty;
    defer two.deinit(gpa);
    try writeMessage(gpa, &two, &.{"file:///C:/a.txt"}, "C:\\");
    for (0..two.items.len) |k| _ = readMessage(arena.allocator(), two.items[0..k], &.{}) catch {};
    const bad = try gpa.dupe(u8, two.items);
    defer gpa.free(bad);
    for (0..bad.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        @memcpy(bad, two.items);
        bad[i] ^= x;
        if (readMessage(arena.allocator(), bad, &.{})) |a| {
            for (a.files) |f| try testing.expect(f.len > 0);
        } else |_| {}
    };
}

test "#1060 review: an action and the environment, never sent on Windows, aren't taken" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var w: wire.Writer = .init(gpa, &body);
    try w.string("quit");
    const params = try w.beginArray('v');
    try w.endArray(params);
    try application.writePlatformDataWith(&w, .{});
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(gpa);
    try wire.encode(gpa, &msg, .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .path = "/", .interface = application.interface, .member = "ActivateAction", .signature = "sava{sv}" } }, .body = body.items });
    try testing.expectError(error.Malformed, readMessage(arena.allocator(), msg.items, &.{}));
    body.clearRetainingCapacity();
    msg.clearRetainingCapacity();
    w = .init(gpa, &body);
    try application.writePlatformDataWith(&w, .{ .environ = &.{"SECRET=1"} });
    try wire.encode(gpa, &msg, .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .path = "/", .interface = application.interface, .member = "Activate", .signature = "a{sv}" } }, .body = body.items });
    try testing.expectEqual(0, (try readMessage(arena.allocator(), msg.items, &.{})).environ.len);
}

test "#1060: writing and reading out of memory leaves nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var msg: std.ArrayList(u8) = .empty;
            defer msg.deinit(gpa);
            try writeMessage(gpa, &msg, &.{"file:///C:/a%20b.txt"}, "C:\\w");
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try readMessage(arena.allocator(), msg.items, &.{});
        }
    }.run, .{});
}

test "#1060 review: a launch that connects and sends nothing doesn't hold the first's stop" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var waker: Waker = .init();
    defer waker.deinit();
    const s = (try claim(testing.allocator, &waker, "org.zui.Test1060b", &.{}, &.{})).first orelse return error.TestUnexpectedResult;
    const c = k32.CreateFileW(s.name[0..s.name_len :0], GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, SECURITY_SQOS_PRESENT, null);
    try testing.expect(c != invalid);
    defer _ = k32.CloseHandle(@ptrFromInt(c));
    k32.Sleep(50); // the server is in its read
    s.stop();
}
