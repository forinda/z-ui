// SPDX-License-Identifier: MIT

//! #1057: Windows' dragged file lists, portable (tested everywhere; used by `win32/Window.zig`'s drop target and
//! drags out). A drag of files carries `CF_HDROP`: a `DROPFILES` header, then the paths, each NUL-ended, the list
//! ended by another NUL, in UTF-16 when the header's `fWide` says so (else the system's code page). zui's drags
//! carry files as a `text/uri-list` (`core/drag.zig`), so a drop is read into one (`uriListOf`) and a drag out
//! written from one (`hdropOf`). A drop is another app's: every offset and length checked against the bytes.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/shell/clipboard#cf_hdrop,
//! https://learn.microsoft.com/en-us/windows/win32/api/shlobj_core/ns-shlobj_core-dropfiles,
//! https://www.rfc-editor.org/rfc/rfc8089 (file URIs)

const std = @import("std");
const dialog = @import("dialog.zig");

/// `sizeof(DROPFILES)`: `pFiles` (u32), `pt` (two i32), `fNC` (BOOL), `fWide` (BOOL).
pub const header_len = 20;
/// The most files a drop lists; more are left out.
pub const max_files = 1024;
/// The longest path taken, in UTF-16 units (Windows' long paths).
pub const max_path = 32767;

/// A `CF_HDROP`'s paths as a `text/uri-list` (`file:///C:/Users/ada/a%20b.txt`, CRLF after each), or null when it
/// isn't one: too short, its list outside the bytes or not ended, nothing in it. Paths that aren't a drive's
/// (shares, devices) are left out of it, as `dialog.localPathOf` refuses them going the other way; a list of
/// only those is null. A narrow (`fWide` 0) list is read as ASCII, others' bytes left out (ponytail: the system's
/// code page isn't read).
pub fn uriListOf(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!?[]u8 {
    if (bytes.len < header_len) return null;
    const start = std.mem.readInt(u32, bytes[0..4], .little);
    const wide = std.mem.readInt(u32, bytes[16..20], .little) != 0;
    if (start < header_len or start > bytes.len) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    var i: usize = start;
    var files: usize = 0;
    const unit: usize = if (wide) 2 else 1;
    while (true) {
        // One path: units to its NUL.
        path.clearRetainingCapacity();
        var units: usize = 0;
        var ok = true;
        while (true) {
            if (bytes.len - i < unit) {
                out.deinit(gpa);
                return null; // the list runs past the bytes
            }
            const c: u16 = if (wide) std.mem.readInt(u16, bytes[i..][0..2], .little) else bytes[i];
            i += unit;
            if (c == 0) break;
            units += 1;
            if (units > max_path) ok = false;
            if (!ok) continue;
            if (wide) {
                // UTF-16 to UTF-8, a unit at a time; a lone surrogate leaves the path out.
                if (std.unicode.utf16IsHighSurrogate(c)) {
                    if (bytes.len - i < 2) {
                        out.deinit(gpa);
                        return null;
                    }
                    const lo = std.mem.readInt(u16, bytes[i..][0..2], .little);
                    if (!std.unicode.utf16IsLowSurrogate(lo)) {
                        ok = false;
                        continue;
                    }
                    i += 2;
                    units += 1;
                    const cp = std.unicode.utf16DecodeSurrogatePair(&.{ c, lo }) catch unreachable;
                    var b: [4]u8 = undefined;
                    try path.appendSlice(gpa, b[0 .. std.unicode.utf8Encode(cp, &b) catch unreachable]);
                } else if (std.unicode.utf16IsLowSurrogate(c)) {
                    ok = false;
                } else {
                    var b: [4]u8 = undefined;
                    try path.appendSlice(gpa, b[0 .. std.unicode.utf8Encode(c, &b) catch unreachable]);
                }
            } else if (c < 0x80) try path.append(gpa, @intCast(c)) else ok = false;
        }
        if (units == 0) break; // the empty name: the list's end
        if (ok and files < max_files and isDrivePath(path.items)) {
            try appendUri(gpa, &out, path.items);
            files += 1;
        }
    }
    if (out.items.len == 0) {
        out.deinit(gpa);
        return null;
    }
    return try out.toOwnedSlice(gpa);
}

/// `C:\` or `C:/` and more: a drive's path (no share, no device).
pub fn isDrivePath(p: []const u8) bool {
    return p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and (p[2] == '\\' or p[2] == '/');
}

/// `file:///C:/a%20b.txt` and a CRLF: `\` as `/`, the drive's colon kept, the rest as RFC 8089 escapes.
fn appendUri(gpa: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) error{OutOfMemory}!void {
    try fileUri(gpa, out, path);
    try out.appendSlice(gpa, "\r\n");
}

/// A drive's path (`isDrivePath`) as a `file:///C:/...` URI (#1060: a hand-off's files too).
pub fn fileUri(gpa: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) error{OutOfMemory}!void {
    try out.appendSlice(gpa, "file:///");
    try out.appendSlice(gpa, path[0..2]);
    for (path[2..]) |c| {
        if (c == '\\' or c == '/') {
            try out.append(gpa, '/');
        } else if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null) {
            try out.append(gpa, c);
        } else try out.print(gpa, "%{X:0>2}", .{c});
    }
}

