// SPDX-License-Identifier: MIT

//! The X server's cookie from the user's Xauthority file, as libXau's
//! `XauGetBestAuthByAddr` finds it for a local display (Xau
//! documentation, https://www.x.org/releases/X11R7.7/doc/libXau/Xau.html,
//! and the "Security" chapter of the X protocol for
//! MIT-MAGIC-COOKIE-1). The file is `$XAUTHORITY`, else
//! `~/.Xauthority`: a list of entries, each a big-endian CARD16 family
//! and four CARD16-length-prefixed fields: address, display number,
//! authorization name, data.
//!
//! An entry is ours when its family and address are the connection's
//! (`Address`: FamilyLocal (256) with this host's name for the Unix
//! socket and loopback TCP; #928: FamilyInternet (0) with the four
//! bytes of the server's IPv4 address, FamilyInternet6 (6) with the 16
//! of its IPv6 one), or FamilyWild (65535); its number is the
//! display's, or empty (any display); and its name is
//! MIT-MAGIC-COOKIE-1. The first such entry wins, as libXau's. The file
//! is the user's and may be anything: every length is checked, an entry
//! cut short ends the search, the file is read without blocking (never
//! a FIFO: regular files only) into one buffer sized by its length (at
//! most `max_file` bytes; no stack or grown copies), zeroed before it's
//! freed.

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("wire.zig");

/// The only authorization protocol zui speaks.
pub const name = "MIT-MAGIC-COOKIE-1";

/// The most of an Xauthority file read; past it, the rest is left out.
pub const max_file = 64 << 10;

/// Xauthority families.
pub const family_internet = 0;
pub const family_internet6 = 6;
pub const family_local = 256;
pub const family_wild = 65535;

/// What a connection's cookie is filed under: this host's name
/// (FamilyLocal), or the server's address (FamilyInternet,
/// FamilyInternet6) in network byte order.
pub const Address = union(enum) { local: []const u8, internet: [4]u8, internet6: [16]u8 };

/// The data of the first entry matching `address` and display `number`
/// (its decimal text), borrowed from `bytes`; null when none does (or
/// the file ends in the middle of an entry before one did). Data longer
/// than `wire.max_auth` is passed over.
pub fn find(bytes: []const u8, address: Address, number: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (true) {
        const family = card16(bytes, &at) orelse return null;
        const addr = field(bytes, &at) orelse return null;
        const num = field(bytes, &at) orelse return null;
        const auth_name = field(bytes, &at) orelse return null;
        const data = field(bytes, &at) orelse return null;
        const here = family == family_wild or switch (address) {
            .local => |h| family == family_local and std.mem.eql(u8, addr, h),
            .internet => |a| family == family_internet and std.mem.eql(u8, addr, &a),
            .internet6 => |a| family == family_internet6 and std.mem.eql(u8, addr, &a),
        };
        const display = num.len == 0 or std.mem.eql(u8, num, number);
        if (here and display and std.mem.eql(u8, auth_name, name) and data.len <= wire.max_auth) return data;
    }
}

fn card16(bytes: []const u8, at: *usize) ?u16 {
    if (bytes.len - at.* < 2) return null;
    defer at.* += 2;
    return std.mem.readInt(u16, bytes[at.*..][0..2], .big);
}

fn field(bytes: []const u8, at: *usize) ?[]const u8 {
    const n = card16(bytes, at) orelse return null;
    if (bytes.len - at.* < n) return null;
    defer at.* += n;
    return bytes[at.*..][0..n];
}

/// The Xauthority file's path in `buf`: `xauthority` (`$XAUTHORITY`)
/// when set and not empty, else `home` (`$HOME`) and `.Xauthority`;
/// null without either, or when it doesn't fit.
pub fn path(buf: []u8, xauthority: ?[]const u8, home: ?[]const u8) ?[:0]const u8 {
    if (xauthority) |x| if (x.len > 0) return std.fmt.bufPrintSentinel(buf, "{s}", .{x}, 0) catch null;
    const h = home orelse return null;
    if (h.len == 0) return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.Xauthority", .{h}, 0) catch null;
}

/// A cookie, copied out of the file.
pub const Cookie = struct {
    buf: [wire.max_auth]u8 = undefined,
    len: usize = 0,

    pub fn data(c: *const Cookie) []const u8 {
        return c.buf[0..c.len];
    }
};

