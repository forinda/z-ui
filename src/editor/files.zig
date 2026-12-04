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
    parse: ?Background.Options = null,
    list: std.ArrayList(*Open) = .empty,

    /// One open file.
    pub const Open = struct {
        doc: Document,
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

        fn deinit(o: *Open) void {
            // The parse reads the buffer: stopped first.
            if (o.background) |bg| bg.stop();
            if (o.highlights) |*h| h.deinit();
            o.doc.deinit();
        }
    };

    pub fn deinit(fs: *Files) void {
        for (fs.list.items) |o| {
            o.deinit();
            fs.gpa.destroy(o);
        }
        fs.list.deinit(fs.gpa);
    }

    /// `path`, if it's open.
    pub fn find(fs: *const Files, path: []const u8) ?*Open {
        for (fs.list.items) |o| if (std.mem.eql(u8, clean(o.doc.path), clean(path))) return o;
        return null;
    }

    /// `path` open: the one already open, else opened now.
    pub fn open(fs: *Files, path: []const u8) !*Open {
        if (fs.find(path)) |o| return o;
        try fs.list.ensureUnusedCapacity(fs.gpa, 1);
        const o = try fs.gpa.create(Open);
        errdefer fs.gpa.destroy(o);
        o.doc = try Document.openCounted(fs.gpa, fs.io, fs.dir, path, fs.wake);
        errdefer o.doc.deinit();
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
        if (o.language) |l| {
            if (fs.parse != null and !fs.set.isCrashed(l)) {
                var opts = fs.parse.?;
                opts.name = l.names[0];
                o.background = try Background.startOptions(fs.gpa, fs.io, l.grammar(), &o.doc.editor.buffer, .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, opts);
            } else o.highlights.?.useLexer();
        }
        fs.list.appendAssumeCapacity(o);
        return o;
    }
};

/// `path` without leading `./`.
fn clean(path: []const u8) []const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    return p;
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
        .parse = .{},
    };
    defer fs.deinit();
    const a = try fs.open("a.txt");
    const b = try fs.open("b.json");
    try testing.expect(a != b);
    try testing.expectEqual(a, try fs.open("./a.txt"));
    try testing.expectEqual(null, a.syntax());
    try testing.expectEqualStrings("json", b.languageName().?);
    try testing.expect(b.syntax().?.background != null);
    try a.doc.editor.run(@import("Buffer.zig").local, .{ .insert = .{ .text = "x" } });
    const again = try fs.open("a.txt");
    const t = try again.doc.editor.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("xplain", t); // the edit stays
    try testing.expectError(error.FileNotFound, fs.open("missing.txt"));
    try testing.expectEqual(2, fs.list.items.len);
}
