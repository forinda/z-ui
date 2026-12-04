// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The command registry (#265): every command swala runs by name, with
//! a description and a JSON Schema (https://json-schema.org) of its
//! arguments, for agents and scripts to discover (`list_json`) and run
//! (`run`) as any author. The editor's commands (`Editor.Command`) are
//! read from the union itself, so a new one is listed as soon as it has
//! a description; the view's own (`save`, `set_option`) are added here.

const std = @import("std");
const Editor = @import("Editor.zig");
const Buffer = @import("Buffer.zig");
const View = @import("view.zig").View;
const config = @import("config.zig");

/// What each editor command does, one line, by name (a missing one is a
/// compile error). No quotes or backslashes: they go into JSON as is.
const editor_descriptions = .{
    .move = "Move every caret by `motion`; `extend` selects as it moves.",
    .insert = "Type `text` at every selection, replacing what is selected.",
    .delete = "Delete what is selected, else the character before each caret (after it when `forward`).",
    .add_cursor = "Add a cursor below the last caret, or above the first when `up`.",
    .add_cursor_at = "Add a cursor at byte offset `at` (clamped to the text).",
    .collapse = "Keep only the first selection.",
    .select = "One selection from byte offset `tail` to `head` (clamped).",
    .select_all = "Select the whole text.",
    .undo = "Undo this author's last change.",
    .redo = "Redo this author's last undone change.",
    .find = "Look for `query` (text, or a regular expression when `regex`), and select the next match from the first selection.",
    .find_next = "Select the next match of the find query, wrapping at the end.",
    .find_previous = "Select the previous match of the find query, wrapping at the start.",
    .select_all_matches = "Select every match of the find query: one selection each.",
    .replace = "Replace the selected match with `with` ($1 or ${name}: a group; $$: a dollar sign), then select the next.",
    .replace_all = "Replace every match of the find query with `with`, as one undo step.",
};

/// The view's own commands, after the editor's.
const view_commands = [_]struct { name: []const u8, description: []const u8, args: []const u8 }{
    .{ .name = "save", .description = "Save the file (refused when it changed on disk since).", .args = schemaOf(struct {}) },
    .{ .name = "search_project", .description = "Search every file in the folder (ignore rules apply) for `query`, as the project search panel does; read the results with project_results.", .args = schemaOf(struct { query: []const u8, regex: bool = false, case_sensitive: bool = false, whole_word: bool = false, files: []const u8 = "" }) },
    .{ .name = "replace_project", .description = "Replace every match of the finished project search with `with` ($1, ${name} fill from groups), one undo step per file; files changed since the search are left alone. Returns what changed.", .args = schemaOf(struct { with: []const u8 }) },
    .{ .name = "project_results", .description = "The project search's results so far: done, files searched, matches (path, line, column, text).", .args = schemaOf(struct {}) },
    .{ .name = "set_option", .description = "Set an option while swala runs, as config.json would.", .args = std.fmt.comptimePrint(
        \\{{"type":"object","properties":{{"name":{{"enum":{s}}},"value":{{}}}},"required":["name","value"],"additionalProperties":false}}
    , .{enumList(std.meta.fieldNames(config.Options))}) },
};

/// Every command as a JSON array of `{"name", "description", "args"}`,
/// `args` a JSON Schema of its arguments object.
pub const list_json: []const u8 = blk: {
    @setEvalBranchQuota(100_000);
    var out: []const u8 = "[";
    for (@typeInfo(Editor.Command).@"union".field_names, @typeInfo(Editor.Command).@"union".field_types, 0..) |name, T, i| {
        if (!@hasField(@TypeOf(editor_descriptions), name)) @compileError("no description for the command " ++ name);
        const d = @field(editor_descriptions, name);
        checkPlain(d);
        out = out ++ (if (i > 0) "," else "") ++ entry(name, d, schemaOf(T));
    }
    for (view_commands) |c| {
        checkPlain(c.description);
        out = out ++ "," ++ entry(c.name, c.description, c.args);
    }
    break :blk out ++ "]";
};

