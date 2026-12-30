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
    if (dragdrop.isDrivePath(arg)) return appendDrive(gpa, out, arg);
    if (arg.len < 3 or std.mem.indexOfScalar(u8, arg, ':') == null) return false;
    if (application.isAppUri(arg, schemes)) {
        application.appendUriFor(gpa, out, "", arg, schemes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotAppUri => return false,
        };
        return true;
    }
    const kind = open_uri.check(arg) catch return false;
    if (kind == .file) {
        // Review: a `file:` link to a drive's file goes as that file.
        const buf = try gpa.alloc(u8, arg.len);
        defer gpa.free(buf);
        return appendDrive(gpa, out, dialog.localPathOf(arg, buf) orelse return false);
    }
    try out.appendSlice(gpa, arg);
    return true;
}

/// A drive's path as a URI, only when the receiver would take it back (`dialog.drivePath`: no stream, no trailing
/// dot or space, no empty segment); else false (review: never a file sent that arrives as nothing).
fn appendDrive(gpa: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) error{OutOfMemory}!bool {
    const copy = try gpa.alloc(u8, path.len + 1);
    defer gpa.free(copy);
    copy[0] = '/';
    @memcpy(copy[1..], path);
    for (copy) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    if (dialog.drivePath(copy) == null) return false;
    try dragdrop.fileUri(gpa, out, path);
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
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn CreateEventW(sa: ?*anyopaque, manual: i32, initial: i32, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn GetOverlappedResult(h: HANDLE, ov: *Overlapped, n: *u32, wait: i32) callconv(.winapi) i32;
    extern "kernel32" fn CancelIoEx(h: HANDLE, ov: ?*Overlapped) callconv(.winapi) i32;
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
const ERROR_NO_DATA = 232;
const ERROR_IO_PENDING = 997;
const FILE_FLAG_OVERLAPPED = 0x40000000;
const Overlapped = extern struct { internal: usize = 0, internal_high: usize = 0, offset: u32 = 0, offset_high: u32 = 0, event: ?HANDLE };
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
                // Review: a client that came and went before this call; ready for the next.
                if (k32.GetLastError() == ERROR_NO_DATA) {
                    _ = k32.DisconnectNamedPipe(s.pipe);
                    continue;
                }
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

    /// One client's messages, each answered with a byte: its `Open` batches held, then queued all together by the
    /// `Activate` that ends the launch (review: all of a launch or none, never a part). A launch with no files is
    /// that `Activate` alone. Cut short, what it held is dropped and the launch runs as its own.
    fn serve(s: *Server) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(s.gpa);
        var held: std.ArrayList(Queued) = .empty;
        defer {
            for (held.items) |*q| q.arena.deinit();
            held.deinit(s.gpa);
        }
        while (true) {
            buf.clearRetainingCapacity();
            buf.resize(s.gpa, 16) catch return;
            if (!s.readWithin(buf.items)) return;
            const len = (wire.messageLength(buf.items, max_message) catch return) orelse return;
            if (len < 16) return;
            buf.resize(s.gpa, len) catch return;
            if (!s.readWithin(buf.items[16..])) return;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            const a = readMessage(arena.allocator(), buf.items, s.schemes) catch |e| {
                arena.deinit();
                log.info("single instance: a launch's message refused ({t})", .{e});
                return;
            };
            if (a.kind == .open) {
                held.append(s.gpa, .{ .arena = arena, .activation = a }) catch {
                    arena.deinit();
                    return;
                };
            } else {
                // The launch's end: what it held, or this `Activate` when it held nothing.
                var end: Queued = .{ .arena = arena, .activation = a };
                const whole = held.items.len > 0;
                if (!whole) held.append(s.gpa, end) catch {
                    end.arena.deinit();
                    return;
                };
                s.hold();
                const kept = !s.closed and if (s.queue.appendSlice(s.gpa, held.items)) true else |_| false;
                if (kept) s.waker.wake();
                s.release();
                // Review: answered only once kept; else the launch, hearing nothing, runs as its own.
                if (!kept) {
                    if (whole) end.arena.deinit();
                    return;
                }
                held.clearRetainingCapacity(); // the queue has them
                if (whole) end.arena.deinit();
            }
            var w: u32 = 0;
            _ = k32.WriteFile(s.pipe, "\x01", 1, &w, null);
        }
    }

    /// Fills `out` from the client within `answer_ms` (review: one that sends nothing or part of a message is let
    /// go, so the next launch is heard); never blocks on a read, as only what's there is read. False on the
    /// deadline, a hang-up or `stop`.
    fn readWithin(s: *Server, out: []u8) bool {
        const until = k32.GetTickCount64() + answer_ms;
        var got: usize = 0;
        while (got < out.len) {
            s.hold();
            const closed = s.closed;
            s.release();
            if (closed) return false;
            var avail: u32 = 0;
            if (k32.PeekNamedPipe(s.pipe, null, 0, null, &avail, null) == 0) return false;
            if (avail == 0) {
                if (k32.GetTickCount64() >= until) return false;
                k32.Sleep(5);
                continue;
            }
            var n: u32 = 0;
            const want: u32 = @intCast(@min(out.len - got, avail));
            if (k32.ReadFile(s.pipe, out[got..].ptr, want, &n, null) == 0 or n == 0) return false;
            got += n;
        }
        return true;
    }
};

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
        const s = gpa.create(Server) catch |e| {
            _ = k32.CloseHandle(@ptrFromInt(h)); // review: the name let go, else it stays taken with no server
            return e;
        };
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
    // Review: every argument made a URI before anything is sent; one that can't be: this launch runs as its own
    // (nothing lost), not a hand-off missing it.
    var uris: std.ArrayList(u8) = .empty;
    defer uris.deinit(gpa);
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(gpa);
    for (args, 0..) |raw, i| {
        const arg = fullPath(raw) orelse raw;
        const from = uris.items.len;
        const ok = appendArg(gpa, &uris, arg, schemes) catch return false;
        if (!ok or uris.items.len - from > application.max_uri) {
            log.info("argument {d} can't be handed on: not a file or a link the app takes", .{i});
            return false;
        }
        ends.append(gpa, uris.items.len) catch return false;
    }
    const flags = SECURITY_SQOS_PRESENT | FILE_FLAG_OVERLAPPED;
    var c = k32.CreateFileW(name, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, flags, null);
    if (c == invalid and k32.GetLastError() == ERROR_PIPE_BUSY) {
        _ = k32.WaitNamedPipeW(name, 2000);
        c = k32.CreateFileW(name, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, flags, null);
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
    const event = k32.CreateEventW(null, 1, 0, null) orelse return false;
    defer _ = k32.CloseHandle(event);
    var cwd_w: [32768]u16 = undefined;
    const cn = k32.GetCurrentDirectoryW(cwd_w.len, &cwd_w);
    const cwd_buf = gpa.alloc(u8, 3 * cwd_w.len) catch return false;
    defer gpa.free(cwd_buf);
    const cwd = if (cn > 0 and cn < cwd_w.len) cwd_buf[0..std.unicode.wtf16LeToWtf8(cwd_buf, cwd_w[0..cn])] else "";
    // The arguments in batches of `application.max_files`, each a message and an answer.
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(gpa);
    var i: usize = 0;
    var from: usize = 0;
    // The `Open` batches, then the `Activate` that ends the launch (`Server.serve`): all taken or none.
    var ended = false;
    while (!ended) {
        ended = i >= ends.items.len;
        var list: [application.max_files][]const u8 = undefined;
        var n: usize = 0;
        while (i < ends.items.len and n < list.len) : ({
            i += 1;
            n += 1;
        }) {
            list[n] = uris.items[from..ends.items[i]];
            from = ends.items[i];
        }
        msg.clearRetainingCapacity();
        const sent = blk: {
            writeMessage(gpa, &msg, list[0..n], cwd) catch break :blk false;
            if (!transfer(pipe, event, .write, msg.items)) break :blk false;
            var b: [1]u8 = undefined;
            break :blk transfer(pipe, event, .read, &b) and b[0] == 1;
        };
        if (!sent) return false;
    }
    return true;
}