/// A `CF_HDROP` (wide) of a `text/uri-list`'s local files, for a drag out; null when it names none (links that
/// aren't a drive's `file:`, malformed lines).
pub fn hdropOf(gpa: std.mem.Allocator, uri_list: []const u8) error{OutOfMemory}!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, header_len);
    std.mem.writeInt(u32, out.items[0..4], header_len, .little);
    std.mem.writeInt(u32, out.items[16..20], 1, .little);
    var files: usize = 0;
    var lines = std.mem.splitScalar(u8, uri_list, '\n');
    // Review: room for the longest path a drop holds (`max_path` units, three bytes each at most, and the slash).
    const buf = try gpa.alloc(u8, 3 * max_path + 1);
    defer gpa.free(buf);
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or files == max_files) continue;
        const path = dialog.localPathOf(line, buf) orelse continue;
        if (!std.unicode.utf8ValidateSlice(path)) continue;
        var it = std.unicode.Utf8View.initUnchecked(path).iterator();
        while (it.nextCodepoint()) |cp| {
            var pair: [2]u16 = undefined;
            const n = std.unicode.utf16CodepointSequenceLength(cp) catch continue;
            if (n == 1) pair[0] = @intCast(cp) else {
                const v = cp - 0x10000;
                pair = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) };
            }
            for (pair[0..n]) |u| try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, u)));
        }
        try out.appendSlice(gpa, &.{ 0, 0 });
        files += 1;
    }
    if (files == 0) {
        out.deinit(gpa);
        return null;
    }
    try out.appendSlice(gpa, &.{ 0, 0 });
    return try out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn testDrop(buf: []u8, wide: bool, paths: []const []const u8) []u8 {
    @memset(buf[0..header_len], 0);
    std.mem.writeInt(u32, buf[0..4], header_len, .little);
    std.mem.writeInt(u32, buf[16..20], @intFromBool(wide), .little);
    var n: usize = header_len;
    for (paths) |p| {
        if (wide) {
            const w = std.unicode.utf8ToUtf16LeAlloc(testing.allocator, p) catch unreachable;
            defer testing.allocator.free(w);
            for (w) |u| {
                std.mem.writeInt(u16, buf[n..][0..2], u, .little);
                n += 2;
            }
            buf[n] = 0;
            buf[n + 1] = 0;
            n += 2;
        } else {
            @memcpy(buf[n..][0..p.len], p);
            n += p.len;
            buf[n] = 0;
            n += 1;
        }
    }
    const end: usize = if (wide) 2 else 1;
    @memset(buf[n..][0..end], 0);
    return buf[0 .. n + end];
}

