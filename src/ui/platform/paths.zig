// SPDX-License-Identifier: MIT

//! Where an app keeps its files: configuration, data, caches and state,
//! one directory of each per app id. On Linux these follow the XDG Base
//! Directory spec
//! (https://specifications.freedesktop.org/basedir-spec/latest/):
//! `$XDG_CONFIG_HOME`, `$XDG_DATA_HOME`, `$XDG_CACHE_HOME` and
//! `$XDG_STATE_HOME`, each with the app id appended, or `~/.config`,
//! `~/.local/share`, `~/.cache` and `~/.local/state` when unset. A
//! relative value is invalid by the spec and ignored, as if unset.
//!
//! On Windows (#1054) as Windows apps keep theirs: configuration and data
//! roam, under `%APPDATA%`; caches and state stay on the machine, under
//! `%LOCALAPPDATA%`; each with the app id appended, or
//! `%USERPROFILE%\AppData\Roaming` and `...\Local` when unset or
//! relative (https://learn.microsoft.com/en-us/windows/win32/shell/knownfolderid).
//!
//! Nothing is created here: `create` makes a directory when the app first
//! writes into it, the user's alone (mode 0700 as the spec asks; on
//! Windows an ACL for the user, inherited by what's inside).

const std = @import("std");
const app_id = @import("app_id.zig");
const acl = @import("win32/acl.zig");

/// The four directories of one app, absolute paths ending in the app id.
/// Caller frees with `deinit`.
pub const Dirs = struct {
    /// Settings the user would carry to another machine (`Settings`).
    config: []u8,
    /// Files the app makes and keeps (databases, downloads).
    data: []u8,
    /// Files the app can make again; safe to delete.
    cache: []u8,
    /// State kept across runs but not worth carrying elsewhere: window
    /// geometry, recent files, history.
    state: []u8,

    /// Frees the four paths.
    pub fn deinit(d: *Dirs, gpa: std.mem.Allocator) void {
        inline for (.{ d.config, d.data, d.cache, d.state }) |p| gpa.free(p);
        d.* = undefined;
    }
};

/// Why `dirs` gave no directories.
pub const Error = error{
    /// `app_id` isn't a reverse DNS name (`app_id.valid`); it would be a
    /// path of its own (`..`, `/`) otherwise.
    InvalidAppId,
    /// `$HOME` is unset or relative and a variable that would stand in for
    /// it is too.
    NoHome,
    OutOfMemory,
};

/// Which system's layout `dirsFor` follows.
pub const Layout = enum { xdg, windows };

/// The layout of the system zui runs on: Windows' there, else XDG's.
// ponytail: macOS (~/Library/Application Support, ~/Library/Caches)
// gets its own with its backend (E9); XDG's meanwhile.
pub const native_layout: Layout = if (@import("builtin").os.tag == .windows) .windows else .xdg;

/// The app's directories from the environment (`std.process.Init.environ_map`),
/// in the system's layout (`native_layout`). Caller frees with
/// `Dirs.deinit`. Paths only: nothing is created (`create`).
pub fn dirs(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, id: []const u8) Error!Dirs {
    return dirsFor(gpa, env, id, native_layout);
}

/// `dirs` in `layout`, whatever the system: both are worked out from the
/// environment alone, so each is tested everywhere.
pub fn dirsFor(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, id: []const u8, layout: Layout) Error!Dirs {
    if (!app_id.valid(id)) return error.InvalidAppId;
    const Base = struct { variable: []const u8, under: []const u8 };
    const bases: [4]Base = switch (layout) {
        .xdg => .{ .{ .variable = "XDG_CONFIG_HOME", .under = ".config" }, .{ .variable = "XDG_DATA_HOME", .under = ".local/share" }, .{ .variable = "XDG_CACHE_HOME", .under = ".cache" }, .{ .variable = "XDG_STATE_HOME", .under = ".local/state" } },
        .windows => .{ .{ .variable = "APPDATA", .under = "AppData\\Roaming" }, .{ .variable = "APPDATA", .under = "AppData\\Roaming" }, .{ .variable = "LOCALAPPDATA", .under = "AppData\\Local" }, .{ .variable = "LOCALAPPDATA", .under = "AppData\\Local" } },
    };
    var out: [4][]u8 = undefined;
    var made: usize = 0;
    errdefer for (out[0..made]) |p| gpa.free(p);
    for (bases) |b| {
        out[made] = try base(gpa, env, layout, b.variable, b.under, id);
        made += 1;
    }
    return .{ .config = out[0], .data = out[1], .cache = out[2], .state = out[3] };
}

