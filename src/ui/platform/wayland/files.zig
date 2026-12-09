// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Whole small files read with Linux syscalls: the desktop's own files
//! the Wayland backend looks at (Compose sequences, cursor themes).
//! Never blocks on a FIFO and never reads past a limit.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// The regular file at `path`, at most `max` bytes of it, or null when
/// it can't be read (missing, a directory, a FIFO, a device, not Linux).
// ponytail: blocking reads, done on first use (a Compose file, a cursor
// shape); a background thread if they ever show in frame times.
pub fn read(gpa: std.mem.Allocator, path: [:0]const u8, max: usize) error{OutOfMemory}!?[]u8 {
    // These files are an X11/Wayland thing: elsewhere there are none
    // (and these are Linux syscalls).
    if (builtin.os.tag != .linux) return null;
    // Non-blocking: a FIFO with no writer never hangs; never a
    // terminal of ours. Callers that must not open a device at all
    // check `isRegular` first.
    const rc = linux.open(path, .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    // Only a regular file, whatever the path turned into since a check.
    if (!regular(fd, "", linux.AT.EMPTY_PATH)) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [16 << 10]u8 = undefined;
    while (out.items.len < max) {
        const n = linux.read(fd, &buf, @min(buf.len, max - out.items.len));
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) break else try out.appendSlice(gpa, buf[0..n]),
            .INTR => {},
            else => {
                out.deinit(gpa);
                return null;
            },
        }
    }
    return try out.toOwnedSlice(gpa);
}

/// Whether `path` is a regular file (after links), looked at without
/// opening it: opening a device or a FIFO may itself do something.
pub fn isRegular(path: [:0]const u8) bool {
    if (builtin.os.tag != .linux) return false;
    return regular(linux.AT.FDCWD, path, 0);
}

fn regular(dir: linux.fd_t, path: [:0]const u8, flags: u32) bool {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir, path, flags, .{ .TYPE = true }, &st)) != .SUCCESS) return false;
    return linux.S.ISREG(st.mode);
}

const testing = std.testing;

test "a missing file or a directory is null; a file is read up to the limit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // read only on Linux
    try testing.expectEqual(null, try read(testing.allocator, "/nonexistent/zui", 10));
    try testing.expectEqual(null, try read(testing.allocator, "/", 10));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "hello world" });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/f", .{tmp.sub_path}, 0);
    const got = (try read(testing.allocator, path, 5)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hello", got);
}

test "a FIFO or a device is null: only regular files are read" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // read only on Linux
    try testing.expectEqual(null, try read(testing.allocator, "/dev/null", 10));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/fifo", .{tmp.sub_path}, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, path, linux.S.IFIFO | 0o600, 0)));
    try testing.expectEqual(null, try read(testing.allocator, path, 10));
}
