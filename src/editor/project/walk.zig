// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The files a project search reads: every file under a folder, as
//! ripgrep picks them.
//!
//! - Ignore rules (`ignore.zig`) from `.git/info/exclude`, then each
//!   folder's `.gitignore` and `.ignore`, read before the folder's entries
//!   are judged; an ignored folder isn't entered.
//! - Hidden files and folders (names starting with `.`) are left out
//!   unless asked for; `.git` always is.
//! - Symbolic links are not followed (a link can make a loop).
//! - `include` globs, when given, keep only the files matching one;
//!   `exclude` globs leave out files and folders (both as ignore lines:
//!   with no `/` they match a name at any depth).
//!
//! Folders that can't be read are skipped. Paths are relative to the
//! root, `/`-separated, sorted.
// ponytail: the whole list is made before any file is searched; a search
// that starts on the first files while the walk goes on shows results
// sooner on huge trees.

const std = @import("std");
const ignore = @import("ignore.zig");

pub const Options = struct {
    /// Read hidden files and folders too.
    hidden: bool = false,
    /// Apply .gitignore, .ignore and .git/info/exclude.
    ignore_files: bool = true,
    /// Only files matching one of these, when any.
    include: []const []const u8 = &.{},
    /// Never these files or folders.
    exclude: []const []const u8 = &.{},
};

/// The files under `root` (opened with `.iterate = true`) to search, in
/// `arena`. `stop`, raised, ends the walk early with what it has.
pub fn files(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir, opts: Options, stop: ?*const std.atomic.Value(bool)) error{OutOfMemory}![]const []const u8 {
    var rules: ignore.Rules = .init(arena);
    var include: ignore.Rules = .init(arena);
    var exclude: ignore.Rules = .init(arena);
    for (opts.include) |g| try include.add("", g);
    for (opts.exclude) |g| try exclude.add("", g);
    if (opts.ignore_files) try readRules(arena, io, root, "", ".git/info/exclude", &rules);

    var out: std.ArrayList([]const u8) = .empty;
    // Folders to read, depth first; each sorted so the list is too.
    var todo: std.ArrayList([]const u8) = .empty;
    try todo.append(arena, "");
    while (todo.pop()) |folder| {
        if (stop) |st| if (st.load(.monotonic)) break;
        var dir = if (folder.len == 0) root else root.openDir(io, folder, .{ .iterate = true }) catch continue;
        defer if (folder.len > 0) dir.close(io);
        if (opts.ignore_files) {
            try readRules(arena, io, dir, folder, ".gitignore", &rules);
            try readRules(arena, io, dir, folder, ".ignore", &rules);
        }
        var names: std.ArrayList(struct { name: []const u8, is_dir: bool }) = .empty;
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            // Some file systems (some FUSE and network mounts) don't
            // say what an entry is: ask.
            const kind = if (e.kind == .unknown) (dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue).kind else e.kind;
            const is_dir = switch (kind) {
                .directory => true,
                .file => false,
                else => continue, // links (they may loop), devices, sockets
            };
            if (std.mem.eql(u8, e.name, ".git") and is_dir) continue;
            if (!opts.hidden and e.name.len > 0 and e.name[0] == '.') continue;
            try names.append(arena, .{ .name = try arena.dupe(u8, e.name), .is_dir = is_dir });
        }
        std.mem.sort(@TypeOf(names.items[0]), names.items, {}, struct {
            fn less(_: void, a: @TypeOf(names.items[0]), b: @TypeOf(names.items[0])) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.less);
        // Files of this folder now; its folders after, in order (pushed in reverse).
        var sub: std.ArrayList([]const u8) = .empty;
        for (names.items) |n| {
            const path = if (folder.len == 0) n.name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, n.name });
            if (rules.ignored(path, n.is_dir) or exclude.ignored(path, n.is_dir)) continue;
            if (n.is_dir) {
                try sub.append(arena, path);
            } else if (opts.include.len == 0 or include.ignored(path, false)) {
                try out.append(arena, path);
            }
        }
        var k = sub.items.len;
        while (k > 0) {
            k -= 1;
            try todo.append(arena, sub.items[k]);
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return out.items;
}

/// Adds the rules in `dir`/`name` (a folder `base` of the root), if
/// it's there and readable.
fn readRules(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, base: []const u8, name: []const u8, rules: *ignore.Rules) error{OutOfMemory}!void {
    const text = dir.readFileAlloc(io, name, arena, .limited(1 << 20)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    try rules.add(base, text);
}

const testing = std.testing;

fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.createDirPath(testing.io, d);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

fn expectFiles(dir: std.Io.Dir, opts: Options, want: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try files(arena.allocator(), testing.io, dir, opts, null);
    errdefer for (got) |g| std.debug.print("got {s}\n", .{g});
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "ignore files at every level, hidden files, .git" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try write(d, ".gitignore", "*.o\nbuild/\n");
    try write(d, ".git/info/exclude", "secret.txt\n");
    try write(d, ".git/HEAD", "ref\n");
    try write(d, "a.zig", "");
    try write(d, "a.o", "");
    try write(d, "secret.txt", "");
    try write(d, "build/out.zig", "");
    try write(d, ".hidden.zig", "");
    try write(d, "src/.ignore", "gen.zig\n");
    try write(d, "src/gen.zig", "");
    try write(d, "src/main.zig", "");
    try write(d, "src/sub/.gitignore", "!keep.o\n");
    try write(d, "src/sub/keep.o", "");
    try write(d, "src/sub/x.o", "");
    try expectFiles(d, .{}, &.{ "a.zig", "src/main.zig", "src/sub/keep.o" });
    try expectFiles(d, .{ .hidden = true }, &.{ ".gitignore", ".hidden.zig", "a.zig", "src/.ignore", "src/main.zig", "src/sub/.gitignore", "src/sub/keep.o" });
    try expectFiles(d, .{ .ignore_files = false }, &.{ "a.o", "a.zig", "build/out.zig", "secret.txt", "src/gen.zig", "src/main.zig", "src/sub/keep.o", "src/sub/x.o" });
}

test "include and exclude globs" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try write(d, "a.zig", "");
    try write(d, "b.md", "");
    try write(d, "src/c.zig", "");
    try write(d, "vendor/v.zig", "");
    try expectFiles(d, .{ .include = &.{"*.zig"} }, &.{ "a.zig", "src/c.zig", "vendor/v.zig" });
    try expectFiles(d, .{ .include = &.{"*.zig"}, .exclude = &.{"vendor"} }, &.{ "a.zig", "src/c.zig" });
    try expectFiles(d, .{ .include = &.{"src/*.zig"} }, &.{"src/c.zig"});
}

test "a raised stop flag ends the walk" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try write(tmp.dir, "a.zig", "");
    var stop: std.atomic.Value(bool) = .init(true);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(0, (try files(arena.allocator(), testing.io, tmp.dir, .{}, &stop)).len);
}