/// The cookie for `address` and display `number` in the file at
/// `file`, or null when there's no file, it can't be read, or nothing
/// in it matches: the server may still let us in (`xhost +si:localuser:`).
pub fn load(gpa: std.mem.Allocator, file: [:0]const u8, address: Address, number: []const u8) error{OutOfMemory}!?Cookie {
    if (builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    const rc = linux.open(file, .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st)) != .SUCCESS) return null;
    if (!linux.S.ISREG(st.mode)) return null;
    const buf = try gpa.alloc(u8, @intCast(@min(st.size, max_file)));
    defer {
        std.crypto.secureZero(u8, buf);
        gpa.free(buf);
    }
    var len: usize = 0;
    while (len < buf.len) {
        const n = linux.read(fd, buf[len..].ptr, buf.len - len);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) break else {
                len += n;
            },
            .INTR => {},
            else => return null,
        }
    }
    const d = find(buf[0..len], address, number) orelse return null;
    var c: Cookie = .{ .len = d.len };
    @memcpy(c.buf[0..d.len], d);
    return c;
}

const testing = std.testing;

/// An Xauthority entry (test-only).
fn entry(out: *std.ArrayList(u8), family: u16, address: []const u8, number: []const u8, auth_name: []const u8, data: []const u8) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, family, .big);
    try out.appendSlice(testing.allocator, &b);
    for ([_][]const u8{ address, number, auth_name, data }) |f| {
        std.mem.writeInt(u16, &b, @intCast(f.len), .big);
        try out.appendSlice(testing.allocator, &b);
        try out.appendSlice(testing.allocator, f);
    }
}

test "x11: the Xauthority cookie for this host and display, the first that matches" {
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(testing.allocator);
    try entry(&f, family_local, "other", "0", name, "wrong-host");
    try entry(&f, family_local, "box", "1", name, "wrong-display");
    try entry(&f, family_local, "box", "0", "XDM-AUTHORIZATION-1", "wrong-name");
    try entry(&f, 0, "box", "0", name, "internet"); // FamilyInternet: TCP's
    try entry(&f, family_local, "box", "0", name, "local");
    try entry(&f, family_wild, "", "0", name, "wild");
    try testing.expectEqualStrings("local", find(f.items, .{ .local = "box" }, "0").?);
    try testing.expectEqualStrings("wrong-display", find(f.items, .{ .local = "box" }, "1").?);
    try testing.expectEqualStrings("wild", find(f.items, .{ .local = "elsewhere" }, "0").?);
    try testing.expectEqual(null, find(f.items, .{ .local = "elsewhere" }, "7"));
    // An empty number is any display.
    try entry(&f, family_local, "elsewhere", "", name, "any");
    try testing.expectEqualStrings("any", find(f.items, .{ .local = "elsewhere" }, "7").?);
    // Data longer than a setup request takes is passed over.
    var g: std.ArrayList(u8) = .empty;
    defer g.deinit(testing.allocator);
    const long: [wire.max_auth + 1]u8 = @splat(1);
    try entry(&g, family_wild, "", "", name, &long);
    try entry(&g, family_wild, "", "", name, "short");
    try testing.expectEqualStrings("short", find(g.items, .{ .local = "box" }, "0").?);
}

test "x11: Xauthority entries for TCP: FamilyInternet and Internet6 by the server's address, others passed over" {
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(testing.allocator);
    const v4 = [4]u8{ 10, 0, 0, 2 };
    var v6: [16]u8 = @splat(0);
    v6[0] = 0xfd;
    v6[15] = 7;
    try entry(&f, family_local, "box", "0", name, "local");
    try entry(&f, family_internet, &.{ 10, 0, 0, 3 }, "0", name, "other-v4");
    try entry(&f, family_internet, v6[0..4], "0", name, "v6-bytes-as-v4");
    try entry(&f, family_internet6, &v4, "0", name, "v4-bytes-as-v6");
    try entry(&f, family_internet, &v4, "1", name, "v4-other-display");
    try entry(&f, family_internet, &v6, "0", name, "v6-in-v4-family");
    try entry(&f, family_internet6, &v6, "0", name, "v6");
    try entry(&f, family_internet, &v4, "0", name, "v4");
    try testing.expectEqualStrings("v4", find(f.items, .{ .internet = v4 }, "0").?);
    try testing.expectEqualStrings("v4-other-display", find(f.items, .{ .internet = v4 }, "1").?);
    try testing.expectEqualStrings("v6", find(f.items, .{ .internet6 = v6 }, "0").?);
    try testing.expectEqualStrings("local", find(f.items, .{ .local = "box" }, "0").?);
    // A host named like an address's bytes is still a name.
    try testing.expectEqual(null, find(f.items, .{ .local = &v4 }, "0"));
    try testing.expectEqual(null, find(f.items, .{ .internet = .{ 10, 0, 0, 9 } }, "0"));
    // Wild matches every address.
    try entry(&f, family_wild, "", "5", name, "wild");
    try testing.expectEqualStrings("wild", find(f.items, .{ .internet6 = v6 }, "5").?);
    try testing.expectEqualStrings("wild", find(f.items, .{ .internet = v4 }, "5").?);
    // Cut anywhere before its entry: nothing; past it, found; a byte
    // flipped anywhere: whatever it finds is one of the file's.
    var g: std.ArrayList(u8) = .empty;
    defer g.deinit(testing.allocator);
    try entry(&g, family_internet6, &v6, "0", name, "no");
    try entry(&g, family_internet, &v4, "0", name, "yes");
    for (0..g.items.len) |n| try testing.expectEqual(null, find(g.items[0..n], .{ .internet = v4 }, "0"));
    try testing.expectEqualStrings("yes", find(g.items, .{ .internet = v4 }, "0").?);
    for (0..g.items.len) |i| for (0..8) |bit| {
        g.items[i] ^= @as(u8, 1) << @intCast(bit);
        defer g.items[i] ^= @as(u8, 1) << @intCast(bit);
        if (find(g.items, .{ .internet = v4 }, "0")) |d| try testing.expect(d.len <= g.items.len);
    };
}

