// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Files mapped read-only into memory, safe from other programs
//! truncating them.
//!
//! A mapping keeps the length the file had when it was mapped. If another
//! program truncates the file, touching a page past its new end raises
//! SIGBUS (mmap(2), "Errors"), which kills the process: an editor showing
//! a log file that gets rotated would crash. So the mappings made here
//! are registered, and a SIGBUS handler checks the faulting address: in
//! one of ours, it maps a page of zeros over the faulting page
//! (`MAP_FIXED`) and returns, and the read that faulted continues, seeing
//! NULs; the mapping is marked `truncated`. A fault anywhere else goes to
//! the handler that was there before (a crash, as without us).
//!
//! The handler only reads the registry and makes one syscall (mmap,
//! async-signal-safe); the registry is a fixed array of atomics.
// ponytail: at most `max_mappings` at once; more are refused
// (`error.TooManyMappings`: the caller reads the file instead). Linux and
// macOS (POSIX signals); Windows reads files whole.
// ponytail: a SIGBUS from a read error (failing disk, NFS) in a mapping
// is zeros too, reported as truncated.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

/// Whether reading a mapping past the end its file was truncated to
/// faults, so is caught and reported (`truncated`): Linux. macOS reads
/// on without a fault, seeing the old bytes or zeros, and nothing tells
/// (CI shows it).
// ponytail: on macOS a truncated file goes unnoticed; comparing the
// file's size when a frame reads past it would tell.
pub const faults = builtin.os.tag == .linux;

/// Most mappings registered at once.
pub const max_mappings = 64;

const Slot = struct {
    /// First byte of the mapping; 0 when the slot is free.
    start: std.atomic.Value(usize) = .init(0),
    len: std.atomic.Value(usize) = .init(0),
    truncated: std.atomic.Value(bool) = .init(false),
};

var slots: [max_mappings]Slot = @splat(.{});
/// 0: no handler yet, 1: being installed, 2: installed.
var installed: std.atomic.Value(u8) = .init(0);
var previous: posix.Sigaction = undefined;

/// A file's bytes, mapped read-only.
pub const Mapping = struct {
    bytes: []align(std.heap.page_size_min) const u8,
    slot: *Slot,

    /// Whether the file was found shorter than mapped: bytes past its
    /// new end read as NULs.
    pub fn truncated(m: Mapping) bool {
        return m.slot.truncated.load(.acquire);
    }

    pub fn unmap(m: Mapping) void {
        m.slot.start.store(0, .release); // before the pages go
        posix.munmap(m.bytes);
    }
};

pub const Error = posix.MMapError || error{TooManyMappings};

/// Maps `len` bytes of `fd` read-only (`len` > 0).
pub fn map(fd: posix.fd_t, len: usize) Error!Mapping {
    install();
    const slot = for (&slots) |*s| {
        if (s.start.load(.acquire) == 0) break s;
    } else return error.TooManyMappings;
    const bytes = try posix.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    slot.len.store(len, .release);
    slot.truncated.store(false, .release);
    // Last: the handler takes a slot with a start as complete.
    // ponytail: two threads mapping at once can pick the same free slot;
    // only the UI thread maps files.
    slot.start.store(@intFromPtr(bytes.ptr), .release);
    return .{ .bytes = bytes, .slot = slot };
}

fn install() void {
    if (installed.cmpxchgStrong(0, 1, .acquire, .acquire)) |state| {
        // Installed, or another thread is at it: wait for it.
        if (state == 1) while (installed.load(.acquire) != 2) std.atomic.spinLoopHint();
        return;
    }
    const act: posix.Sigaction = .{
        .handler = .{ .sigaction = onBus },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.SIGINFO,
    };
    posix.sigaction(.BUS, &act, &previous);
    installed.store(2, .release);
}

fn onBus(sig: posix.SIG, info: *const posix.siginfo_t, ctx: ?*anyopaque) callconv(.c) void {
    const addr: usize = switch (builtin.os.tag) {
        .linux => @intFromPtr(info.fields.sigfault.addr),
        .macos, .ios, .freebsd => @intFromPtr(info.addr),
        else => 0,
    };
    // A signal sent (kill, sigqueue) faulted nowhere: on Linux its code
    // is SI_USER (0) or below, on macOS and FreeBSD SI_USER (0x10001) and
    // up (<sys/signal.h>).
    const sent = switch (builtin.os.tag) {
        .linux => info.code <= 0,
        else => info.code >= 0x10001,
    };
    if (!sent) for (&slots) |*s| {
        const start = s.start.load(.acquire);
        if (start == 0 or addr < start or addr - start >= s.len.load(.acquire)) continue;
        const page = std.mem.alignBackward(usize, addr, std.heap.pageSize());
        if (!zeroPage(page)) break;
        s.truncated.store(true, .release);
        return; // the faulting read runs again, on zeros
    };
    // Not ours: whoever handled SIGBUS before does.
    if (previous.flags & posix.SA.SIGINFO != 0) {
        if (previous.handler.sigaction) |h| return h(sig, info, ctx);
    } else if (previous.handler.handler) |h| {
        if (h != posix.SIG.DFL and h != posix.SIG.IGN) return h(sig);
    }
    if (previous.handler.handler == posix.SIG.IGN) return;
    // The default: put it back and return; the read faults again and the
    // process ends as it would have (a sent signal is raised again).
    const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.BUS, &dfl, null);
    if (sent) posix.raise(sig) catch {};
}

/// Maps a page of zeros over the page at `page`. The raw syscall: no
/// error mapping, panics or logging inside a signal handler, and errno
/// left as the interrupted code had it.
fn zeroPage(page: usize) bool {
    const prot: posix.PROT = .{ .READ = true };
    const flags: posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true };
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.mmap(@ptrFromInt(page), std.heap.pageSize(), prot, flags, -1, 0);
        return std.os.linux.errno(rc) == .SUCCESS;
    }
    const saved = std.c._errno().*;
    defer std.c._errno().* = saved;
    return std.c.mmap(@ptrFromInt(page), std.heap.pageSize(), prot, flags, -1, 0) != std.c.MAP_FAILED;
}

const testing = std.testing;

test "a mapping reads its file; truncated, it reads NULs past the new end" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const page = std.heap.pageSize();
    {
        const f = try tmp.dir.createFile(testing.io, "f", .{});
        defer f.close(testing.io);
        try f.setLength(testing.io, 4 * page);
        try f.writePositionalAll(testing.io, "hello", 0);
    }
    const f = try tmp.dir.openFile(testing.io, "f", .{ .mode = .read_write });
    defer f.close(testing.io);
    const m = try map(f.handle, 4 * page);
    defer m.unmap();
    try testing.expectEqualStrings("hello", m.bytes[0..5]);
    try f.setLength(testing.io, 1);
    var sum: usize = 0;
    for (m.bytes) |b| sum += b; // every page, the gone ones fault
    // Never a crash; where reads fault, NULs and the mapping says so.
    if (faults) {
        try testing.expectEqual('h', sum);
        try testing.expect(m.truncated());
    }
}
