// SPDX-License-Identifier: MIT

//! A child process on Windows for `zui.Sources` (#1064): started by
//! std's spawn (`CreateProcessW`) suspended, put in a job object of its
//! own (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`), then resumed, so `kill`
//! (`TerminateJobObject`) ends everything it started too, and the app
//! exiting ends them all. Its stdout and stderr are the asynchronous
//! named pipes std makes: each read is an overlapped `ReadFile` into a
//! buffer of its own, signalled through one event every stream shares,
//! so the loop waits on that event and the process handles beside the
//! window's messages and never blocks. Its stdin pipe is made
//! nonblocking (`PIPE_NOWAIT`). Windows only.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects
//! https://learn.microsoft.com/en-us/windows/win32/ipc/synchronous-and-overlapped-input-and-output
//! https://learn.microsoft.com/en-us/windows/win32/api/namedpipeapi/nf-namedpipeapi-setnamedpipehandlestate

const std = @import("std");
const w32 = @import("api.zig");
const HANDLE = w32.HANDLE;
const BOOL = w32.BOOL;

/// `OVERLAPPED`: where an asynchronous read stands.
pub const OVERLAPPED = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    event: ?HANDLE = null,
};

const ERROR_IO_PENDING = 997;
const ERROR_IO_INCOMPLETE = 996;
const ERROR_NO_DATA = 232;
const ERROR_OPERATION_ABORTED = 995;
const PIPE_NOWAIT: u32 = 1;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x2000;
const JobObjectBasicAccountingInformation = 1;
const JobObjectExtendedLimitInformation = 9;

const BasicLimit = extern struct {
    per_process_user_time: i64 = 0,
    per_job_user_time: i64 = 0,
    limit_flags: u32 = 0,
    min_working_set: usize = 0,
    max_working_set: usize = 0,
    active_process_limit: u32 = 0,
    affinity: usize = 0,
    priority_class: u32 = 0,
    scheduling_class: u32 = 0,
};
const ExtendedLimit = extern struct {
    basic: BasicLimit = .{},
    io: [6]u64 = @splat(0),
    process_memory_limit: usize = 0,
    job_memory_limit: usize = 0,
    peak_process_memory: usize = 0,
    peak_job_memory: usize = 0,
};
const Accounting = extern struct {
    times: [4]i64 = @splat(0),
    page_faults: u32 = 0,
    total_processes: u32 = 0,
    active_processes: u32 = 0,
    terminated_processes: u32 = 0,
};

