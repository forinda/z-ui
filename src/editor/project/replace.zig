// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Replace across files: a finished project search's matches replaced,
//! each file in one step (one undo), through the open documents
//! (`files.zig`), so a file not open yet opens and stays open.
//!
//! Only the text that was searched is changed: an open buffer edited
//! since the search, or a file changed on disk since (size, mtime,
//! inode: `Document.Disk`), is refused and left alone. Files with no
//! unsaved edits before are saved after; a buffer with edits of yours
//! keeps them unsaved, the replacement with them. Templates (`$1`,
//! `${name}`) are filled per match as find's replace does.

const std = @import("std");
const Regex = @import("../regex/Regex.zig");
const find = @import("../find.zig");
const Buffer = @import("../Buffer.zig");
const Files = @import("../files.zig").Files;
const Document = @import("../Document.zig");
const search = @import("search.zig");

pub const Outcome = struct {
    /// Files changed, and matches replaced in them.
    files: usize = 0,
    replaced: usize = 0,
    /// Files left alone: changed since the search, or not openable.
    refused: []const []const u8 = &.{},
    /// Files changed but not saved (the save failed: see the log).
    unsaved: []const []const u8 = &.{},
    /// Matches the search counted past its cap: not listed, so not
    /// replaced (set by the caller, who has the search's progress).
    unlisted: usize = 0,
};

/// Replaces `results`' matches (found with `re` under `root`, a folder
/// relative to `fs.dir`) with `with`, as `author`. The lists, paths
/// and all, in `arena` (they outlive the search).
pub fn apply(arena: std.mem.Allocator, fs: *Files, root: []const u8, re: *const Regex, with: []const u8, results: []const search.FileMatches, author: Buffer.Author) !Outcome {
    var out: Outcome = .{};
    var refused: std.ArrayList([]const u8) = .empty;
    var unsaved: std.ArrayList([]const u8) = .empty;
    for (results) |fm| {
        if (fm.matches.len == 0) continue;
        const path = if (std.mem.eql(u8, root, ".") or root.len == 0) fm.path else try std.fs.path.join(arena, &.{ root, fm.path });
        const o = current(fs, path, fm.version) orelse {
            try refused.append(arena, try arena.dupe(u8, fm.path));
            continue;
        };
        const doc = &o.doc;
        const clean = !doc.modified();
        const n = try replaceIn(arena, &doc.editor, author, re, with, fm.matches);
        if (n == 0) continue;
        out.files += 1;
        out.replaced += n;
        if (clean) doc.save() catch |e| {
            std.log.scoped(.swala).warn("{s}: replaced, not saved: {t}", .{ path, e });
            try unsaved.append(arena, try arena.dupe(u8, fm.path));
        };
    }
    out.refused = refused.items;
    out.unsaved = unsaved.items;
    return out;
}

/// `path` open, if its text is still `version`; null when it changed
/// or can't be opened.
fn current(fs: *Files, path: []const u8, version: search.Version) ?*Files.Open {
    if (fs.find(path)) |o| return switch (version) {
        .buffer => |ops| if (o.doc.editor.buffer.log.items.len == ops) o else null,
        // Opened since the search: as read now, if the file is as then,
        // both when it was opened and now (its save would be refused).
        .disk => |d| if (!o.doc.modified() and std.meta.eql(o.doc.disk, d) and stillOnDisk(o, d)) o else null,
    };
    const d = switch (version) {
        .disk => |d| d,
        .buffer => return null, // was open, isn't now
    };
    const o = fs.open(path) catch |e| {
        std.log.scoped(.swala).warn("{s}: not opened to replace: {t}", .{ path, e });
        return null;
    };
    return if (std.meta.eql(o.doc.disk, d)) o else null;
}

/// Whether `o`'s file is still `d` on disk.
fn stillOnDisk(o: *const Files.Open, d: Document.Disk) bool {
    const stat = o.doc.dir.statFile(o.doc.io, o.doc.target, .{}) catch return false;
    return std.meta.eql(Document.Disk.of(stat), d);
}

/// Replaces the regex's matches in `e` that are among `matches` (by
/// their spans), in one edit; how many.
fn replaceIn(arena: std.mem.Allocator, e: anytype, author: Buffer.Author, re: *const Regex, with: []const u8, matches: []const search.Match) !usize {
    const b = &e.buffer;
    var m = try Regex.Matcher.init(arena, re, .{});
    defer m.deinit();
    var edits: std.ArrayList(Buffer.Edit) = .empty;
    var it = m.iterator(&b.text, 0);
    var k: usize = 0; // matches are in order, as the iterator's are
    while (k < matches.len) {
        const span = (try it.next()) orelse break;
        while (k < matches.len and matches[k].start < span.start) k += 1;
        if (k == matches.len) break;
        if (matches[k].start != span.start or matches[k].end != span.end) continue;
        try edits.append(arena, .{ .from = span.start, .to = span.end, .text = try find.expand(arena, with, re, &m, &b.text) });
        k += 1;
    }
    if (edits.items.len == 0) return 0;
    try b.edit(author, edits.items);
    _ = try e.finder.sync(b);
    return edits.items.len;
}

