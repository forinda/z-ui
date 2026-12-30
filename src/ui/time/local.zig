// SPDX-License-Identifier: MIT

//! The system's time zone, as the C library finds it on Linux:
//!
//! - `$TZ` unset: `/etc/localtime`, a TZif file (usually a link into
//!   the tz database, `/usr/share/zoneinfo/Europe/Paris`, whose path
//!   after `zoneinfo/` names the zone);
//! - `$TZ` empty: UTC;
//! - `$TZ` a name (`Europe/Paris`, `:Europe/Paris`): the file of that
//!   name under `$TZDIR`, else `/usr/share/zoneinfo`; an absolute path
//!   (`/srv/zones/Paris`) is read as given;
//! - anything else, with a leading `:` or not: a POSIX TZ string
//!   (`EST5EDT,M3.2.0,M11.1.0`), as glibc reads it when no file has
//!   that name.
//!
//! What can't be read or isn't a zone gives UTC, logged at info. The
//! environment is untrusted: a name with `..`, a NUL or over 255 bytes
//! is refused before any file is opened. Files are read whole and
//! capped (`tzif.max_bytes`); only regular files, checked before they
//! are opened (a device or FIFO at the path isn't opened) and again on
//! the open file, which is what is read.
//!
//! Spec: https://pubs.opengroup.org/onlinepubs/9799919799/basedefs/V1_chap08.html
//! (`TZ`), https://www.gnu.org/software/libc/manual/html_node/TZ-Variable.html,
//! https://man7.org/linux/man-pages/man5/localtime.5.html

const std = @import("std");
const builtin = @import("builtin");
const files = @import("../platform/wayland/files.zig");
const tzif = @import("tzif.zig");
const zone = @import("zone.zig");
const Zone = zone.Zone;
const windows_zone = @import("windows_zone.zig");

const log = std.log.scoped(.time);

/// The longest zone name `$TZ` may give, in bytes (`NAME_MAX`).
pub const max_name = 255;

/// Where the system's zone files are; tests point these at a tree of
/// their own.
pub const Options = struct {
    /// The system's zone when `$TZ` is unset.
    localtime: [:0]const u8 = "/etc/localtime",
    /// The tz database when `$TZDIR` is unset or empty.
    zoneinfo: []const u8 = "/usr/share/zoneinfo",
};

/// The local zone `loadLocal` found, and the text its name borrows.
/// Caller frees with `deinit`.
pub const Local = struct {
    zone: Zone,
    /// A POSIX TZ string's copy (its zone's name); empty otherwise.
    text: []u8 = &.{},

    /// Frees the zone and its text.
    pub fn deinit(l: *Local, gpa: std.mem.Allocator) void {
        l.zone.deinit(gpa);
        gpa.free(l.text);
        l.* = undefined;
    }
};

/// The system's time zone, found from `env`'s `TZ` and `TZDIR` as the
/// file header says; UTC (logged at info) when it can't be read, and on
/// systems other than Linux.
/// On Windows (#584) the zone `GetDynamicTimeZoneInformation` says, named by CLDR's IANA name for its key
/// (`windows_zone.zig`); `env` unread there. ponytail: macOS gives UTC until #585.
/// Read once, when called: `Ui.run` follows a change (timedate1 on the
/// system bus, else `stamp` every few minutes) by calling it again.
pub fn loadLocal(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, opts: Options) error{OutOfMemory}!Local {
    if (builtin.os.tag == .windows) return windowsLocal(gpa);
    if (builtin.os.tag != .linux) {
        log.info("the system's time zone is read on Linux and Windows only: UTC", .{});
        return .{ .zone = .utc };
    }
    const tz = env.get("TZ") orelse {
        if (try fromLocaltime(gpa, opts.localtime)) |z| return .{ .zone = z };
        log.info("{s} isn't a time zone that can be read: UTC", .{opts.localtime});
        return .{ .zone = .utc };
    };
    // POSIX: empty is UTC; a leading colon is the implementation's:
    // glibc drops it and reads a file, then a POSIX string.
    const name = if (tz.len > 0 and tz[0] == ':') tz[1..] else tz;
    if (name.len == 0) return .{ .zone = .utc };
    if (try fromName(gpa, env, opts, name)) |z| return .{ .zone = z };
    // glibc: a POSIX string, colon or not, once no file has the name.
    if (Zone.parsePosix(name)) |_| {
        const text = try gpa.dupe(u8, name);
        // Parsed once already: the same text parses again.
        return .{ .zone = Zone.parsePosix(text) catch unreachable, .text = text };
    } else |_| {}
    log.info("TZ names no time zone that can be read ({d} bytes): UTC", .{tz.len});
    return .{ .zone = .utc };
}

