// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Where an app keeps its files: configuration, data, caches and state,
//! one directory of each per app id. On Linux these follow the XDG Base
//! Directory spec
//! (https://specifications.freedesktop.org/basedir-spec/latest/):
//! `$XDG_CONFIG_HOME`, `$XDG_DATA_HOME`, `$XDG_CACHE_HOME` and
//! `$XDG_STATE_HOME`, each with the app id appended, or `~/.config`,
//! `~/.local/share`, `~/.cache` and `~/.local/state` when unset. A
//! relative value is invalid by the spec and ignored, as if unset.
//!
//! Nothing is created here: `create` makes a directory when the app first
//! writes into it, with mode 0700 as the spec asks.

const std = @import("std");
const app_id = @import("app_id.zig");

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

/// The app's directories from the environment (`std.process.Init.environ_map`).
/// Caller frees with `Dirs.deinit`. Paths only: nothing is created
/// (`create`).
// ponytail: the XDG layout on every system, under $HOME; Windows
// (%APPDATA%, %LOCALAPPDATA%) and macOS (~/Library/Application Support,
// ~/Library/Caches) get their own with their backends (E8, E9).
pub fn dirs(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, id: []const u8) Error!Dirs {
    if (!app_id.valid(id)) return error.InvalidAppId;
    const config = try base(gpa, env, "XDG_CONFIG_HOME", ".config", id);
    errdefer gpa.free(config);
    const data = try base(gpa, env, "XDG_DATA_HOME", ".local/share", id);
    errdefer gpa.free(data);
    const cache = try base(gpa, env, "XDG_CACHE_HOME", ".cache", id);
    errdefer gpa.free(cache);
    const state = try base(gpa, env, "XDG_STATE_HOME", ".local/state", id);
    return .{ .config = config, .data = data, .cache = cache, .state = state };
}

/// Makes the directory at `path` and any missing parents, mode 0700 (as
/// the spec asks of base directories it creates), if not there yet.
pub fn create(io: std.Io, path: []const u8) std.Io.Dir.CreateDirPathError!void {
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, path, private_dir);
}

/// Mode 0700 where files have modes; the default elsewhere (Windows).
pub const private_dir: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
    .fromMode(0o700)
else
    .default_dir;

fn base(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, variable: []const u8, under_home: []const u8, id: []const u8) Error![]u8 {
    if (env.get(variable)) |v| if (absolute(v)) return join(gpa, &.{ v, id });
    const home = env.get("HOME") orelse return error.NoHome;
    if (!absolute(home)) return error.NoHome;
    return join(gpa, &.{ home, under_home, id });
}

fn absolute(p: []const u8) bool {
    return p.len > 0 and p[0] == '/';
}

/// The parts split by `/`, without doubled slashes where a part ends in one.
fn join(gpa: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (parts, 0..) |part, i| {
        const trimmed = if (i + 1 < parts.len) std.mem.trimEnd(u8, part, "/") else part;
        if (i > 0) try out.append(gpa, '/');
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
    var d = try dirs(testing.allocator, &env, "org.example.App");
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
    var d = try dirs(testing.allocator, &env, "org.example.App");
    defer d.deinit(testing.allocator);
    try testing.expectEqualStrings("/cfg/org.example.App", d.config);
    try testing.expectEqualStrings("/home/ada/.local/share/org.example.App", d.data);
    try testing.expectEqualStrings("/home/ada/.cache/org.example.App", d.cache);
    try testing.expectEqualStrings("/st/org.example.App", d.state);
}

test "no usable HOME, or an app id that isn't one, is an error" {
    var none = try testEnv(&.{});
    defer none.deinit();
    try testing.expectError(error.NoHome, dirs(testing.allocator, &none, "org.example.App"));
    var relative = try testEnv(&.{.{ "HOME", "ada" }});
    defer relative.deinit();
    try testing.expectError(error.NoHome, dirs(testing.allocator, &relative, "org.example.App"));
    var all_xdg = try testEnv(&.{
        .{ "XDG_CONFIG_HOME", "/c" }, .{ "XDG_DATA_HOME", "/d" },
        .{ "XDG_CACHE_HOME", "/k" },  .{ "XDG_STATE_HOME", "/s" },
    });
    defer all_xdg.deinit();
    var d = try dirs(testing.allocator, &all_xdg, "org.example.App");
    d.deinit(testing.allocator);
    var home = try testEnv(&.{.{ "HOME", "/home/ada" }});
    defer home.deinit();
    for ([_][]const u8{ "..", "app", "org.example/../x", "" }) |bad|
        try testing.expectError(error.InvalidAppId, dirs(testing.allocator, &home, bad));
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