fn entry(comptime name: []const u8, comptime description: []const u8, comptime args: []const u8) []const u8 {
    return "{\"name\":\"" ++ name ++ "\",\"description\":\"" ++ description ++ "\",\"args\":" ++ args ++ "}";
}

fn checkPlain(comptime text: []const u8) void {
    for (text) |c| if (c == '"' or c == '\\' or c < 0x20) @compileError("a description with a character JSON would need escaped: " ++ text);
}

/// A JSON Schema for `T` as std.json parses it: structs are objects
/// (fields with a default are optional, others refused), enums strings.
fn schemaOf(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .bool => "{\"type\":\"boolean\"}",
        .int => |i| if (i.signedness == .unsigned) "{\"type\":\"integer\",\"minimum\":0}" else "{\"type\":\"integer\"}",
        .@"enum" => "{\"enum\":" ++ enumList(std.meta.fieldNames(T)) ++ "}",
        .pointer => if (T == []const u8) "{\"type\":\"string\"}" else @compileError("no schema for " ++ @typeName(T)),
        .@"struct" => |s| blk: {
            var props: []const u8 = "";
            var required: []const u8 = "";
            for (s.field_names, s.field_types, s.field_attrs) |name, FT, attrs| {
                props = props ++ (if (props.len > 0) "," else "") ++ "\"" ++ name ++ "\":" ++ schemaOf(FT);
                if (attrs.default_value_ptr == null) required = required ++ (if (required.len > 0) "," else "") ++ "\"" ++ name ++ "\"";
            }
            break :blk "{\"type\":\"object\",\"properties\":{" ++ props ++ "}," ++
                (if (required.len > 0) "\"required\":[" ++ required ++ "]," else "") ++
                "\"additionalProperties\":false}";
        },
        else => @compileError("no schema for " ++ @typeName(T)),
    };
}

fn enumList(comptime names: []const []const u8) []const u8 {
    var out: []const u8 = "[";
    for (names, 0..) |n, i| out = out ++ (if (i > 0) "," else "") ++ "\"" ++ n ++ "\"";
    return out ++ "]";
}

/// The commands that run with no arguments (none required), with their
/// descriptions: what a command palette offers.
pub const no_args: []const Described = blk: {
    @setEvalBranchQuota(100_000);
    var out: []const Described = &.{};
    for (@typeInfo(Editor.Command).@"union".field_names, @typeInfo(Editor.Command).@"union".field_types) |name, T| {
        const required = for (@typeInfo(T).@"struct".field_attrs) |a| {
            if (a.default_value_ptr == null) break true;
        } else false;
        if (!required) out = out ++ [_]Described{.{ .name = name, .description = @field(editor_descriptions, name) }};
    }
    for (view_commands) |c| if (std.mem.indexOf(u8, c.args, "\"required\"") == null) {
        out = out ++ [_]Described{.{ .name = c.name, .description = c.description }};
    };
    break :blk out;
};

/// A command's name and what it does.
pub const Described = struct { name: []const u8, description: []const u8 };

pub const Error = Editor.Error || error{
    /// No command has that name.
    UnknownCommand,
    /// The arguments don't fit the command's schema.
    BadArguments,
    /// The file couldn't be saved (`save`): logged with the reason.
    NotSaved,
    /// A search couldn't start (no threads), or a replace couldn't run:
    /// logged with the reason.
    NotStarted,
    /// The project search is still running.
    Busy,
};