/// `Zone.load`'s work (#1005): a zone by its name in the tree.
pub fn loadNamed(gpa: std.mem.Allocator, name: []const u8, opts: Zone.LoadOptions) error{ NotFound, OutOfMemory }!Zone {
    // ponytail: Linux only, until #584 and #585 find the tree elsewhere.
    if (builtin.os.tag != .linux) return error.NotFound;
    if (name.len == 0 or name[0] == '/') return error.NotFound;
    var none: std.process.Environ.Map = .init(gpa);
    defer none.deinit();
    const env = opts.env orelse &none;
    return try fromName(gpa, env, .{ .zoneinfo = opts.zoneinfo }, name) orelse error.NotFound;
}

/// The zone of `path` (`/etc/localtime`), named by its link after
/// `zoneinfo/`, else by `path`; null when it can't be read.
fn fromLocaltime(gpa: std.mem.Allocator, path: [:0]const u8) error{OutOfMemory}!?Zone {
    var link: [4096]u8 = undefined;
    const rc = std.os.linux.readlink(path, &link, link.len);
    const name = if (std.os.linux.errno(rc) == .SUCCESS and rc < link.len) zoneName(link[0..rc]) orelse path else path;
    return fromFile(gpa, name, path);
}

/// The zone `$TZ` names (`name`, its colon gone): an absolute path, or
/// a file under `$TZDIR` or `opts.zoneinfo`; null when refused or
/// unreadable.
fn fromName(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, opts: Options, name: []const u8) error{OutOfMemory}!?Zone {
    if (std.mem.indexOfScalar(u8, name, 0) != null) return null;
    var buf: [4096]u8 = undefined;
    if (name[0] == '/') {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return null;
        return fromFile(gpa, zoneName(name) orelse name, path);
    }
    // A name stays inside the tree: no `..` anywhere, as glibc refuses.
    if (name.len > max_name or std.mem.indexOf(u8, name, "..") != null) return null;
    const tzdir = env.get("TZDIR") orelse "";
    const dir = if (tzdir.len > 0) tzdir else opts.zoneinfo;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0) catch return null;
    return fromFile(gpa, name, path);
}

/// The TZif file at `path`, named `name`; null when it can't be read
/// or isn't TZif.
fn fromFile(gpa: std.mem.Allocator, name: []const u8, path: [:0]const u8) error{OutOfMemory}!?Zone {
    // A device or FIFO isn't opened at all ($TZ=/dev/watchdog). The path
    // is resolved again by `read`: one swapped for a device in between
    // (by someone who can already write where it points) is opened
    // non-blocking and never as our terminal, then refused by `read`'s
    // check of the open file before a byte is read. Pinning the inode
    // (O_PATH, then /proc/self/fd) would close even that, at the cost of
    // needing /proc.
    if (!files.isRegular(path)) return null;
    // One byte past the cap: a file that long is refused by the parser.
    const bytes = try files.read(gpa, path, tzif.max_bytes + 1) orelse return null;
    defer gpa.free(bytes);
    return Zone.parseTzif(gpa, name, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => null,
    };
}

/// The zone name in a path into the tz database: what follows its last
/// `zoneinfo/` (and `posix/`, the tree's copy of itself); null when
/// there's none.
fn zoneName(path: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOf(u8, path, "zoneinfo/") orelse return null;
    const rest = path[at + "zoneinfo/".len ..];
    const name = if (std.mem.startsWith(u8, rest, "posix/")) rest["posix/".len..] else rest;
    return if (name.len > 0) name else null;
}