const testing = std.testing;
const Config = @import("../config.zig").Config;
const highlight = @import("../syntax/highlight.zig");

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buf: [128]u8 = undefined,
    root: []const u8 = "",
    config: Config,
    set: highlight.Set,
    fs: Files,
    all: std.ArrayList(search.FileMatches) = .empty,
    s: ?*search.Search = null,
    arena: std.heap.ArenaAllocator,

    fn init(f: *Fixture) !void {
        f.tmp = testing.tmpDir(.{ .iterate = true });
        f.root = try std.fmt.bufPrint(&f.root_buf, ".zig-cache/tmp/{s}", .{f.tmp.sub_path});
        f.config = try Config.parse(testing.allocator, "{}", "config.json");
        f.set = highlight.Set.init(testing.allocator, &@import("../theme.zig").Theme.dark);
        f.fs = .{ .gpa = testing.allocator, .io = testing.io, .dir = std.Io.Dir.cwd(), .wake = .{ .ctx = f, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call }, .config = &f.config, .set = &f.set };
        f.arena = .init(testing.allocator);
        f.all = .empty;
        f.s = null;
    }

    fn deinit(f: *Fixture) void {
        if (f.s) |s| s.stop();
        f.all.deinit(testing.allocator);
        f.fs.deinit();
        f.set.deinit();
        f.config.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn write(f: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try f.tmp.dir.createDirPath(testing.io, d);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(f: *Fixture, path: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(testing.io, path, f.arena.allocator(), .limited(1 << 20));
    }

    /// Opens `path` (under the tree) as the editor would.
    fn open(f: *Fixture, path: []const u8) !*Files.Open {
        return f.fs.open(try std.fs.path.join(f.arena.allocator(), &.{ f.root, path }));
    }

    /// Searches the tree for `query`, open documents as buffers.
    fn searchFor(f: *Fixture, query: search.Options) !void {
        const buffers = try f.fs.buffers(testing.allocator, f.root);
        defer testing.allocator.free(buffers);
        f.s = try search.Search.start(testing.allocator, testing.io, f.root, query, buffers, f.fs.wake);
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if (tries > 5000) return error.TestTimeout;
            if ((try f.s.?.poll(testing.allocator, &f.all)).done) break;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    fn apply(f: *Fixture, with: []const u8) !Outcome {
        return replace(f.arena.allocator(), &f.fs, f.root, &f.s.?.re, with, f.all.items, Buffer.local);
    }
};

const replace = apply;

test "every match in every file, one step per file, saved" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("a.txt", "cat dog cat\n");
    try f.write("src/b.txt", "the cat\n");
    try f.write("c.txt", "no match\n");
    try f.searchFor(.{ .query = .{ .pattern = "cat" } });
    const o = try f.apply("lion");
    try testing.expectEqual(2, o.files);
    try testing.expectEqual(3, o.replaced);
    try testing.expectEqual(0, o.refused.len);
    try testing.expectEqualStrings("lion dog lion\n", try f.read("a.txt"));
    try testing.expectEqualStrings("the lion\n", try f.read("src/b.txt"));
    // Open now, each undone in one step.
    const a = try f.open("a.txt");
    try a.doc.editor.run(Buffer.local, .{ .undo = .{} });
    const t = try a.doc.editor.text(f.arena.allocator());
    try testing.expectEqualStrings("cat dog cat\n", t);
}

test "a file changed on disk since the search is refused; the rest replaced" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("a.txt", "cat\n");
    try f.write("b.txt", "cat\n");
    try f.searchFor(.{ .query = .{ .pattern = "cat" } });
    try f.write("b.txt", "cat, changed\n");
    const o = try f.apply("x");
    try testing.expectEqual(1, o.files);
    try testing.expectEqual(1, o.refused.len);
    try testing.expectEqualStrings("b.txt", o.refused[0]);
    try testing.expectEqualStrings("cat, changed\n", try f.read("b.txt"));
    try testing.expectEqualStrings("x\n", try f.read("a.txt"));
}

test "open buffers: searched as they are; edited since, refused; unsaved edits stay unsaved" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("a.txt", "cat\n");
    try f.write("b.txt", "cat\n");
    const a = try f.open("a.txt");
    const b = try f.open("b.txt");
    try a.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "a " } }); // unsaved, before the search
    try f.searchFor(.{ .query = .{ .pattern = "cat" } });
    try b.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "b " } }); // after it
    const o = try f.apply("dog");
    try testing.expectEqual(1, o.files);
    try testing.expectEqualStrings("b.txt", o.refused[0]);
    const t = try a.doc.editor.text(f.arena.allocator());
    try testing.expectEqualStrings("a dog\n", t);
    try testing.expect(a.doc.modified());
    try testing.expectEqualStrings("cat\n", try f.read("a.txt")); // not saved
}

test "templates fill from each match's groups" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("a.txt", "x=1 y=2\n");
    try f.searchFor(.{ .query = .{ .pattern = "(\\w)=(\\d)", .regex = true } });
    _ = try f.apply("$2=$1");
    try testing.expectEqualStrings("1=x 2=y\n", try f.read("a.txt"));
}

test "a file open by its absolute path is the same file: searched as its buffer, replaced there" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("a.txt", "cat\n");
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = abs_buf[0..try f.tmp.dir.realPathFile(testing.io, "a.txt", &abs_buf)];
    const a = try f.fs.open(abs);
    try a.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "a " } }); // unsaved
    try f.searchFor(.{ .query = .{ .pattern = "cat" } });
    const o = try f.apply("dog");
    try testing.expectEqual(1, o.files);
    try testing.expectEqual(1, f.fs.list.items.len); // not opened twice
    const t = try a.doc.editor.text(f.arena.allocator());
    try testing.expectEqualStrings("a dog\n", t);
}

test "a file opened after the search, then changed on disk, is refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("a.txt", "cat\n");
    try f.searchFor(.{ .query = .{ .pattern = "cat" } });
    const a = try f.open("a.txt"); // as the search read it
    try f.write("a.txt", "cat, then changed\n");
    const o = try f.apply("dog");
    try testing.expectEqual(0, o.files);
    try testing.expectEqualStrings("a.txt", o.refused[0]);
    try testing.expect(!a.doc.modified()); // its buffer left alone too
}
