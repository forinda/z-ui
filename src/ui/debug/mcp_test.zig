// SPDX-License-Identifier: MIT

//! Tests of the MCP adapter (`mcp.zig`) with a fake debug server.

const std = @import("std");
const testing = std.testing;
const mcp = @import("mcp.zig");

/// Answers as the debug server would, and remembers what it was asked.
const Fake = struct {
    method: []const u8 = "",
    params: []const u8 = "",
    shot: []const u8 = "{\"png\":\"iVBORw0K\",\"width\":4,\"height\":4}",

    pub fn call(f: *Fake, arena: std.mem.Allocator, method: []const u8, params: []const u8) mcp.Forward.Error!mcp.Forward.Reply {
        f.method = try arena.dupe(u8, method);
        f.params = try arena.dupe(u8, params);
        if (std.mem.eql(u8, method, "screenshot")) return .{ .result = f.shot };
        if (std.mem.eql(u8, method, "key")) return .{ .failed = "invalid params" };
        if (std.mem.eql(u8, method, "tree")) return .{ .result = "[{\"role\":\"button\",\"label\":\"OK\"}]" };
        return .{ .result = "true" };
    }
};

fn handle(arena: std.mem.Allocator, fake: *Fake, line: []const u8) !?std.json.Value {
    const reply = (try mcp.handle(arena, line, fake)) orelse return null;
    try testing.expect(std.mem.indexOfScalar(u8, reply, '\n') == null); // one line
    return try std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{});
}

test "initialize names the server and offers tools; notifications get no reply" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}}")).?;
    const result = r.object.get("result").?.object;
    try testing.expectEqualStrings("2025-06-18", result.get("protocolVersion").?.string);
    try testing.expect(result.get("capabilities").?.object.get("tools") != null);
    try testing.expectEqualStrings("zui-mcp", result.get("serverInfo").?.object.get("name").?.string);
    try testing.expectEqual(null, try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"));
    // A version we don't know: ours instead.
    const old = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"1999-01-01\"}}")).?;
    try testing.expectEqualStrings(mcp.protocol_version, old.object.get("result").?.object.get("protocolVersion").?.string);
}

/// The tool `name` in a tools/list reply.
fn tool(tools: []const std.json.Value, name: []const u8) std.json.ObjectMap {
    for (tools) |t| if (std.mem.eql(u8, t.object.get("name").?.string, name)) return t.object;
    @panic("no such tool");
}

test "tools/list describes every debug method with an input schema" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    const tools = r.object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(25, tools.len);
    for ([_][]const u8{ "screenshot", "tree", "click", "type", "key", "scroll", "stats", "wait_idle", "audit", "windows", "logs", "events", "frames", "counts", "overlay", "profile", "perf", "inspect", "diagnostics", "about", "actions", "fire", "values", "get", "set" }, tools) |name, t| try testing.expectEqualStrings(name, t.object.get("name").?.string);
    for (tools) |t| {
        try testing.expect(t.object.get("description").?.string.len > 0);
        try testing.expectEqualStrings("object", t.object.get("inputSchema").?.object.get("type").?.string);
    }
}

test "#942: logs is forwarded with its filters; its schema offers no follow" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    const logs = tool(r.object.get("result").?.object.get("tools").?.array.items, "logs");
    const props = logs.get("inputSchema").?.object.get("properties").?.object;
    try testing.expect(props.get("level") != null and props.get("scopes") != null and props.get("last") != null);
    try testing.expect(props.get("follow") == null);
    const out = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"logs\",\"arguments\":{\"level\":\"warning\",\"scopes\":[\"x11\"],\"last\":5}}}")).?;
    try testing.expectEqualStrings("logs", fake.method);
    try testing.expectEqualStrings("{\"level\":\"warning\",\"scopes\":[\"x11\"],\"last\":5}", fake.params);
    try testing.expect(!out.object.get("result").?.object.get("isError").?.bool);
}

test "#943: events is forwarded with its kinds, window and last; its schema offers no follow, nor text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    const events = tool(r.object.get("result").?.object.get("tools").?.array.items, "events");
    const props = events.get("inputSchema").?.object.get("properties").?.object;
    try testing.expect(props.get("kinds") != null and props.get("window") != null and props.get("last") != null);
    try testing.expect(props.get("follow") == null);
    for (props.get("kinds").?.object.get("items").?.object.get("enum").?.array.items) |k| try testing.expect(!std.mem.eql(u8, k.string, "text"));
    const out = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"events\",\"arguments\":{\"kinds\":[\"key\"],\"window\":1,\"last\":5}}}")).?;
    try testing.expectEqualStrings("events", fake.method);
    try testing.expectEqualStrings("{\"kinds\":[\"key\"],\"window\":1,\"last\":5}", fake.params);
    try testing.expect(!out.object.get("result").?.object.get("isError").?.bool);
}