/// A fingerprint of the zone file at `path` (`/etc/localtime`): where
/// its link points and the file's identity, size and change time. It
/// changes when the link is moved to another zone or the file is
/// replaced or rewritten; cheap enough to check every few minutes
/// (`Ui.run` without timedate1). 0 off Linux.
pub fn stamp(path: [:0]const u8) u64 {
    if (builtin.os.tag != .linux) return 0;
    var h: std.hash.Wyhash = .init(0);
    var link: [4096]u8 = undefined;
    const rc = std.os.linux.readlink(path, &link, link.len);
    if (std.os.linux.errno(rc) == .SUCCESS and rc <= link.len) h.update(link[0..rc]);
    var st: std.os.linux.Statx = undefined;
    const mask: std.os.linux.STATX = .{ .INO = true, .SIZE = true, .MTIME = true, .CTIME = true };
    if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, path, 0, mask, &st)) == .SUCCESS) {
        h.update(std.mem.asBytes(&st.ino));
        h.update(std.mem.asBytes(&st.dev_major));
        h.update(std.mem.asBytes(&st.dev_minor));
        h.update(std.mem.asBytes(&st.size));
        h.update(std.mem.asBytes(&st.mtime));
        h.update(std.mem.asBytes(&st.ctime));
    } else h.update("missing");
    return h.final();
}

/// #584: the local zone on Windows: its rule from `GetDynamicTimeZoneInformation`, named by CLDR's IANA name
/// for its key, else the key itself (copied into `Local.text`). Failing, UTC (logged at info).
fn windowsLocal(gpa: std.mem.Allocator) error{OutOfMemory}!Local {
    const api = @import("../platform/win32/api.zig");
    var dz: api.DYNAMIC_TIME_ZONE_INFORMATION = std.mem.zeroes(api.DYNAMIC_TIME_ZONE_INFORMATION);
    if (api.GetDynamicTimeZoneInformation(&dz) == api.TIME_ZONE_ID_INVALID) {
        log.info("Windows gave no time zone: UTC", .{});
        return .{ .zone = .utc };
    }
    var key_buf: [128 * 3]u8 = undefined;
    const key_units = std.mem.sliceTo(&dz.TimeZoneKeyName, 0);
    const key = key_buf[0..std.unicode.wtf16LeToWtf8(&key_buf, key_units)];
    const info: windows_zone.Info = .{
        .bias = dz.Bias,
        .standard_bias = dz.StandardBias,
        .daylight_bias = dz.DaylightBias,
        .standard_date = timeOf(dz.StandardDate),
        .daylight_date = timeOf(dz.DaylightDate),
        .key = key,
        .dynamic_daylight_disabled = dz.DynamicDaylightTimeDisabled != 0,
    };
    const rule = windows_zone.ruleOf(info);
    if (windows_zone.ianaOf(key)) |name| return .{ .zone = .{ .rule = .{ .posix = rule }, .name = name } };
    // No IANA name: named as Windows names it, or by its offset when it names it nothing.
    log.info("Windows' time zone \"{s}\" has no IANA name in CLDR's table", .{key});
    const text = try gpa.dupe(u8, if (key.len == 0) rule.abbreviation.slice() else key);
    return .{ .zone = .{ .rule = .{ .posix = rule }, .name = text }, .text = text };
}

fn timeOf(t: anytype) windows_zone.SystemTime {
    return .{ .year = t.wYear, .month = t.wMonth, .day_of_week = t.wDayOfWeek, .day = t.wDay, .hour = t.wHour, .minute = t.wMinute, .second = t.wSecond, .milliseconds = t.wMilliseconds };
}

const testing = std.testing;
const calendar = @import("calendar.zig");
const paris = @embedFile("testdata/zoneinfo/Europe_Paris");
const new_york = @embedFile("testdata/zoneinfo/America_New_York");

/// A zoneinfo tree in a temporary directory: `zoneinfo/Europe/Paris`,
/// `zoneinfo/America/New_York`, and `localtime` made by each test.
const Tree = struct {
    tmp: testing.TmpDir,
    buf: [512]u8 = undefined,

    fn init() !Tree {
        var t: Tree = .{ .tmp = testing.tmpDir(.{}) };
        errdefer t.tmp.cleanup();
        try t.tmp.dir.createDirPath(testing.io, "zoneinfo/Europe");
        try t.tmp.dir.createDirPath(testing.io, "zoneinfo/America");
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "zoneinfo/Europe/Paris", .data = paris });
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "zoneinfo/America/New_York", .data = new_york });
        return t;
    }

    fn deinit(t: *Tree) void {
        t.tmp.cleanup();
    }

    /// `sub` inside the tree, as a path from the working directory.
    fn path(t: *Tree, sub: []const u8) [:0]const u8 {
        return std.fmt.bufPrintSentinel(&t.buf, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub }, 0) catch unreachable;
    }
};