/// Runs the command `name` with `args` (an object, or null for none) as
/// `author`. Arguments are untrusted: what doesn't fit is `BadArguments`.
/// `arena` holds what parsing the arguments needs, and the result: JSON,
/// or null for commands that give none.
pub fn run(v: *View, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Error!?[]const u8 {
    const given: std.json.Value = args orelse .{ .object = .empty };
    if (given != .object) return error.BadArguments;
    if (std.mem.eql(u8, name, "save")) {
        if (given.object.count() != 0) return error.BadArguments;
        if (!v.saveNow()) return error.NotSaved;
        return null;
    }
    if (std.mem.eql(u8, name, "search_project")) {
        const o = given.object;
        const q = o.get("query") orelse return error.BadArguments;
        if (q != .string or q.string.len == 0) return error.BadArguments;
        // Every argument checked before anything changes.
        var it = o.iterator();
        while (it.next()) |kv| {
            const known = for ([_][]const u8{ "query", "regex", "case_sensitive", "whole_word", "files" }) |k| {
                if (std.mem.eql(u8, k, kv.key_ptr.*)) break true;
            } else false;
            if (!known) return error.BadArguments;
        }
        var flags: [3]bool = .{ false, false, false };
        inline for (.{ "regex", "case_sensitive", "whole_word" }, &flags) |flag, *on| {
            if (o.get(flag)) |b| on.* = if (b == .bool) b.bool else return error.BadArguments;
        }
        var files: []const u8 = "";
        if (o.get("files")) |g| files = if (g == .string) g.string else return error.BadArguments;
        var p = &v.project;
        p.regex, p.case_sensitive, p.whole_word = flags;
        const gpa = v.editor.gpa;
        p.query.clearRetainingCapacity();
        try p.query.appendSlice(gpa, q.string);
        p.files.clearRetainingCapacity();
        try p.files.appendSlice(gpa, files);
        p.open = true;
        p.restart(v) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.scoped(.swala).warn("search_project: {t}", .{e});
                return error.NotStarted;
            },
        };
        if (p.invalid) return error.BadArguments;
        return "{\"started\":true}";
    }
    if (std.mem.eql(u8, name, "replace_project")) {
        const o = given.object;
        const with = o.get("with") orelse return error.BadArguments;
        if (with != .string or o.count() != 1) return error.BadArguments;
        const p = &v.project;
        if (p.search == null) return error.BadArguments; // nothing searched
        try p.poll(v.editor.gpa);
        if (!p.progress.done) return error.Busy;
        p.with.clearRetainingCapacity();
        try p.with.appendSlice(v.editor.gpa, with.string);
        const ran = p.replaceAll(v, arena, author) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.scoped(.swala).warn("replace_project: {t}", .{e});
                return error.NotStarted;
            },
        };
        const out = ran orelse return error.NotStarted; // no files to edit
        return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(out, .{})}) catch return error.OutOfMemory;
    }
    if (std.mem.eql(u8, name, "project_results")) {
        if (given.object.count() != 0) return error.BadArguments;
        return v.project.json(v.editor.gpa, arena) catch return error.OutOfMemory; // writing to memory
    }
    if (std.mem.eql(u8, name, "set_option")) {
        const o = given.object;
        const n = o.get("name") orelse return error.BadArguments;
        const to = o.get("value") orelse return error.BadArguments;
        if (o.count() != 2 or n != .string) return error.BadArguments;
        var opts = v.options;
        opts.set(n.string, to) catch return error.BadArguments;
        try v.setOptions(opts);
        return null;
    }
    const known = for (std.meta.fieldNames(Editor.Command)) |f| {
        if (std.mem.eql(u8, f, name)) break true;
    } else false;
    if (!known) return error.UnknownCommand;
    var named: std.json.ObjectMap = .empty;
    try named.put(arena, name, given);
    const cmd = Editor.commandFrom(arena, .{ .object = named }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidCommand => error.BadArguments,
    };
    if (author == Buffer.local) try v.runLocal(cmd) else try v.editor.run(author, cmd);
    return null;
}

const testing = std.testing;

test "the palette lists the commands that need no arguments" {
    for ([_][]const u8{ "undo", "redo", "select_all", "find_next", "save", "add_cursor" }) |n| {
        for (no_args) |c| {
            if (std.mem.eql(u8, c.name, n)) break;
        } else return error.TestMissing;
    }
    for (no_args) |c| for ([_][]const u8{ "move", "insert", "set_option", "find", "replace_all" }) |n|
        try testing.expect(!std.mem.eql(u8, c.name, n));
}