/// One write or read on the overlapped pipe, whole, within `answer_ms` (review: a first that stops reading
/// can't hold the launch); cancelled past it.
fn transfer(pipe: HANDLE, event: HANDLE, dir: enum { read, write }, buf: []u8) bool {
    const until = k32.GetTickCount64() + answer_ms;
    var done: usize = 0;
    while (done < buf.len) {
        var ov: Overlapped = .{ .event = event };
        var n: u32 = 0;
        const len: u32 = @intCast(@min(buf.len - done, 1 << 16));
        const ok = switch (dir) {
            .write => k32.WriteFile(pipe, buf[done..].ptr, len, &n, @ptrCast(&ov)),
            .read => k32.ReadFile(pipe, buf[done..].ptr, len, &n, @ptrCast(&ov)),
        };
        if (ok == 0) {
            if (k32.GetLastError() != ERROR_IO_PENDING) return false;
            const now = k32.GetTickCount64();
            const left: u32 = if (now >= until) 0 else @intCast(until - now);
            if (k32.WaitForSingleObject(event, left) != 0) {
                _ = k32.CancelIoEx(pipe, &ov);
                _ = k32.GetOverlappedResult(pipe, &ov, &n, 1);
                return false;
            }
            if (k32.GetOverlappedResult(pipe, &ov, &n, 0) == 0) return false;
        }
        if (n == 0) return false;
        done += n;
    }
    return true;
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

test "#1060 review: what the receiver wouldn't take back isn't sent; a file: link goes as its file" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for ([_][]const u8{ "C:\\a.txt:meta", "C:\\a.exe.", "C:\\dir \\x" }) |a| try testing.expect(!try appendArg(gpa, &out, a, &.{}));
    try testing.expectEqual(0, out.items.len);
    try testing.expect(try appendArg(gpa, &out, "file:///C:/notes.txt", &.{}));
    try testing.expectEqualStrings("file:///C:/notes.txt", out.items);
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

test "#1060 review: a launch cut short after a batch hands over nothing; its end takes it all" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var waker: Waker = .init();
    defer waker.deinit();
    const s = (try claim(testing.allocator, &waker, "org.zui.Test1060c", &.{}, &.{})).first orelse return error.TestUnexpectedResult;
    defer s.stop();
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(testing.allocator);
    try writeMessage(testing.allocator, &msg, &.{"file:///C:/a.txt"}, "");
    {
        const c = k32.CreateFileW(s.name[0..s.name_len :0], GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, SECURITY_SQOS_PRESENT, null);
        try testing.expect(c != invalid);
        defer _ = k32.CloseHandle(@ptrFromInt(c));
        var w: u32 = 0;
        try testing.expect(k32.WriteFile(@ptrFromInt(c), msg.items.ptr, @intCast(msg.items.len), &w, null) != 0);
        var b: [1]u8 = undefined;
        var r: u32 = 0;
        try testing.expect(k32.ReadFile(@ptrFromInt(c), &b, 1, &r, null) != 0); // the batch held, answered
    } // closed before its end
    k32.Sleep(50);
    const none = try s.take(testing.allocator);
    defer testing.allocator.free(none);
    try testing.expectEqual(0, none.len);
}