/// The tree's options: its `localtime` and `zoneinfo`.
fn treeOptions(t: *Tree, local_buf: *[512]u8, dir_buf: *[512]u8) Options {
    return .{
        .localtime = std.fmt.bufPrintSentinel(local_buf, ".zig-cache/tmp/{s}/localtime", .{t.tmp.sub_path}, 0) catch unreachable,
        .zoneinfo = std.fmt.bufPrint(dir_buf, ".zig-cache/tmp/{s}/zoneinfo", .{t.tmp.sub_path}) catch unreachable,
    };
}

/// The local zone for `TZ` (null: unset) in tree `t`.
fn load(t: *Tree, tz: ?[]const u8) !Local {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    if (tz) |v| try env.put("TZ", v);
    var a: [512]u8 = undefined;
    var b: [512]u8 = undefined;
    return loadLocal(testing.allocator, &env, treeOptions(t, &a, &b));
}

/// The offset `l` has at 2026-07-01 12:00 UTC (summer in the north).
fn julyOffset(l: *const Local) i32 {
    return l.zone.offsetAt(.{ .ns = @as(i128, 1_782_907_200) * std.time.ns_per_s });
}

fn expectUtc(l: *const Local) !void {
    try testing.expectEqualStrings("UTC", l.zone.id());
    try testing.expectEqual(0, julyOffset(l));
}

test "TZ unset: /etc/localtime, named by its link after zoneinfo/" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    try t.tmp.dir.symLink(testing.io, "zoneinfo/Europe/Paris", "localtime", .{});
    var l = try load(&t, null);
    defer l.deinit(testing.allocator);
    try testing.expectEqualStrings("Europe/Paris", l.zone.id());
    try testing.expectEqual(7200, julyOffset(&l));
}

test "TZ unset and /etc/localtime a copy, not a link: read, named by its path" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "localtime", .data = new_york });
    var l = try load(&t, null);
    defer l.deinit(testing.allocator);
    try testing.expectEqualStrings(t.path("localtime"), l.zone.id());
    try testing.expectEqual(-4 * 3600, julyOffset(&l));
}

test "TZ empty, or a colon alone: UTC" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    try t.tmp.dir.symLink(testing.io, "zoneinfo/Europe/Paris", "localtime", .{});
    for ([_][]const u8{ "", ":" }) |tz| {
        var l = try load(&t, tz);
        defer l.deinit(testing.allocator);
        try expectUtc(&l);
    }
}

test "TZ a name, with or without a colon: under TZDIR, else the zoneinfo tree" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    for ([_][]const u8{ "Europe/Paris", ":Europe/Paris" }) |tz| {
        var l = try load(&t, tz);
        defer l.deinit(testing.allocator);
        try testing.expectEqualStrings("Europe/Paris", l.zone.id());
        try testing.expectEqual(7200, julyOffset(&l));
    }
    // TZDIR wins over the default tree.
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TZ", "Paris");
    var dir_buf: [512]u8 = undefined;
    try env.put("TZDIR", try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}/zoneinfo/Europe", .{t.tmp.sub_path}));
    var l = try loadLocal(testing.allocator, &env, .{ .localtime = "/nonexistent-zui/localtime", .zoneinfo = "/nonexistent-zui" });
    defer l.deinit(testing.allocator);
    try testing.expectEqualStrings("Paris", l.zone.id());
    try testing.expectEqual(7200, julyOffset(&l));
}