/// Makes the directory at `path` and any missing parents, if not there
/// yet: the user's alone, mode 0700 (as the spec asks of base
/// directories it creates). On Windows (#1054) it gets an ACL for the
/// current user, inherited by what's made inside it, whether it was made
/// now or found (so a folder an earlier failure left is put right); one
/// made now whose ACL can't be set is removed again, and that, or a path
/// past `max_wide_path`, is `AccessDenied`: never left open to others.
pub fn create(io: std.Io, path: []const u8) std.Io.Dir.CreateDirPathError!void {
    if (@import("builtin").os.tag != .windows) {
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, path, private_dir);
        return;
    }
    // Each folder made, parents too, the user's (review of #1054): one
    // at a time, so a parent made here isn't left open to others.
    var buf: [max_wide_path + 1]u16 = undefined;
    if (acl.wide(&buf, path) == null) return error.AccessDenied; // before anything is made
    var made: [max_made]usize = undefined;
    var n_made: usize = 0;
    errdefer while (n_made > 0) {
        n_made -= 1;
        std.Io.Dir.cwd().deleteDir(io, path[0..made[n_made]]) catch {};
    };
    const root = rootLength(path);
    var i = root;
    while (i <= path.len) : (i += 1) {
        if (i < path.len and path[i] != '\\' and path[i] != '/') continue;
        if (i == root or path[i - 1] == '\\' or path[i - 1] == '/') continue; // a separator doubled
        const part = path[0..i];
        const last = i == path.len or std.mem.trimEnd(u8, path[i..], "\\/").len == 0;
        var fresh = true;
        std.Io.Dir.cwd().createDir(io, part, private_dir) catch |err| switch (err) {
            error.PathAlreadyExists => fresh = false,
            else => return err,
        };
        if (fresh) {
            if (n_made == max_made) return error.AccessDenied;
            made[n_made] = i;
            n_made += 1;
        }
        // The folder asked for is made the user's even when it was there.
        if (fresh or last) acl.ownerOnly(acl.wide(&buf, part).?, .{ .inherit = true }) catch return error.AccessDenied;
        if (last) break;
    }
}

/// The most folders `create` makes for one path.
const max_made = 64;

/// How much of a Windows path is its root, not made: `C:\`, `\\server\share\`.
fn rootLength(p: []const u8) usize {
    if (p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and (p[2] == '\\' or p[2] == '/')) return 3;
    if (p.len >= 2 and isSep(p[0]) and isSep(p[1])) {
        var seps: usize = 0;
        for (p[2..], 2..) |c, k| if (isSep(c)) {
            seps += 1;
            if (seps == 2) return k + 1; // past the share
        };
        return p.len;
    }
    return 0;
}

fn isSep(c: u8) bool {
    return c == '\\' or c == '/';
}

/// `create`, then the directory opened: where the app's own files
/// (`Settings`, `Persisted`) are written.
pub fn createOpen(io: std.Io, path: []const u8) (std.Io.Dir.CreateDirPathError || std.Io.Dir.OpenError)!std.Io.Dir {
    try create(io, path);
    return std.Io.Dir.cwd().openDir(io, path, .{});
}

/// The longest path `create` sets an ACL on, in UTF-16 units (Windows'
/// MAX_PATH less its NUL).
pub const max_wide_path = 259;

/// Mode 0700 where files have modes; the default elsewhere (Windows).
pub const private_dir: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
    .fromMode(0o700)
else
    .default_dir;

fn base(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, layout: Layout, variable: []const u8, under_home: []const u8, id: []const u8) Error![]u8 {
    if (env.get(variable)) |v| if (absolute(v, layout)) return join(gpa, layout, &.{ v, id });
    const home = env.get(switch (layout) {
        .xdg => "HOME",
        .windows => "USERPROFILE",
    }) orelse return error.NoHome;
    if (!absolute(home, layout)) return error.NoHome;
    return join(gpa, layout, &.{ home, under_home, id });
}

/// An absolute path: `/...`; on Windows a drive's folder (`C:\...`,
/// `C:/...`) or a share (`\\server\...`).
fn absolute(p: []const u8, layout: Layout) bool {
    return switch (layout) {
        .xdg => p.len > 0 and p[0] == '/',
        .windows => (p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and (p[2] == '\\' or p[2] == '/')) or
            (p.len >= 3 and isSep(p[0]) and isSep(p[1]) and !isSep(p[2])),
    };
}

