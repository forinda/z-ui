// SPDX-License-Identifier: MIT

//! `zui.debug.Methods` (#1027): an app's own debug-server methods, each
//! with a description and a JSON Schema for its params, so an agent can
//! read and change the app's own data: a designer's document as JSON, a
//! node edited, an export. The debug server lists them (`methods`) and
//! calls them by name; zui-mcp lists each as an MCP tool, its schema the
//! tool's `inputSchema`; the `zui` CLI calls them (`zui call`).
//!
//!     try ui.methods.add(.{
//!         .name = "app.document",
//!         .description = "The open document as JSON.",
//!         .params = "{\"type\":\"object\",\"properties\":{}}",
//!     }, app, App.documentJson);
//!
//!     fn documentJson(app: *App, call: *zui.debug.Methods.Call) !void {
//!         try std.json.Stringify.value(app.doc, .{}, call.out);
//!     }
//!
//! A handler runs on the frame thread, between frames (`Ui.run` polls
//! the server), so it may read and change the app's state; a frame is
//! built after a call that writes. It writes its result as JSON to
//! `call.out` (nothing written is `null`); an error it returns is the
//! client's, with `call.why` as its message when it set one, else the
//! error's name.
//!
//! What a client sends is untrusted: the server checks the params are an
//! object nested at most `max_depth` deep before a handler sees them,
//! and refuses a result past `max_result` bytes or not JSON. The schema
//! is the app's, checked to be a JSON object when added; params aren't
//! validated against it (`ponytail:`: a handler checks what it reads).
//!
//! Spec: https://modelcontextprotocol.io/specification/2025-06-18/server/tools

const Methods = @This();
const std = @import("std");

/// Most methods registered.
pub const max_methods = 128;
/// Longest name, in bytes ("app." included).
pub const max_name = 64;
/// Longest description, in bytes.
pub const max_description = 1024;
/// Longest params schema, in bytes.
pub const max_schema = 16 << 10;
/// Deepest params a handler is given.
pub const max_depth = 32;
/// Largest result a handler may write.
pub const max_result = 1 << 20;
/// Longest error message a handler gives (`Call.why`), cut past it.
pub const max_why = 512;
/// Every app method's name starts with this, so none clashes with zui's.
pub const prefix = "app.";

/// What a method is.
pub const Spec = struct {
    /// `app.` then letters, digits, `_`, `-` or `.` ("app.document").
    name: []const u8,
    /// What it does, for an agent choosing it.
    description: []const u8 = "",
    /// Its params as a JSON Schema object (`{"type":"object",...}`).
    params: []const u8 = "{\"type\":\"object\"}",
    /// Whether it changes the app: a frame is built after it, and a
    /// read-only server (#1029) refuses it.
    writes: bool = false,
};

/// Why `add` refused.
pub const AddError = error{
    OutOfMemory,
    /// Not `app.` and the allowed characters, or past `max_name`.
    InvalidName,
    /// The description past `max_description` or not UTF-8.
    InvalidDescription,
    /// The schema past `max_schema` or not a JSON object.
    InvalidSchema,
    /// A method of that name is registered already.
    DuplicateMethod,
    /// `max_methods` registered already.
    TooMany,
};

/// One call of a method.
pub const Call = struct {
    /// The params, an object at most `max_depth` deep; the request's,
    /// gone once the handler returns.
    params: std.json.ObjectMap,
    /// For what the handler makes while answering; freed after.
    arena: std.mem.Allocator,
    /// The result, as JSON.
    out: *std.Io.Writer,
    /// A handler returning an error may say why, for the client.
    why: []const u8 = "",
};

/// One registered method.
pub const Entry = struct {
    name: []u8,
    description: []u8,
    params: []u8,
    writes: bool,
    ctx: *anyopaque,
    handler: *const fn (*anyopaque, *Call) anyerror!void,
};

gpa: std.mem.Allocator,
entries: std.ArrayList(Entry) = .empty,

/// No methods yet.
pub fn init(gpa: std.mem.Allocator) Methods {
    return .{ .gpa = gpa };
}

pub fn deinit(m: *Methods) void {
    for (m.entries.items) |*e| m.free(e);
    m.entries.deinit(m.gpa);
    m.* = undefined;
}