test "#1005: Zone.load: a zone by name, from TZDIR else the tree; hostile names refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    var a: [512]u8 = undefined;
    var b: [512]u8 = undefined;
    const tree = treeOptions(&t, &a, &b).zoneinfo;
    var z = try Zone.load(testing.allocator, "Europe/Paris", .{ .zoneinfo = tree });
    defer z.deinit(testing.allocator);
    try testing.expectEqualStrings("Europe/Paris", z.id());
    try testing.expectEqual(7200, z.offsetAt(.{ .ns = @as(i128, 1_782_907_200) * std.time.ns_per_s }));
    // TZDIR first.
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var dir_buf: [512]u8 = undefined;
    try env.put("TZDIR", try std.fmt.bufPrint(&dir_buf, "{s}/America", .{tree}));
    var ny = try Zone.load(testing.allocator, "New_York", .{ .env = &env, .zoneinfo = "/nonexistent-zui" });
    defer ny.deinit(testing.allocator);
    try testing.expectEqualStrings("New_York", ny.id());
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "zoneinfo/zone1970.tab", .data = "# not a zone\n" });
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "outside", .data = paris });
    const long: [max_name + 1]u8 = @splat('a');
    var cwd_buf: [4096]u8 = undefined;
    const cwd = cwd_buf[0..try std.process.currentPath(testing.io, &cwd_buf)];
    var abs_buf: [4608]u8 = undefined;
    const abs = try std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ cwd, t.path("zoneinfo/Europe/Paris") });
    for ([_][]const u8{ "", "Nowhere/City", "Europe", "zone1970.tab", "../outside", "Europe/../../outside", "Europe/Paris\x00", abs, &long }) |name| {
        try testing.expectError(error.NotFound, Zone.load(testing.allocator, name, .{ .zoneinfo = tree }));
    }
    // Out of memory: nothing left behind.
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, dir: []const u8) !void {
            var zz = Zone.load(gpa, "Europe/Paris", .{ .zoneinfo = dir }) catch |e| return if (e == error.NotFound) error.Unexpected else e;
            zz.deinit(gpa);
        }
    }.f, .{tree});
}

test "TZ an absolute path: read as given, named after zoneinfo/" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    var cwd_buf: [4096]u8 = undefined;
    const cwd = cwd_buf[0..try std.process.currentPath(testing.io, &cwd_buf)];
    var buf: [4608]u8 = undefined;
    const abs = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ cwd, t.path("zoneinfo/America/New_York") });
    var l = try load(&t, abs);
    defer l.deinit(testing.allocator);
    try testing.expectEqualStrings("America/New_York", l.zone.id());
    try testing.expectEqual(-4 * 3600, julyOffset(&l));
}

test "TZ a POSIX string: its rules, named by it; with a colon too, no file of that name being found (glibc)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    var l = try load(&t, "EST5EDT,M3.2.0,M11.1.0");
    defer l.deinit(testing.allocator);
    try testing.expectEqualStrings("EST5EDT,M3.2.0,M11.1.0", l.zone.id());
    try testing.expectEqual(-4 * 3600, julyOffset(&l));
    var colon = try load(&t, ":EST5EDT,M3.2.0,M11.1.0");
    defer colon.deinit(testing.allocator);
    try testing.expectEqualStrings("EST5EDT,M3.2.0,M11.1.0", colon.zone.id());
    try testing.expectEqual(-4 * 3600, julyOffset(&colon));
}

test "TZ names with .., a NUL or over 255 bytes are refused: UTC, nothing outside the tree read" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    // ../zoneinfo/Europe/Paris from the zoneinfo tree is the same file:
    // refused all the same.
    var long: [max_name + 1]u8 = @splat('a');
    @memcpy(long[0..13], "Europe/Paris/");
    for ([_][]const u8{ "../zoneinfo/Europe/Paris", ":Europe/../Europe/Paris", "Europe/Paris\x00", &long }) |tz| {
        var l = try load(&t, tz);
        defer l.deinit(testing.allocator);
        try expectUtc(&l);
    }
}

test "a FIFO, a directory, a dangling link or a file that isn't TZif: UTC, never blocking" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    const fifo = std.os.linux.mknodat(std.os.linux.AT.FDCWD, t.path("zoneinfo/Fifo"), std.os.linux.S.IFIFO | 0o600, 0);
    try testing.expectEqual(.SUCCESS, std.os.linux.errno(fifo));
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "zoneinfo/Junk", .data = "TZif junk" });
    for ([_][]const u8{ "Fifo", "Europe", "Junk", "Nowhere" }) |tz| {
        var l = try load(&t, tz);
        defer l.deinit(testing.allocator);
        try expectUtc(&l);
    }
    // The same as /etc/localtime.
    for ([_][]const u8{ "zoneinfo/Fifo", "zoneinfo/Europe", "zoneinfo/Junk", "zoneinfo/Nowhere" }) |target| {
        t.tmp.dir.deleteFile(testing.io, "localtime") catch {};
        try t.tmp.dir.symLink(testing.io, target, "localtime", .{});
        var l = try load(&t, null);
        defer l.deinit(testing.allocator);
        try expectUtc(&l);
    }
}