/// The parts joined by the layout's separator, without doubling one where
/// a part ends in one.
fn join(gpa: std.mem.Allocator, layout: Layout, parts: []const []const u8) error{OutOfMemory}![]u8 {
    const sep: u8, const ends: []const u8 = switch (layout) {
        .xdg => .{ '/', "/" },
        .windows => .{ '\\', "\\/" },
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (parts, 0..) |part, i| {
        const trimmed = if (i + 1 < parts.len) std.mem.trimEnd(u8, part, ends) else part;
        if (i > 0) try out.append(gpa, sep);
        try out.appendSlice(gpa, trimmed);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn testEnv(pairs: []const [2][]const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(testing.allocator);
    errdefer env.deinit();
    for (pairs) |p| try env.put(p[0], p[1]);
    return env;
}

test "without XDG variables the directories are under HOME" {
    var env = try testEnv(&.{.{ "HOME", "/home/ada" }});
    defer env.deinit();
    var d = try dirsFor(testing.allocator, &env, "org.example.App", .xdg);
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings("/home/ada/.config/org.example.App", d.config);
    try testing.expectEqualStrings("/home/ada/.local/share/org.example.App", d.data);
    try testing.expectEqualStrings("/home/ada/.cache/org.example.App", d.cache);
    try testing.expectEqualStrings("/home/ada/.local/state/org.example.App", d.state);
}

test "XDG variables win, relative ones are ignored" {
    var env = try testEnv(&.{
        .{ "HOME", "/home/ada/" },
        .{ "XDG_CONFIG_HOME", "/cfg/" },
        .{ "XDG_DATA_HOME", "data" }, // relative: invalid, ignored
        .{ "XDG_CACHE_HOME", "" }, // empty: unset
        .{ "XDG_STATE_HOME", "/st" },
    });
    defer env.deinit();
    var d = try dirsFor(testing.allocator, &env, "org.example.App", .xdg);
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings("/cfg/org.example.App", d.config);
    try testing.expectEqualStrings("/home/ada/.local/share/org.example.App", d.data);
    try testing.expectEqualStrings("/home/ada/.cache/org.example.App", d.cache);
    try testing.expectEqualStrings("/st/org.example.App", d.state);
}

test "no usable HOME, or an app id that isn't one, is an error" {
    var none = try testEnv(&.{});
    defer none.deinit();
    try testing.expectError(error.NoHome, dirsFor(testing.allocator, &none, "org.example.App", .xdg));
    var relative = try testEnv(&.{.{ "HOME", "ada" }});
    defer relative.deinit();
    try testing.expectError(error.NoHome, dirsFor(testing.allocator, &relative, "org.example.App", .xdg));
    var all_xdg = try testEnv(&.{
        .{ "XDG_CONFIG_HOME", "/c" }, .{ "XDG_DATA_HOME", "/d" },
        .{ "XDG_CACHE_HOME", "/k" },  .{ "XDG_STATE_HOME", "/s" },
    });
    defer all_xdg.deinit();
    var d = try dirsFor(testing.allocator, &all_xdg, "org.example.App", .xdg);
    d.deinit(testing.allocator);
    var home = try testEnv(&.{.{ "HOME", "/home/ada" }});
    defer home.deinit();
    for ([_][]const u8{ "..", "app", "org.example/../x", "" }) |bad|
        try testing.expectError(error.InvalidAppId, dirsFor(testing.allocator, &home, bad, .xdg));
}

test "create makes the directory and its parents, private, and again is fine" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/a/b/org.example.App", .{tmp.sub_path});
    try create(testing.io, path);
    try create(testing.io, path);
    var dir = try std.Io.Dir.cwd().openDir(testing.io, path, .{});
    defer dir.close(testing.io);
    const st = try dir.stat(testing.io);
    try testing.expectEqual(.directory, st.kind);
    if (@hasDecl(std.Io.File.Permissions, "toMode"))
        try testing.expectEqual(@as(std.posix.mode_t, 0o700), st.permissions.toMode() & 0o777);
}

test "#1054: on Windows config and data under %APPDATA%, cache and state under %LOCALAPPDATA%" {
    var env = try testEnv(&.{
        .{ "APPDATA", "C:\\Users\\ada\\AppData\\Roaming\\" },
        .{ "LOCALAPPDATA", "C:\\Users\\ada\\AppData\\Local" },
        .{ "USERPROFILE", "C:\\Users\\ada" },
        .{ "HOME", "/home/ignored" },
        .{ "XDG_CONFIG_HOME", "/ignored" },
    });
    defer env.deinit();
    var d = try dirsFor(testing.allocator, &env, "org.example.App", .windows);
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings("C:\\Users\\ada\\AppData\\Roaming\\org.example.App", d.config);
    try testing.expectEqualStrings("C:\\Users\\ada\\AppData\\Roaming\\org.example.App", d.data);
    try testing.expectEqualStrings("C:\\Users\\ada\\AppData\\Local\\org.example.App", d.cache);
    try testing.expectEqualStrings("C:\\Users\\ada\\AppData\\Local\\org.example.App", d.state);
}

test "#1054: a missing or relative %APPDATA% or %LOCALAPPDATA% falls back to the profile; none usable is NoHome" {
    var env = try testEnv(&.{
        .{ "APPDATA", "AppData\\Roaming" }, // relative: ignored
        .{ "USERPROFILE", "\\\\server\\home\\ada" }, // a UNC path is absolute
    });
    defer env.deinit();
    var d = try dirsFor(testing.allocator, &env, "org.example.App", .windows);
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings("\\\\server\\home\\ada\\AppData\\Roaming\\org.example.App", d.config);
    try testing.expectEqualStrings("\\\\server\\home\\ada\\AppData\\Local\\org.example.App", d.cache);
    var drive = try testEnv(&.{.{ "LOCALAPPDATA", "D:/Local" }});
    defer drive.deinit();
    try testing.expectError(error.NoHome, dirsFor(testing.allocator, &drive, "org.example.App", .windows)); // config needs a profile
    var none = try testEnv(&.{ .{ "USERPROFILE", "C:" }, .{ "HOME", "/home/ada" } }); // a drive alone isn't a folder
    defer none.deinit();
    try testing.expectError(error.NoHome, dirsFor(testing.allocator, &none, "org.example.App", .windows));
    try testing.expectError(error.InvalidAppId, dirsFor(testing.allocator, &env, "..", .windows));
}

test "#1054: the layout is the system's" {
    try testing.expectEqual(if (@import("builtin").os.tag == .windows) Layout.windows else Layout.xdg, native_layout);
}

test "#1054: on Windows a folder create makes is the user's alone, inherited inside it" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache\\tmp\\{s}\\org.example.App", .{tmp.sub_path});
    try create(testing.io, path);
    var wbuf: [max_wide_path + 1]u16 = undefined;
    const d = acl.describe(acl.wide(&wbuf, path).?).?;
    try testing.expect(d.protected); // not its folder's
    try testing.expectEqual(1, d.aces); // the user's
}

test "#1054 review: on Windows a folder already there (an earlier attempt's) is made the user's too; createOpen's as well" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache\\tmp\\{s}\\there", .{tmp.sub_path});
    try std.Io.Dir.cwd().createDirPath(testing.io, path); // the folder's default ACL
    var wbuf: [max_wide_path + 1]u16 = undefined;
    try testing.expect(!acl.describe(acl.wide(&wbuf, path).?).?.protected);
    try create(testing.io, path);
    try testing.expect(acl.describe(acl.wide(&wbuf, path).?).?.protected);
    var buf2: [256]u8 = undefined;
    const opened = try std.fmt.bufPrint(&buf2, ".zig-cache\\tmp\\{s}\\opened", .{tmp.sub_path});
    var d = try createOpen(testing.io, opened);
    d.close(testing.io);
    try testing.expect(acl.describe(acl.wide(&wbuf, opened).?).?.protected);
}

