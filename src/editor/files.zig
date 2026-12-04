// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The files swala has open: each a `Document` with its syntax
//! highlighting (a parse on a worker thread, or the lexer), opened once
//! and kept until swala quits, so edits in a file you moved away from
//! stay. The window shows one at a time (`View.show`); a project search
//! result opens another (`open`).
// ponytail: nothing closes a file, and no list of them shows; tabs (or
// a switcher) come with closing.

const std = @import("std");
const Document = @import("Document.zig");
const Rope = @import("rope.zig").Rope;
const View = @import("view.zig").View;
const Config = @import("config.zig").Config;
const languages = @import("syntax/languages.zig");
const highlight = @import("syntax/highlight.zig");
const Background = @import("syntax/Background.zig");
const search = @import("project/search.zig");

pub const Files = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Where paths are relative to.
    dir: std.Io.Dir,
    /// Wakes the frame loop (lines counted, a tree parsed, matches in).
    wake: Rope.Done,
    config: *const Config,
    set: *highlight.Set,
    /// How documents are parsed (limits, crash flags); `name` is set
    /// per language. Null: no parsing on threads (the lexer colors).
    parsing: ?Background.Options = null,
    list: std.ArrayList(*Open) = .empty,

    /// One open file.
    pub const Open = struct {
        doc: Document,
        /// The file's real path (absolute, links resolved): what tells
        /// two ways of writing a path to one file apart from two files.
        real: []const u8,
        language: ?*const languages.Language,
        highlights: ?highlight.Highlights,
        background: ?*Background,

        /// What the view colors this file with.
        pub fn syntax(o: *Open) ?View.Syntax {
            const h = if (o.highlights) |*h| h else return null;
            return .{ .highlights = h, .background = o.background };
        }

        /// The language's name, for per-language options.
        pub fn languageName(o: *const Open) ?[]const u8 {
            return if (o.language) |l| l.names[0] else null;
        }

        fn deinit(o: *Open, gpa: std.mem.Allocator) void {
            // The parse reads the buffer: stopped first.
            if (o.background) |bg| bg.stop();
            if (o.highlights) |*h| h.deinit();
            o.doc.deinit();
            gpa.free(o.real);
        }
    };

    pub fn deinit(fs: *Files) void {
        for (fs.list.items) |o| {
            o.deinit(fs.gpa);
            fs.gpa.destroy(o);
        }
        fs.list.deinit(fs.gpa);
    }

    /// `path`, if it's open (by its real path: `./a`, `b/../a` and
    /// `/home/you/a` are one file).
    pub fn find(fs: *const Files, path: []const u8) ?*Open {
        const real = fs.dir.realPathFileAlloc(fs.io, path, fs.gpa) catch return null;
        defer fs.gpa.free(real);
        for (fs.list.items) |o| if (std.mem.eql(u8, o.real, real)) return o;
        return null;
    }

    /// The open files under `root` (a folder relative to `dir`) as a
    /// project search takes them: each buffer's text now and its ops,
    /// paths relative to `root`. The caller frees the slice; the
    /// search owns the texts.
    pub fn buffers(fs: *const Files, gpa: std.mem.Allocator, root: []const u8) ![]search.Open {
        var out: std.ArrayList(search.Open) = .empty;
        errdefer {
            for (out.items) |*o| o.text.deinit();
            out.deinit(gpa);
        }
        const base = fs.dir.realPathFileAlloc(fs.io, root, fs.gpa) catch return out.toOwnedSlice(gpa);
        defer fs.gpa.free(base);
        for (fs.list.items) |o| {
            const rel = under(base, o.real) orelse continue;
            try out.ensureUnusedCapacity(gpa, 1);
            out.appendAssumeCapacity(.{ .path = rel, .text = o.doc.editor.buffer.snapshot(), .ops = o.doc.editor.buffer.log.items.len });
        }
        return out.toOwnedSlice(gpa);
    }

    /// `path` open: the one already open, else opened now.
    pub fn open(fs: *Files, path: []const u8) !*Open {
        if (fs.find(path)) |o| return o;
        try fs.list.ensureUnusedCapacity(fs.gpa, 1);
        const o = try fs.gpa.create(Open);
        errdefer fs.gpa.destroy(o);
        o.doc = try Document.openCounted(fs.gpa, fs.io, fs.dir, path, fs.wake);
        errdefer o.doc.deinit();
        o.real = try fs.gpa.dupe(u8, o.doc.target); // resolved when opened
        errdefer fs.gpa.free(o.real);
        // Find (Ctrl+F) searches on a worker thread, waking the frame loop
        // as matches come in.
        o.doc.editor.finder.background = .{ .io = fs.io, .wake = fs.wake };

        // The language: config.json's file types, else the extension or
        // the first line.
        const text = &o.doc.editor.buffer.text;
        const first = try text.dupe(fs.gpa, 0, @min(text.len(), 256));
        o.language = fs.config.languageFor(path) orelse languages.detect(path, first);
        fs.gpa.free(first);
        o.highlights = if (o.language) |l| .init(fs.gpa, fs.set, l) else null;
        errdefer if (o.highlights) |*h| h.deinit();
        o.background = null;
        if (o.language) |l| if (fs.parsing == null or fs.set.isCrashed(l)) o.highlights.?.useLexer();
        fs.list.appendAssumeCapacity(o);
        return o;
    }

    /// Starts `o`'s parse on a worker thread, if it has a language and
    /// none runs: done when a file is shown, not when it's opened (a
    /// replace across files opens many). Without threads, the lexer.
    pub fn parse(fs: *Files, o: *Open) !void {
        if (o.background != null) return;
        const l = o.language orelse return;
        const h = &(o.highlights orelse return);
        if (fs.parsing == null or fs.set.isCrashed(l)) return;
        var opts = fs.parsing.?;
        opts.name = l.names[0];
        o.background = Background.startOptions(fs.gpa, fs.io, l.grammar(), &o.doc.editor.buffer, .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, opts) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.scoped(.swala).warn("{s}: not parsed ({t}): colored by the lexer", .{ o.doc.path, e });
                h.useLexer();
                return;
            },
        };
    }
};