fn free(m: *Methods, e: *Entry) void {
    m.gpa.free(e.name);
    m.gpa.free(e.description);
    m.gpa.free(e.params);
}

/// Registers `spec`: `handler(ctx, call)` answers it. `ctx` is a pointer
/// the app keeps alive while it is registered. All or nothing.
pub fn add(m: *Methods, spec: Spec, ctx: anytype, comptime handler: anytype) AddError!void {
    const Ctx = @TypeOf(ctx);
    if (@typeInfo(Ctx) != .pointer) @compileError("a method's ctx is a pointer");
    const W = struct {
        fn h(p: *anyopaque, call: *Call) anyerror!void {
            return handler(@as(Ctx, @ptrCast(@alignCast(p))), call);
        }
    };
    if (!validName(spec.name)) return error.InvalidName;
    if (spec.description.len > max_description or !std.unicode.utf8ValidateSlice(spec.description)) return error.InvalidDescription;
    if (!try isObject(m.gpa, spec.params)) return error.InvalidSchema;
    if (m.find(spec.name) != null) return error.DuplicateMethod;
    if (m.entries.items.len >= max_methods) return error.TooMany;
    try m.entries.ensureUnusedCapacity(m.gpa, 1);
    const name = try m.gpa.dupe(u8, spec.name);
    errdefer m.gpa.free(name);
    const description = try m.gpa.dupe(u8, spec.description);
    errdefer m.gpa.free(description);
    const params = try m.gpa.dupe(u8, spec.params);
    oneLine(params);
    m.entries.appendAssumeCapacity(.{ .name = name, .description = description, .params = params, .writes = spec.writes, .ctx = @ptrCast(@constCast(ctx)), .handler = &W.h });
}

/// `app.` then 1 or more of `[A-Za-z0-9_.-]`, at most `max_name` in all.
fn validName(name: []const u8) bool {
    if (name.len <= prefix.len or name.len > max_name or !std.mem.startsWith(u8, name, prefix)) return false;
    for (name[prefix.len..]) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        else => return false,
    };
    return true;
}

/// Whether `text` is one JSON object, within `max_schema` and nested at most `max_depth`.
fn isObject(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
    if (text.len > max_schema) return false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    return v == .object and depthOf(v, max_depth) <= max_depth;
}

/// Unregisters `name`; false when there was none.
pub fn remove(m: *Methods, name: []const u8) bool {
    for (m.entries.items, 0..) |*e, i| if (std.mem.eql(u8, e.name, name)) {
        m.free(e);
        _ = m.entries.orderedRemove(i);
        return true;
    };
    return false;
}

/// Removes every method registered with `ctx`.
pub fn removeCtx(m: *Methods, ctx: *anyopaque) void {
    var i: usize = 0;
    while (i < m.entries.items.len) {
        if (m.entries.items[i].ctx == ctx) {
            m.free(&m.entries.items[i]);
            _ = m.entries.orderedRemove(i);
        } else i += 1;
    }
}

/// The method registered as `name`; null for none.
pub fn find(m: *const Methods, name: []const u8) ?*const Entry {
    for (m.entries.items) |*e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

/// How deep `v` nests (a scalar 0, `{}` 1), stopping past `limit`.
pub fn depthOf(v: std.json.Value, limit: usize) usize {
    return depthIn(v, 0, limit);
}

fn depthIn(v: std.json.Value, at: usize, limit: usize) usize {
    if (at > limit) return at;
    var most = at;
    switch (v) {
        .array => |a| {
            most = at + 1;
            for (a.items) |x| most = @max(most, depthIn(x, at + 1, limit));
        },
        .object => |o| {
            most = at + 1;
            var it = o.iterator();
            while (it.next()) |kv| most = @max(most, depthIn(kv.value_ptr.*, at + 1, limit));
        },
        else => {},
    }
    return most;
}

/// What `run` gives back.
pub const Answer = union(enum) {
    /// The result, JSON (`null` when the handler wrote nothing).
    ok: []const u8,
    /// The params weren't an object, or nested past `max_depth`.
    invalid_params,
    /// The result was past `max_result`, not JSON, or nested past `max_depth`.
    bad_result,
    /// The handler's error: its message.
    failed: []const u8,
};

/// Calls `e` with `params` (null: `{}`), everything in `arena`. Takes the
/// entry by value: a handler may remove or add methods while it runs.
pub fn run(e: Entry, arena: std.mem.Allocator, params: ?std.json.Value) error{OutOfMemory}!Answer {
    const p: std.json.ObjectMap = if (params) |v| switch (v) {
        .object => |o| o,
        else => return .invalid_params,
    } else .empty;
    if (params) |v| if (depthOf(v, max_depth) > max_depth) return .invalid_params;
    var out: std.Io.Writer.Allocating = .init(arena);
    var call: Call = .{ .params = p, .arena = arena, .out = &out.writer };
    e.handler(e.ctx, &call) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const why = if (call.why.len > 0) call.why else @errorName(err);
        return .{ .failed = cutUtf8(why, max_why) };
    };
    const written = out.written();
    if (written.len > max_result) return .bad_result;
    if (std.mem.trim(u8, written, " \t\r\n").len == 0) return .{ .ok = "null" };
    // JSON, nested within `max_depth` (#1027 review: what zui-mcp reads).
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, written, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .bad_result,
    };
    if (depthOf(parsed, max_depth) > max_depth) return .bad_result;
    oneLine(written);
    return .{ .ok = written };
}