test "#946: the console's tools: set's value of any kind and fire's name are forwarded as given" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    const set = tool(r.object.get("result").?.object.get("tools").?.array.items, "set");
    const schema = set.get("inputSchema").?.object;
    try testing.expectEqual(2, schema.get("required").?.array.items.len);
    const value = schema.get("properties").?.object.get("value").?.object;
    const types = value.get("type").?.array.items;
    for ([_][]const u8{ "boolean", "integer", "number", "string" }, types) |want, got| try testing.expectEqualStrings(want, got.string);
    _ = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"set\",\"arguments\":{\"name\":\"zoom\",\"value\":2.5}}}")).?;
    try testing.expectEqualStrings("set", fake.method);
    try testing.expectEqualStrings("{\"name\":\"zoom\",\"value\":2.5}", fake.params);
    _ = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"fire\",\"arguments\":{\"name\":\"file.save\"}}}")).?;
    try testing.expectEqualStrings("fire", fake.method);
    try testing.expectEqualStrings("{\"name\":\"file.save\"}", fake.params);
}

test "#562: every tool but windows and stats takes a window; it is forwarded as given" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    for (r.object.get("result").?.object.get("tools").?.array.items) |t| {
        const name = t.object.get("name").?.string;
        const props = t.object.get("inputSchema").?.object.get("properties").?.object;
        // The app's as a whole: no window.
        const global = [_][]const u8{ "windows", "stats", "wait_idle", "logs", "about", "values", "get", "set", "counts", "overlay", "profile", "perf", "diagnostics" };
        const takes = for (global) |g| {
            if (std.mem.eql(u8, name, g)) break false;
        } else true;
        try testing.expectEqual(takes, props.get("window") != null);
        if (takes) try testing.expectEqualStrings("integer", props.get("window").?.object.get("type").?.string);
    }
    _ = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"click\",\"arguments\":{\"x\":1,\"y\":2,\"window\":1}}}")).?;
    try testing.expectEqualStrings("click", fake.method);
    try testing.expect(std.mem.indexOf(u8, fake.params, "\"window\":1") != null);
    _ = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"windows\"}}")).?;
    try testing.expectEqualStrings("windows", fake.method);
}

test "tools/call forwards to the debug server; screenshots come back as images, failures as errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    var r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"click\",\"arguments\":{\"x\":5,\"y\":6}}}")).?;
    try testing.expectEqualStrings("click", fake.method);
    try testing.expectEqualStrings("{\"x\":5,\"y\":6}", fake.params);
    try testing.expectEqualStrings("text", r.object.get("result").?.object.get("content").?.array.items[0].object.get("type").?.string);

    r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"screenshot\"}}")).?;
    const image = r.object.get("result").?.object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("image", image.get("type").?.string);
    try testing.expectEqualStrings("image/png", image.get("mimeType").?.string);
    try testing.expectEqualStrings("iVBORw0K", image.get("data").?.string);
    try testing.expectEqualStrings("{}", fake.params);

    r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"key\",\"arguments\":{\"key\":\"nope\"}}}")).?;
    try testing.expect(r.object.get("result").?.object.get("isError").?.bool);

    r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"rm_rf\"}}")).?;
    try testing.expectEqual(-32602, r.object.get("error").?.object.get("code").?.integer);
}

test "malformed messages get JSON-RPC errors; ping answers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    try testing.expectEqual(-32700, (try handle(arena, &fake, "{oops")).?.object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(-32601, (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fly\"}")).?.object.get("error").?.object.get("code").?.integer);
    const pong = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}")).?;
    try testing.expectEqual(0, pong.object.get("result").?.object.count());
}