test "#1054 review: a share written with forward slashes is absolute too" {
    var env = try testEnv(&.{ .{ "APPDATA", "//server/share" }, .{ "USERPROFILE", "C:\\Users\\ada" } });
    defer env.deinit();
    var d = try dirsFor(testing.allocator, &env, "org.example.App", .windows);
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings("//server/share\\org.example.App", d.config);
    try testing.expect(!absolute("//", .windows) and !absolute("///x", .windows));
}

test "#1054 review: a Windows path's root, never made" {
    try testing.expectEqual(3, rootLength("C:\\Users\\ada"));
    try testing.expectEqual(3, rootLength("c:/x"));
    try testing.expectEqual(15, rootLength("\\\\server\\share\\x\\y"));
    try testing.expectEqual(15, rootLength("//server/share/x"));
    try testing.expectEqual(14, rootLength("\\\\server\\share")); // the share alone
    try testing.expectEqual(0, rootLength(".zig-cache\\tmp"));
}

test "#1054 review: on Windows the parents create makes are the user's too, not only the last" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const parent = try std.fmt.bufPrint(&buf, ".zig-cache\\tmp\\{s}\\new", .{tmp.sub_path});
    var buf2: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf2, "{s}\\org.example.App", .{parent});
    try create(testing.io, path);
    var wbuf: [max_wide_path + 1]u16 = undefined;
    try testing.expect(acl.describe(acl.wide(&wbuf, parent).?).?.protected);
    try testing.expect(acl.describe(acl.wide(&wbuf, path).?).?.protected);
    try create(testing.io, path); // there: fine
}