test "x11: an Xauthority file cut anywhere finds what came before, never reads past" {
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(testing.allocator);
    try entry(&f, family_local, "other", "0", name, "no");
    const first = f.items.len;
    try entry(&f, family_local, "box", "0", name, "yes");
    for (0..f.items.len) |n| try testing.expectEqual(null, find(f.items[0..n], .{ .local = "box" }, "0"));
    try testing.expectEqualStrings("yes", find(f.items, .{ .local = "box" }, "0").?);
    // What comes after the match can be anything.
    try f.appendSlice(testing.allocator, &.{ 0xff, 0xff, 0xff });
    for (f.items.len - 3..f.items.len + 1) |n| try testing.expectEqualStrings("yes", find(f.items[0..n], .{ .local = "box" }, "0").?);
    try testing.expectEqual(null, find(f.items[0..first], .{ .local = "box" }, "0"));
    // A length past the end: nothing, no panic.
    var bad = [_]u8{ 1, 0, 0xff, 0xff, 'a' };
    try testing.expectEqual(null, find(&bad, .{ .local = "box" }, "0"));
}

test "x11: the Xauthority path is $XAUTHORITY, else ~/.Xauthority" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/run/x", path(&buf, "/run/x", "/home/a").?);
    try testing.expectEqualStrings("/home/a/.Xauthority", path(&buf, "", "/home/a").?);
    try testing.expectEqualStrings("/home/a/.Xauthority", path(&buf, null, "/home/a").?);
    try testing.expectEqual(null, path(&buf, null, null));
    try testing.expectEqual(null, path(&buf, null, ""));
    const long: [80]u8 = @splat('a');
    try testing.expectEqual(null, path(&buf, &long, null));
}

test "x11: the cookie loads from a file, none from a missing one, and out of memory is an error" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // files.read: Linux only
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(testing.allocator);
    try entry(&f, family_local, "box", "3", name, "0123456789abcdef");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "xauth", .data = f.items });
    var buf: [256]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/xauth", .{tmp.sub_path}, 0);
    const c = (try load(testing.allocator, p, .{ .local = "box" }, "3")).?;
    try testing.expectEqualStrings("0123456789abcdef", c.data());
    try testing.expectEqual(null, try load(testing.allocator, p, .{ .local = "box" }, "4"));
    const missing = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/nope", .{tmp.sub_path}, 0);
    try testing.expectEqual(null, try load(testing.allocator, missing, .{ .local = "box" }, "3"));
    const again = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/xauth", .{tmp.sub_path}, 0);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, load(failing.allocator(), again, .{ .local = "box" }, "3"));
    // One block, as long as the file, never grown or moved (so no copy
    // is left behind; its zeroing before `free` a debug build's
    // `Allocator.free` hides: it fills the block first).
    var watch: Watch = .{};
    _ = (try load(watch.allocator(), again, .{ .local = "box" }, "3")).?;
    try testing.expectEqual(1, watch.allocs);
    try testing.expectEqual(f.items.len, watch.largest);
}

/// An allocator that counts blocks and refuses to grow or move one
/// (test-only).
const Watch = struct {
    allocs: usize = 0,
    largest: usize = 0,

    fn allocator(w: *Watch) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        w.allocs += 1;
        w.largest = @max(w.largest, n);
        return testing.allocator.rawAlloc(n, a, ra);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        @panic("an Xauthority buffer grew");
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        @panic("an Xauthority buffer moved");
    }
    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, a, ra);
    }
};