test "Socket forwards a tool call to a real debug server and back" {
    const Server = @import("Server.zig");
    const Ui = @import("../core/Ui.zig");
    const Headless = @import("../platform/headless/Window.zig");
    const linux = std.os.linux;
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/zui-mcp-test-{d}.sock", .{linux.getpid()}, 0);
    var server = try Server.listen(testing.allocator, path);
    defer server.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.debug = &server;
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    const App = struct {
        fn build(_: *@This(), f: *Ui.Frame) !void {
            try f.describe(.{ .role = .button, .label = "OK", .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 4 } });
        }
    };
    var app: App = .{};
    try ui.run(testing.io, &w, &app, App.build); // a tree to ask for

    const Caller = struct {
        socket: mcp.Socket,
        reply: ?[]const u8 = null,
        err: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),
        arena: std.heap.ArenaAllocator,

        fn run(c: *@This()) void {
            defer c.done.store(true, .release);
            c.reply = mcp.handle(c.arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"tree\"}}", &c.socket) catch |err| blk: {
                c.err = err;
                break :blk null;
            };
        }
    };
    var caller: Caller = .{ .socket = .{ .path = path }, .arena = .init(testing.allocator) };
    defer caller.arena.deinit();
    const thread = try std.Thread.spawn(.{}, Caller.run, .{&caller});
    var rounds: usize = 0;
    while (!caller.done.load(.acquire) and rounds < 2000) : (rounds += 1) {
        w.advance(16);
        try ui.run(testing.io, &w, &app, App.build);
        try std.Thread.yield();
    }
    thread.join();
    if (caller.err) |err| return err;
    const reply = caller.reply orelse return error.NoReply;
    try testing.expect(std.mem.indexOf(u8, reply, "\\\"label\\\":\\\"OK\\\"") != null);
    try testing.expect(std.mem.indexOf(u8, reply, "\"isError\":false") != null);
}

test "a debug server that isn't there is a tool error, not a crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var socket: mcp.Socket = .{ .path = "/tmp/zui-mcp-test-nobody-listens.sock" };
    const reply = (try mcp.handle(arena_state.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"tree\"}}", &socket)).?;
    try testing.expect(std.mem.indexOf(u8, reply, "\"isError\":true") != null);
}

test "a reply is one line of valid JSON whatever the debug server sends" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .shot = "{\"png\":\"a\\\"b\\nc\",\"width\":1,\"height\":1}" };
    const r = (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"screenshot\"}}")).?;
    const image = r.object.get("result").?.object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("a\"b\nc", image.get("data").?.string);
}

test "ids are strings or integers; deep nesting is refused, not a crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    try testing.expectEqual(-32600, (try handle(arena, &fake, "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}")).?.object.get("error").?.object.get("code").?.integer);
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":");
    try deep.appendNTimes(arena, '[', 300);
    try deep.appendNTimes(arena, ']', 300);
    try deep.append(arena, '}');
    try testing.expectEqual(-32600, (try handle(arena, &fake, deep.items)).?.object.get("error").?.object.get("code").?.integer);

    deep.clearRetainingCapacity();
    try deep.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"click\",\"arguments\":{\"x\":");
    try deep.appendNTimes(arena, '[', 300);
    try deep.appendNTimes(arena, ']', 300);
    try deep.appendSlice(arena, "}}}");
    try testing.expectEqual(-32602, (try handle(arena, &fake, deep.items)).?.object.get("error").?.object.get("code").?.integer);
}

test "wide arguments are not mistaken for deep ones" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"type\",\"arguments\":{\"text\":\"x\",\"extra\":[");
    for (0..500) |i| try line.print(arena, "{s}{{\"a\":[1]}}", .{if (i > 0) "," else ""});
    try line.appendSlice(arena, "]}}}");
    const r = (try handle(arena, &fake, line.items)).?;
    try testing.expect(r.object.get("result") != null);
}

test "a debug server that stops reading times out the call, sending included" {
    const linux = std.os.linux;
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/zui-mcp-test-{d}-deaf.sock", .{linux.getpid()}, 0);
    _ = linux.unlink(path);
    defer _ = linux.unlink(path);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const listener: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(listener);
    try testing.expectEqual(0, linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)));
    try testing.expectEqual(0, linux.listen(listener, 4)); // never accepts, never reads

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const big = try arena.alloc(u8, 4 << 20); // more than the socket buffers hold
    @memset(big, 'a');
    var socket: mcp.Socket = .{ .path = path, .timeout_ms = 200 };
    try testing.expectError(error.TimedOut, socket.call(arena, "type", try std.fmt.allocPrint(arena, "{{\"text\":\"{s}\"}}", .{big})));
}

/// A fake debug server with two app methods (#1027).
const WithMethods = struct {
    fake: Fake = .{},
    pub fn call(w: *WithMethods, arena: std.mem.Allocator, method: []const u8, params: []const u8) mcp.Forward.Error!mcp.Forward.Reply {
        if (std.mem.eql(u8, method, "methods")) return .{ .result = "[{\"name\":\"app.document\",\"description\":\"The open document.\",\"params\":{\"type\":\"object\",\"properties\":{}},\"writes\":false},{\"name\":\"app.set_zoom\",\"description\":\"Sets the zoom.\",\"params\":{\"type\":\"object\",\"properties\":{\"zoom\":{\"type\":\"integer\"}}},\"writes\":true},{\"name\":\"app.document\",\"params\":{}},{\"name\":3,\"params\":{}},{\"name\":\"app.x\",\"params\":[1]}]" };
        if (std.mem.eql(u8, method, "app.document")) {
            w.fake.method = try arena.dupe(u8, method);
            return .{ .result = "{\"title\":\"Doc\"}" };
        }
        return w.fake.call(arena, method, params);
    }
};