/// Valid JSON on one line: a line break can only stand between tokens
/// (a string can't hold one raw), so each becomes a space, and the
/// server's line framing holds (a pretty-printed result is one reply).
fn oneLine(json: []u8) void {
    for (json) |*c| if (c.* == '\n' or c.* == '\r') {
        c.* = ' ';
    };
}

/// `s` cut to at most `n` bytes on a character; not UTF-8: empty.
fn cutUtf8(s: []const u8, n: usize) []const u8 {
    if (!std.unicode.utf8ValidateSlice(s)) return "";
    if (s.len <= n) return s;
    var end = n;
    while (end > 0 and (s[end] & 0xc0) == 0x80) end -= 1;
    return s[0..end];
}

const testing = std.testing;

const TestApp = struct {
    title: []const u8 = "Doc",
    edits: u32 = 0,
    fn doc(a: *TestApp, call: *Call) !void {
        try std.json.Stringify.value(.{ .title = a.title, .edits = a.edits }, .{}, call.out);
    }
    fn rename(a: *TestApp, call: *Call) !void {
        const v = call.params.get("title") orelse {
            call.why = "give a \"title\"";
            return error.InvalidParams;
        };
        if (v != .string) return error.InvalidParams;
        a.edits += 1;
    }
    fn nothing(_: *TestApp, _: *Call) !void {}
    fn broken(_: *TestApp, call: *Call) !void {
        try call.out.writeAll("{not json");
    }
    fn pretty(_: *TestApp, call: *Call) !void {
        try call.out.writeAll("{\n  \"a\": [\r\n 1 ]\n}\n");
    }
    fn huge(_: *TestApp, call: *Call) !void {
        try call.out.writeByte('"');
        try call.out.splatByteAll('x', max_result);
        try call.out.writeByte('"');
    }
};

test "#1027: add checks name, description and schema; find and remove" {
    var m: Methods = .init(testing.allocator);
    defer m.deinit();
    var app: TestApp = .{};
    try m.add(.{ .name = "app.doc", .description = "The document." }, &app, TestApp.doc);
    try testing.expectError(error.DuplicateMethod, m.add(.{ .name = "app.doc" }, &app, TestApp.doc));
    try testing.expectError(error.InvalidName, m.add(.{ .name = "doc" }, &app, TestApp.doc));
    try testing.expectError(error.InvalidName, m.add(.{ .name = "app." }, &app, TestApp.doc));
    try testing.expectError(error.InvalidName, m.add(.{ .name = "app.a b" }, &app, TestApp.doc));
    try testing.expectError(error.InvalidName, m.add(.{ .name = "tree" }, &app, TestApp.doc));
    try testing.expectError(error.InvalidSchema, m.add(.{ .name = "app.x", .params = "[1]" }, &app, TestApp.doc));
    try testing.expectError(error.InvalidSchema, m.add(.{ .name = "app.x", .params = "{" }, &app, TestApp.doc));
    try testing.expectError(error.InvalidDescription, m.add(.{ .name = "app.x", .description = "\xff" }, &app, TestApp.doc));
    try testing.expect(m.find("app.doc") != null);
    try testing.expect(m.remove("app.doc"));
    try testing.expect(m.find("app.doc") == null);
    try m.add(.{ .name = "app.a" }, &app, TestApp.doc);
    try m.add(.{ .name = "app.b" }, &app, TestApp.doc);
    m.removeCtx(&app);
    try testing.expectEqual(0, m.entries.items.len);
}