test "the list names every command, with its arguments as a JSON Schema" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), list_json, .{});
    try testing.expectEqual(@typeInfo(Editor.Command).@"union".field_names.len + view_commands.len, list.array.items.len);
    var found: usize = 0;
    for (list.array.items) |e| {
        try testing.expect(e.object.get("description").?.string.len > 0);
        const name = e.object.get("name").?.string;
        const args = e.object.get("args").?.object;
        try testing.expectEqualStrings("object", args.get("type").?.string);
        if (std.mem.eql(u8, name, "insert")) {
            found += 1;
            try testing.expectEqualStrings("string", args.get("properties").?.object.get("text").?.object.get("type").?.string);
            try testing.expectEqualStrings("text", args.get("required").?.array.items[0].string);
        } else if (std.mem.eql(u8, name, "move")) {
            found += 1;
            const motion = args.get("properties").?.object.get("motion").?.object.get("enum").?.array.items;
            try testing.expectEqualStrings("left", motion[0].string);
            // `extend` has a default: optional.
            try testing.expectEqual(1, args.get("required").?.array.items.len);
        } else if (std.mem.eql(u8, name, "set_option")) {
            found += 1;
            try testing.expectEqualStrings("tab_width", args.get("properties").?.object.get("name").?.object.get("enum").?.array.items[0].string);
        }
    }
    try testing.expectEqual(3, found);
}

fn testView(gpa: std.mem.Allocator, editor: *Editor) !View {
    return View.init(gpa, &.{}, editor);
}

fn parse(arena: std.mem.Allocator, json: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
}

test "run: an editor command as any author; unknown names and bad arguments are refused" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = try Editor.init(gpa, "abc");
    defer editor.deinit();
    var view = try testView(gpa, &editor);
    defer view.deinit();
    const agent: Buffer.Author = 7;
    _ = try run(&view, a, agent, "move", try parse(a, "{\"motion\": \"doc_end\"}"));
    _ = try run(&view, a, agent, "insert", try parse(a, "{\"text\": \"!\"}"));
    // The user's caret didn't move with the agent's.
    _ = try run(&view, a, Buffer.local, "insert", try parse(a, "{\"text\": \"<\"}"));
    // No arguments: as `{}`; undo is the agent's own.
    _ = try run(&view, a, agent, "undo", null);
    const text = try editor.buffer.text.dupe(gpa, 0, editor.buffer.text.len());
    defer gpa.free(text);
    try testing.expectEqualStrings("<abc", text);
    try testing.expectError(error.UnknownCommand, run(&view, a, agent, "launch", null));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", null));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", try parse(a, "{\"text\": 5}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "move", try parse(a, "{\"motion\": \"sideways\"}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", try parse(a, "{\"text\": \"x\", \"extra\": 1}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "undo", try parse(a, "[]")));
}

test "run: set_option and save" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = "x" });
    var doc = try @import("Document.zig").open(gpa, testing.io, tmp.dir, "f.txt");
    defer doc.deinit();
    var view = try testView(gpa, &doc.editor);
    defer view.deinit();
    view.document = &doc;
    defer @import("lines.zig").setTabWidth(4);
    _ = try run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"line_numbers\", \"value\": false}"));
    try testing.expect(!view.options.line_numbers);
    try testing.expectError(error.BadArguments, run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"tab_width\", \"value\": 99}")));
    try testing.expectError(error.BadArguments, run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"colour\", \"value\": 1}")));
    _ = try run(&view, a, Buffer.local, "insert", try parse(a, "{\"text\": \"y\"}"));
    _ = try run(&view, a, Buffer.local, "save", null);
    const saved = try tmp.dir.readFileAlloc(testing.io, "f.txt", gpa, .limited(64));
    defer gpa.free(saved);
    try testing.expectEqualStrings("yx", saved);
}