extern "kernel32" fn CreateJobObjectW(attrs: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) BOOL;
extern "kernel32" fn QueryInformationJobObject(job: HANDLE, class: c_int, info: *anyopaque, len: u32, ret: ?*u32) callconv(.winapi) BOOL;
extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateJobObject(job: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateProcess(process: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn ResumeThread(thread: HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetExitCodeProcess(process: HANDLE, code: *u32) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(file: HANDLE, buf: [*]u8, len: u32, read: ?*u32, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(file: HANDLE, buf: [*]const u8, len: u32, written: ?*u32, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
extern "kernel32" fn GetOverlappedResult(file: HANDLE, ov: *OVERLAPPED, got: *u32, wait: BOOL) callconv(.winapi) BOOL;
extern "kernel32" fn CancelIoEx(file: HANDLE, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
extern "kernel32" fn SetNamedPipeHandleState(pipe: HANDLE, mode: ?*const u32, max_collection: ?*const u32, timeout: ?*const u32) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

/// Sleeps the calling thread (tests).
pub fn sleep(ms: u32) void {
    Sleep(ms);
}

/// One of a child's output pipes, read a buffer at a time.
pub const Stream = struct {
    handle: HANDLE,
    ov: OVERLAPPED = .{},
    buf: [buf_len]u8 = undefined,
    /// What `take` hasn't handed out yet: `buf[start..end]`.
    start: usize = 0,
    end: usize = 0,
    /// A `ReadFile` is under way into `buf`.
    pending: bool = false,
    /// The child's end is closed (or the read failed): nothing more.
    eof: bool = false,

    pub const buf_len = 4096;

    /// Whether there is something to take or the stream ended; starts a
    /// read into the empty buffer (its completion signalling `event`)
    /// and looks at one under way, never waiting.
    pub fn poll(st: *Stream, event: HANDLE) bool {
        if (st.start < st.end or st.eof) return true;
        if (!st.pending) {
            st.start = 0;
            st.end = 0;
            st.ov = .{ .event = event };
            if (ReadFile(st.handle, &st.buf, buf_len, null, &st.ov) == 0 and w32.GetLastError() != ERROR_IO_PENDING) {
                st.eof = true; // ERROR_BROKEN_PIPE: the child's end closed
                return true;
            }
            st.pending = true;
        }
        var got: u32 = 0;
        if (GetOverlappedResult(st.handle, &st.ov, &got, 0) == 0) {
            if (w32.GetLastError() == ERROR_IO_INCOMPLETE) return false;
            st.pending = false;
            st.eof = true;
            return true;
        }
        st.pending = false;
        st.end = got;
        if (got == 0) st.eof = true;
        return true;
    }

    /// What was read into `out`: null when nothing is there yet, 0 at
    /// the end.
    pub fn take(st: *Stream, out: []u8) ?usize {
        if (st.start == st.end) return if (st.eof) 0 else null;
        const n = @min(out.len, st.end - st.start);
        @memcpy(out[0..n], st.buf[st.start..][0..n]);
        st.start += n;
        return n;
    }

    /// Stops a read under way, waiting until it has: its buffer is
    /// about to go.
    pub fn stop(st: *Stream) void {
        if (!st.pending) return;
        _ = CancelIoEx(st.handle, &st.ov);
        // Not a wait on the event: every stream shares it, so another's
        // read may have set it. This read's own status says it stopped.
        var got: u32 = 0;
        while (GetOverlappedResult(st.handle, &st.ov, &got, 0) == 0 and w32.GetLastError() == ERROR_IO_INCOMPLETE) Sleep(0);
        st.pending = false;
    }

    /// Stops a read under way and closes the pipe.
    pub fn close(st: *Stream) void {
        st.stop();
        _ = w32.CloseHandle(st.handle);
    }
};

/// A child: its process and job, and the app's ends of its pipes. On
/// the heap: the streams' reads write into it.
pub const Child = struct {
    process: HANDLE,
    job: HANDLE,
    stdin: ?HANDLE = null,
    stdout: ?Stream = null,
    stderr: ?Stream = null,

    /// Takes a child std started suspended into a job of its own and
    /// lets it run. On failure the child is ended and its handles
    /// closed: nothing left running nobody can kill.
    pub fn adopt(gpa: std.mem.Allocator, c: std.process.Child) error{ OutOfMemory, SpawnFailed }!*Child {
        const process = c.id.?;
        errdefer {
            _ = TerminateProcess(process, 1);
            _ = w32.CloseHandle(c.thread_handle);
            _ = w32.CloseHandle(process);
            for ([_]?std.Io.File{ c.stdin, c.stdout, c.stderr }) |f| if (f) |x| {
                _ = w32.CloseHandle(x.handle);
            };
        }
        const x = try gpa.create(Child);
        errdefer gpa.destroy(x);
        const job = CreateJobObjectW(null, null) orelse return error.SpawnFailed;
        errdefer _ = w32.CloseHandle(job);
        const limit: ExtendedLimit = .{ .basic = .{ .limit_flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE } };
        if (SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limit, @sizeOf(ExtendedLimit)) == 0) return error.SpawnFailed;
        if (AssignProcessToJobObject(job, process) == 0) return error.SpawnFailed;
        // In its job before it runs a single instruction: whatever it
        // starts is in the job too.
        if (ResumeThread(c.thread_handle) == std.math.maxInt(u32)) return error.SpawnFailed;
        _ = w32.CloseHandle(c.thread_handle);
        x.* = .{ .process = process, .job = job };
        if (c.stdin) |f| {
            // Writes that don't fit go nowhere at once (WouldBlock)
            // rather than wait for the child to read.
            _ = SetNamedPipeHandleState(f.handle, &PIPE_NOWAIT, null, null);
            x.stdin = f.handle;
        }
        if (c.stdout) |f| x.stdout = .{ .handle = f.handle };
        if (c.stderr) |f| x.stderr = .{ .handle = f.handle };
        return x;
    }

    /// The exit code once it ended, else null; never waits (`wait_ms`:
    /// at most that long, for `deinit`).
    pub fn exitCode(x: *const Child, wait_ms: u32) ?u32 {
        if (w32.WaitForSingleObject(x.process, wait_ms) != w32.WAIT_OBJECT_0) return null;
        var code: u32 = 0;
        if (GetExitCodeProcess(x.process, &code) == 0) return 1;
        return code;
    }

    /// Ends the child and all it started.
    pub fn kill(x: *Child) void {
        _ = TerminateJobObject(x.job, 1);
    }

    /// Writes to its stdin without waiting.
    pub fn write(x: *Child, bytes: []const u8) error{ BrokenPipe, WouldBlock, NoPipe, WriteFailed }!usize {
        const h = x.stdin orelse return error.NoPipe;
        if (bytes.len == 0) return 0;
        var n: u32 = 0;
        const len: u32 = @intCast(@min(bytes.len, std.math.maxInt(u32)));
        if (WriteFile(h, bytes.ptr, len, &n, null) == 0) return switch (w32.GetLastError()) {
            ERROR_NO_DATA, 109 => error.BrokenPipe, // the read end closed, ERROR_BROKEN_PIPE
            else => error.WriteFailed,
        };
        return if (n == 0) error.WouldBlock else n;
    }

    /// Closes the app's end of stdin.
    pub fn closeStdin(x: *Child) void {
        if (x.stdin) |h| _ = w32.CloseHandle(h);
        x.stdin = null;
    }

    /// Closes its pipes, waiting for reads under way to stop.
    pub fn closePipes(x: *Child) void {
        x.closeStdin();
        if (x.stdout) |*st| st.close();
        if (x.stderr) |*st| st.close();
        x.stdout = null;
        x.stderr = null;
    }

    /// Closes everything and frees it.
    pub fn destroy(x: *Child, gpa: std.mem.Allocator) void {
        x.closePipes();
        _ = w32.CloseHandle(x.process);
        _ = w32.CloseHandle(x.job); // KILL_ON_JOB_CLOSE: what's left in it ends
        gpa.destroy(x);
    }

    /// How many processes run in its job (tests).
    pub fn active(x: *const Child) u32 {
        var info: Accounting = .{};
        if (QueryInformationJobObject(x.job, JobObjectBasicAccountingInformation, &info, @sizeOf(Accounting), null) == 0) return 0;
        return info.active_processes;
    }
};

/// The status an overlapped operation has while it's under way.
const STATUS_PENDING: usize = 0x103;

test "#1064 review: stopping a read waits for that read, not the event every stream shares" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var s: @import("../../core/Sources.zig") = .init(std.testing.allocator);
    defer s.deinit();
    // Nothing written for a while: both its reads stay under way.
    _ = try s.spawn(std.testing.io, &.{ "cmd.exe", "/c", "ping -n 5 127.0.0.1 >nul" }, .{ .stdin = .ignore, .stderr = .pipe });
    _ = s.tick(0);
    const x = s.procs.items[0].child;
    try std.testing.expect(x.stdout.?.pending and x.stderr.?.pending);
    _ = w32.SetEvent(s.pipe_event.?); // as another stream's read finishing would
    x.stdout.?.stop();
    try std.testing.expect(@atomicLoad(usize, &x.stdout.?.ov.internal, .acquire) != STATUS_PENDING);
}