test "#1027: run gives the handler's JSON, null for nothing, its error in words; hostile params and results refused" {
    var m: Methods = .init(testing.allocator);
    defer m.deinit();
    var app: TestApp = .{};
    try m.add(.{ .name = "app.doc" }, &app, TestApp.doc);
    try m.add(.{ .name = "app.rename", .writes = true }, &app, TestApp.rename);
    try m.add(.{ .name = "app.nothing" }, &app, TestApp.nothing);
    try m.add(.{ .name = "app.broken" }, &app, TestApp.broken);
    try m.add(.{ .name = "app.huge" }, &app, TestApp.huge);
    try m.add(.{ .name = "app.pretty", .params = "{\n\"type\": \"object\"\n}" }, &app, TestApp.pretty);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // On one line, its schema too: the server frames replies by lines.
    try testing.expect(std.mem.indexOfAny(u8, m.find("app.pretty").?.params, "\r\n") == null);
    try testing.expect(std.mem.indexOfAny(u8, (try run(m.find("app.pretty").?.*, a, null)).ok, "\r\n") == null);
    try testing.expectEqualStrings("{\"title\":\"Doc\",\"edits\":0}", (try run(m.find("app.doc").?.*, a, null)).ok);
    try testing.expectEqualStrings("null", (try run(m.find("app.nothing").?.*, a, null)).ok);
    const missing = try run(m.find("app.rename").?.*, a, null);
    try testing.expectEqualStrings("give a \"title\"", missing.failed);
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"title\":\"New\"}", .{});
    _ = (try run(m.find("app.rename").?.*, a, params)).ok;
    try testing.expectEqual(1, app.edits);
    const wrong = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"title\":3}", .{});
    try testing.expectEqualStrings("InvalidParams", (try run(m.find("app.rename").?.*, a, wrong)).failed);
    try testing.expectEqual(Answer.invalid_params, try run(m.find("app.doc").?.*, a, .{ .integer = 3 }));
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(a, "{\"a\":");
    for (0..max_depth + 2) |_| try deep.append(a, '[');
    for (0..max_depth + 2) |_| try deep.append(a, ']');
    try deep.append(a, '}');
    const nested = try std.json.parseFromSliceLeaky(std.json.Value, a, deep.items, .{});
    try testing.expectEqual(Answer.invalid_params, try run(m.find("app.doc").?.*, a, nested));
    try testing.expectEqual(Answer.bad_result, try run(m.find("app.broken").?.*, a, null));
    try testing.expectEqual(Answer.bad_result, try run(m.find("app.huge").?.*, a, null));
}

test "#1027: add leaves nothing behind when memory runs out" {
    var app: TestApp = .{};
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, ap: *TestApp) !void {
            var m: Methods = .init(gpa);
            defer m.deinit();
            try m.add(.{ .name = "app.doc", .description = "d", .params = "{\"type\":\"object\"}" }, ap, TestApp.doc);
        }
    }.f, .{&app});
}

fn deepResult(_: *u8, call: *Call) !void {
    for (0..max_depth + 2) |_| try call.out.writeByte('[');
    for (0..max_depth + 2) |_| try call.out.writeByte(']');
}

test "#1027 review: a schema or a result nested past max_depth refused (so zui-mcp's reader takes every reply)" {
    var m: Methods = .{ .gpa = std.testing.allocator };
    defer m.deinit();
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(std.testing.allocator);
    for (0..max_depth + 1) |_| try deep.appendSlice(std.testing.allocator, "{\"a\":");
    try deep.append(std.testing.allocator, '1');
    for (0..max_depth + 1) |_| try deep.append(std.testing.allocator, '}');
    var ctx: u8 = 0;
    try std.testing.expectError(error.InvalidSchema, m.add(.{ .name = "app.deep", .params = deep.items }, &ctx, deepResult));
    try m.add(.{ .name = "app.deep" }, &ctx, deepResult);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(try run(m.find("app.deep").?.*, arena.allocator(), null) == .bad_result);
}