test "TZ a path to a FIFO, a directory or a device: UTC, and nothing but a regular file is opened" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var t = try Tree.init();
    defer t.deinit();
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, t.path("zoneinfo/Fifo"), linux.S.IFIFO | 0o600, 0)));
    var cwd_buf: [4096]u8 = undefined;
    const cwd = cwd_buf[0..try std.process.currentPath(testing.io, &cwd_buf)];
    var fifo_buf: [4608]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fifo_buf, "{s}/{s}", .{ cwd, t.path("zoneinfo/Fifo") }, 0);
    var dir_buf: [4608]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "{s}/{s}", .{ cwd, t.path("zoneinfo/Europe") });
    // Opening a device or a FIFO may do something (a terminal, a
    // watchdog, a writer let go): it is never opened.
    const watch: linux.fd_t = @intCast(linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC));
    defer _ = linux.close(watch);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.inotify_add_watch(watch, fifo, linux.IN.OPEN)));
    for ([_][]const u8{ fifo, dir, "/dev/null", ":/dev/null" }) |tz| {
        var l = try load(&t, tz);
        defer l.deinit(testing.allocator);
        try expectUtc(&l);
    }
    var ev: [256]u8 align(4) = undefined;
    try testing.expectEqual(.AGAIN, linux.errno(linux.read(watch, &ev, ev.len)));
}

fn loadEach(gpa: std.mem.Allocator, opts: Options) !void {
    for ([_]?[]const u8{ null, "Europe/Paris", "EST5EDT,M3.2.0,M11.1.0", "Nowhere", "" }) |tz| {
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        if (tz) |v| try env.put("TZ", v);
        var l = try loadLocal(gpa, &env, opts);
        l.deinit(gpa);
    }
}

test "loadLocal frees what it took when memory runs out" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    try t.tmp.dir.symLink(testing.io, "zoneinfo/Europe/Paris", "localtime", .{});
    var a: [512]u8 = undefined;
    var b: [512]u8 = undefined;
    try testing.checkAllAllocationFailures(testing.allocator, loadEach, .{treeOptions(&t, &a, &b)});
}

test "the local zone's today: Paris after 22:00 UTC in summer is tomorrow" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    var l = try load(&t, "Europe/Paris");
    defer l.deinit(testing.allocator);
    // 2026-07-01 22:30 UTC is 2 July 00:30 in Paris.
    const at: zone.Instant = .{ .ns = (@as(i128, 1_782_907_200) + 10 * 3600 + 1800) * std.time.ns_per_s };
    const local: zone.ZonedDateTime = .{ .instant = at, .zone = &l.zone };
    try testing.expectEqual(calendar.PlainDate{ .year = 2026, .month = 7, .day = 2 }, local.local().date);
}

test "stamp changes when /etc/localtime is linked to another zone or rewritten, not otherwise" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t = try Tree.init();
    defer t.deinit();
    try t.tmp.dir.symLink(testing.io, "zoneinfo/Europe/Paris", "localtime", .{});
    const paris_stamp = stamp(t.path("localtime"));
    try testing.expectEqual(paris_stamp, stamp(t.path("localtime")));
    try t.tmp.dir.deleteFile(testing.io, "localtime");
    try t.tmp.dir.symLink(testing.io, "zoneinfo/America/New_York", "localtime", .{});
    try testing.expect(stamp(t.path("localtime")) != paris_stamp);
    // A copy rewritten in place (no link): its size changes.
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "copy", .data = paris });
    const before = stamp(t.path("copy"));
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "copy", .data = new_york });
    try testing.expect(stamp(t.path("copy")) != before);
    // Missing is a stamp of its own.
    try testing.expect(stamp(t.path("none")) != before);
}