/// `path` relative to the folder `base` (both real paths, with the
/// platform's separators: `\` on Windows too); null when it isn't
/// under it.
fn under(base: []const u8, path: []const u8) ?[]const u8 {
    var b = base;
    while (b.len > 0 and std.fs.path.isSep(b[b.len - 1])) b.len -= 1;
    if (path.len > b.len and std.mem.startsWith(u8, path, b) and std.fs.path.isSep(path[b.len])) return path[b.len + 1 ..];
    return null;
}

test "a path under a folder, at the platform's separators" {
    const s = std.fs.path.sep_str;
    try testing.expectEqualStrings("x" ++ s ++ "y.txt", under(s ++ "a" ++ s ++ "b", s ++ "a" ++ s ++ "b" ++ s ++ "x" ++ s ++ "y.txt").?);
    try testing.expectEqualStrings("y.txt", under(s ++ "a" ++ s ++ "b" ++ s, s ++ "a" ++ s ++ "b" ++ s ++ "y.txt").?);
    try testing.expectEqual(null, under(s ++ "a" ++ s ++ "b", s ++ "a" ++ s ++ "bc" ++ s ++ "y.txt"));
    try testing.expectEqual(null, under(s ++ "a" ++ s ++ "b", s ++ "a" ++ s ++ "b"));
}

const testing = std.testing;

test "a file opens once; each keeps its own text and language" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "plain" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.json", .data = "{}" });
    var config = try Config.parse(testing.allocator, "{}", "config.json");
    defer config.deinit();
    var set = highlight.Set.init(testing.allocator, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var fs: Files = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .dir = tmp.dir,
        .wake = .{ .ctx = &config, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call },
        .config = &config,
        .set = &set,
        .parsing = .{},
    };
    defer fs.deinit();
    const a = try fs.open("a.txt");
    const b = try fs.open("b.json");
    try testing.expect(a != b);
    try testing.expectEqual(a, try fs.open("./a.txt"));
    try testing.expectEqual(null, a.syntax());
    try testing.expectEqualStrings("json", b.languageName().?);
    // Parsed once shown, not when opened (a replace opens many).
    try testing.expectEqual(null, b.syntax().?.background);
    try fs.parse(b);
    const bg = b.syntax().?.background.?;
    try fs.parse(b);
    try testing.expectEqual(bg, b.syntax().?.background.?);
    try a.doc.editor.run(@import("Buffer.zig").local, .{ .insert = .{ .text = "x" } });
    const again = try fs.open("a.txt");
    const t = try again.doc.editor.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("xplain", t); // the edit stays
    try testing.expectError(error.FileNotFound, fs.open("missing.txt"));
    try testing.expectEqual(2, fs.list.items.len);
}

test "one file, however its path is written: relative, absolute, with ./ or .." {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "x" });
    var config = try Config.parse(testing.allocator, "{}", "config.json");
    defer config.deinit();
    var set = highlight.Set.init(testing.allocator, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var fs: Files = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .wake = .{ .ctx = &config, .call = struct {
        fn call(_: *anyopaque) void {}
    }.call }, .config = &config, .set = &set };
    defer fs.deinit();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = abs_buf[0..try tmp.dir.realPathFile(testing.io, "a.txt", &abs_buf)];
    const a = try fs.open(abs);
    try testing.expectEqual(a, fs.find("a.txt").?);
    try testing.expectEqual(a, fs.find("./sub/../a.txt").?);
    try testing.expectEqual(a, try fs.open("a.txt"));
    try testing.expectEqual(null, fs.find("missing.txt"));
    try testing.expectEqual(1, fs.list.items.len);
}