test "#1027: the app's methods are tools after zui's, named as MCP takes names; a call goes to the method" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w: WithMethods = .{};
    const r = (try mcp.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", &w)).?;
    const tools = (try std.json.parseFromSliceLeaky(std.json.Value, arena, r, .{})).object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(27, tools.len); // zui's 25, then the two good ones once
    try testing.expectEqualStrings("app-document", tools[25].object.get("name").?.string);
    try testing.expectEqualStrings("The open document.", tools[25].object.get("description").?.string);
    try testing.expectEqualStrings("app-set_zoom", tools[26].object.get("name").?.string);
    try testing.expectEqualStrings("integer", tools[26].object.get("inputSchema").?.object.get("properties").?.object.get("zoom").?.object.get("type").?.string);
    const c = (try mcp.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"app-document\",\"arguments\":{}}}", &w)).?;
    try testing.expectEqualStrings("app.document", w.fake.method);
    const content = (try std.json.parseFromSliceLeaky(std.json.Value, arena, c, .{})).object.get("result").?.object.get("content").?.array.items;
    try testing.expectEqualStrings("{\"title\":\"Doc\"}", content[0].object.get("text").?.string);
    const u = (try mcp.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"app-nope\"}}", &w)).?;
    try testing.expectEqualStrings("unknown tool", (try std.json.parseFromSliceLeaky(std.json.Value, arena, u, .{})).object.get("error").?.object.get("message").?.string);
}

/// App methods whose names `.`→`_` would have made one tool (#1027 review).
const Clashing = struct {
    fake: Fake = .{},
    gone: bool = false,
    pub fn call(w: *Clashing, arena: std.mem.Allocator, method: []const u8, _: []const u8) mcp.Forward.Error!mcp.Forward.Reply {
        if (std.mem.eql(u8, method, "methods")) return .{ .result = if (w.gone)
            "[{\"name\":\"app.a_b\",\"params\":{}},{\"name\":\"app.a-b\",\"params\":{}}]"
        else
            "[{\"name\":\"app.a.b\",\"params\":{}},{\"name\":\"app.a_b\",\"params\":{}},{\"name\":\"app.a-b\",\"params\":{}}]" };
        w.fake.method = try arena.dupe(u8, method);
        return .{ .result = "{}" };
    }
};

fn toolNames(arena: std.mem.Allocator, w: anytype) ![]const []const u8 {
    const r = (try mcp.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", w)).?;
    const tools = (try std.json.parseFromSliceLeaky(std.json.Value, arena, r, .{})).object.get("result").?.object.get("tools").?.array.items;
    var out: std.ArrayList([]const u8) = .empty;
    for (tools[25..]) |t| try out.append(arena, t.object.get("name").?.string); // after zui's own
    return out.items;
}

test "#1027 review: every method its own tool name, never another's: one gone leaves its name unknown" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w: Clashing = .{};
    const names = try toolNames(arena, &w);
    try testing.expectEqual(2, names.len); // a name with `-` left out: its tool name could be another's
    try testing.expectEqualStrings("app-a-b", names[0]);
    try testing.expectEqualStrings("app-a_b", names[1]);
    _ = (try mcp.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"app-a-b\"}}", &w)).?;
    try testing.expectEqualStrings("app.a.b", w.fake.method);
    w.gone = true; // app.a.b removed
    w.fake.method = "";
    const u = (try mcp.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"app-a-b\"}}", &w)).?;
    try testing.expectEqualStrings("unknown tool", (try std.json.parseFromSliceLeaky(std.json.Value, arena, u, .{})).object.get("error").?.object.get("message").?.string);
    try testing.expectEqualStrings("", w.fake.method);
}

const OnlyMore = struct {
    pub fn callTool(_: @This(), _: std.mem.Allocator, _: []const u8, _: ?std.json.Value) error{OutOfMemory}![]const u8 {
        return "{}";
    }
    pub fn moreTools(_: @This(), _: std.mem.Allocator) error{OutOfMemory}![]const mcp.Tool {
        return &.{ .{ .name = "x", .description = "", .schema = "{}" }, .{ .name = "y", .description = "", .schema = "{}" } };
    }
};

test "#1027 review: a server of no tools of its own lists the more tools as valid JSON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = (try mcp.handleWith(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}", .{ .name = "t", .instructions = "", .tools = &.{} }, OnlyMore{})).?;
    const tools = (try std.json.parseFromSliceLeaky(std.json.Value, arena, r, .{})).object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(2, tools.len);
}