test "#1057: a drop of files read as a URI list: wide and narrow, escapes, shares left out" {
    var buf: [512]u8 = undefined;
    const got = (try uriListOf(testing.allocator, testDrop(&buf, true, &.{ "C:\\Users\\ada\\a b.txt", "D:\\naïve 😀.png", "\\\\server\\share\\x" }))).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("file:///C:/Users/ada/a%20b.txt\r\nfile:///D:/na%C3%AFve%20%F0%9F%98%80.png\r\n", got);
    const narrow = (try uriListOf(testing.allocator, testDrop(&buf, false, &.{"C:\\x.txt"}))).?;
    defer testing.allocator.free(narrow);
    try testing.expectEqualStrings("file:///C:/x.txt\r\n", narrow);
    try testing.expectEqual(@as(?[]u8, null), try uriListOf(testing.allocator, testDrop(&buf, true, &.{"\\\\server\\share"})));
}

test "#1057: a drop that isn't one: short, its list outside, never ended, empty; every prefix and byte flip" {
    var buf: [512]u8 = undefined;
    const good = testDrop(&buf, true, &.{ "C:\\a.txt", "C:\\b.txt" });
    try testing.expectEqual(@as(?[]u8, null), try uriListOf(testing.allocator, good[0..10]));
    var bad: [512]u8 = undefined;
    @memcpy(bad[0..good.len], good);
    std.mem.writeInt(u32, bad[0..4], 9999, .little);
    try testing.expectEqual(@as(?[]u8, null), try uriListOf(testing.allocator, bad[0..good.len]));
    // Review: the empty list in a buffer of its own, `good` kept for the cuts and flips.
    var empty_buf: [64]u8 = undefined;
    try testing.expectEqual(@as(?[]u8, null), try uriListOf(testing.allocator, testDrop(&empty_buf, true, &.{})));
    for (0..good.len) |n| if (try uriListOf(testing.allocator, good[0..n])) |x| testing.allocator.free(x);
    for (0..good.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        @memcpy(bad[0..good.len], good);
        bad[i] ^= x;
        if (try uriListOf(testing.allocator, bad[0..good.len])) |y| testing.allocator.free(y);
    };
}

test "#1057: a drag out's files as CF_HDROP and read back the same; links and shares left out" {
    const list = "file:///C:/Users/ada/a%20b.txt\r\nhttps://example.com\r\nfile:////server/share/x\r\n# a comment\r\nfile:///D:/na%C3%AFve%20%F0%9F%98%80.png\r\n";
    const hdrop = (try hdropOf(testing.allocator, list)).?;
    defer testing.allocator.free(hdrop);
    const back = (try uriListOf(testing.allocator, hdrop)).?;
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("file:///C:/Users/ada/a%20b.txt\r\nfile:///D:/na%C3%AFve%20%F0%9F%98%80.png\r\n", back);
    try testing.expectEqual(@as(?[]u8, null), try hdropOf(testing.allocator, "https://example.com\r\n"));
}

test "#1057 review: a drag out's path past 4096 bytes still goes as CF_HDROP" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, "file:///C:");
    for (0..21) |_| {
        try list.append(testing.allocator, '/');
        try list.appendNTimes(testing.allocator, 'd', 200);
    }
    try list.appendSlice(testing.allocator, "/a.txt\r\n");
    const hdrop = (try hdropOf(testing.allocator, list.items)).?;
    defer testing.allocator.free(hdrop);
    const back = (try uriListOf(testing.allocator, hdrop)).?;
    defer testing.allocator.free(back);
    try testing.expectEqualStrings(list.items, back);
}

test "#1057: out of memory reading and writing: an error, nothing left allocated" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var buf: [256]u8 = undefined;
            if (try uriListOf(gpa, testDrop(&buf, true, &.{ "C:\\a b.txt", "C:\\c.txt" }))) |x| gpa.free(x);
            if (try hdropOf(gpa, "file:///C:/a%20b.txt\r\n")) |x| gpa.free(x);
        }
    }.run, .{});
}
