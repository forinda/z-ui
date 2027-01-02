// SPDX-License-Identifier: MIT

//! An MCP server (Model Context Protocol, https://modelcontextprotocol.io/
//! specification) that exposes a zui app's debug server (`Server.zig`) as
//! tools for agents. It speaks MCP's stdio transport: JSON-RPC 2.0, one
//! message per line on stdin/stdout. The agent starts it (`zui-mcp
//! <socket>`, or with no argument for the one app running, #944); each tool call is forwarded to the app's debug socket as the
//! method of the same name, its arguments as params.
//!
//! Handled: `initialize`, `ping`, `tools/list`, `tools/call`;
//! notifications (no id) get no reply. Screenshots come back as image
//! content, everything else as text (the debug server's JSON result); a
//! debug server error is a tool result with `isError`.
//!
//! `handle` is the protocol, with the forwarding passed in (tests use a
//! fake); `Socket` forwards to a real debug server.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sock = @import("sock.zig");

/// The MCP version answered when the client's isn't one we know.
pub const protocol_version = "2025-06-18";
const known_versions = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25" };

/// What forwarding a tool call to the debug server gives.
pub const Forward = struct {
    pub const Error = error{ OutOfMemory, DebugServerGone, TimedOut, BadReply };
    pub const Reply = union(enum) {
        /// The debug server's result, as JSON text.
        result: []const u8,
        /// Its error message.
        failed: []const u8,
    };
};

/// A tool as `tools/list` gives it: `schema` is its input's JSON Schema.
pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    schema: []const u8,
    /// The debug method it calls, when not its name (#1027: an app's).
    method: []const u8 = "",
};

const point = "\"x\":{\"type\":\"number\",\"description\":\"pixels from the left\"},\"y\":{\"type\":\"number\",\"description\":\"pixels from the top\"}";
/// The window a tool acts on (#562), as `windows` lists them.
const window = "\"window\":{\"type\":\"integer\",\"description\":\"the window's id, from windows; 0, the main one, by default\"}";

/// The debug server's methods, as MCP tools.
const tools = [_]Tool{
    .{ .name = "screenshot", .description = "A PNG of the app's window as it is drawn now.", .schema = "{\"type\":\"object\",\"properties\":{" ++ window ++ "}}" },
    .{ .name = "tree", .description = "The app's semantic tree: every widget's role, label, value, state and bounds (pixels), with parent and depth.", .schema = "{\"type\":\"object\",\"properties\":{" ++ window ++ "}}" },
    .{ .name = "click", .description = "Moves the pointer to (x, y) and clicks.", .schema = "{\"type\":\"object\",\"properties\":{" ++ point ++ ",\"button\":{\"type\":\"string\",\"enum\":[\"left\",\"right\",\"middle\"]}," ++ window ++ "},\"required\":[\"x\",\"y\"]}" },
    .{ .name = "type", .description = "Types text, as the keyboard would.", .schema = "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}," ++ window ++ "},\"required\":[\"text\"]}" },
    .{ .name = "key", .description = "Presses and releases a key (names like enter, escape, tab, left, page_down, a, f5) with modifiers. Types no text: use type for that.", .schema = "{\"type\":\"object\",\"properties\":{\"key\":{\"type\":\"string\"},\"mods\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"ctrl\",\"shift\",\"alt\",\"super\"]}}," ++ window ++ "},\"required\":[\"key\"]}" },
    .{ .name = "scroll", .description = "Moves the pointer to (x, y) and scrolls by (dx, dy) pixels, positive dy down, with modifiers held (ctrl for Ctrl+wheel zoom).", .schema = "{\"type\":\"object\",\"properties\":{" ++ point ++ ",\"dx\":{\"type\":\"number\"},\"dy\":{\"type\":\"number\"},\"mods\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"ctrl\",\"shift\",\"alt\",\"super\"]}}," ++ window ++ "},\"required\":[\"x\",\"y\"]}" },
    .{ .name = "stats", .description = "Performance numbers: frames shown and the p50/p95/p99/max of the last ones' build, render, present and total times in microseconds; glyph, shrunk image and text run caches (entries, hits, misses; bytes and budget for glyphs and images); what the app adds under app.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "wait_idle", .description = "Waits until the app has handled all input and drawn its last frame.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "audit", .description = "An accessibility audit of the next frame: interactive widgets without a name, targets under 24x24 px, text under WCAG contrast against what is drawn behind it, Tab going back up a column, Tab stops clipped or covered, relations naming missing nodes. Each finding: rule, WCAG criterion, role, label, bounds (pixels), detail.", .schema = "{\"type\":\"object\",\"properties\":{" ++ window ++ "}}" },
    .{ .name = "windows", .description = "The app's open windows: id (0 is the main one), title, width and height (pixels), and whether it has the keyboard focus. The other tools take a window id.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "logs", .description = "The app's recent log lines, oldest first (the last few thousand kept): seq, time (ms since 1970), level, scope (wayland, x11, core, net...), text. Filter by the least level, by scopes, and take the last n.", .schema = "{\"type\":\"object\",\"properties\":{\"level\":{\"type\":\"string\",\"enum\":[\"error\",\"warning\",\"info\",\"debug\"],\"description\":\"the least severe level wanted; debug by default\"},\"scopes\":{\"type\":\"array\",\"maxItems\":16,\"items\":{\"type\":\"string\"},\"description\":\"only these scopes; all by default\"},\"last\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":10000,\"description\":\"at most this many, the newest\"}}}" },
    .{ .name = "events", .description = "What the app heard and did lately, oldest first: input as frames took it (pointer, scroll, key, touch, pen, gesture, resize, close, drag, paste; no clipboard data, no text typed), frames shown (build, render, present ns, damage), focus moving (role, label), windows opening and closing, actions fired, the builder's messages, portal answers (what and outcome), and the app's own events (kind app: its name and data, JSON). Each: seq, time (ms since 1970), kind, window, and its fields. Filter by kinds and window, and take the last n.", .schema = "{\"type\":\"object\",\"properties\":{\"kinds\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"pointer\",\"scroll\",\"key\",\"touch\",\"pen\",\"gesture\",\"resize\",\"close\",\"drag\",\"paste\",\"frame\",\"focus\",\"window\",\"action\",\"message\",\"portal\",\"app\"]},\"description\":\"only these kinds; all by default\"},\"last\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":10000,\"description\":\"at most this many, the newest\"}," ++ window ++ "}}" },
    .{ .name = "frames", .description = "The last frames shown, oldest first: each its window, build, layout, render and present times in ns, why it was built (first, input, window, state, source, redraw, net, portal, else other) and its slowest phase. Take the last n.", .schema = "{\"type\":\"object\",\"properties\":{\"last\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":10000,\"description\":\"at most this many, the newest\"}," ++ window ++ "}}" },
    .{ .name = "counts", .description = "How often each of the builder's nodes was built, skipped and the time in it (its children's too), the most built first: each id, kind, text, built, skipped, ns. on turns counting on or off (off by default), reset starts it over (around an interaction: what it rebuilt).", .schema = "{\"type\":\"object\",\"properties\":{\"on\":{\"type\":\"boolean\"},\"reset\":{\"type\":\"boolean\"}}}" },
    .{ .name = "overlay", .description = "Outlines drawn over each frame shown, never in it: damage the areas it repainted (red), widgets every widget's region (blue). Answers the overlay as it is.", .schema = "{\"type\":\"object\",\"properties\":{\"damage\":{\"type\":\"boolean\"},\"widgets\":{\"type\":\"boolean\"}}}" },
    .{ .name = "profile", .description = "A profile of the frames shown: action start begins one (what a last one kept dropped), stop ends it and answers its summary (frames, average and worst ms, how many over budget_ms, default 16.7) and trace: Chrome's trace event format (Perfetto opens it), spans for each frame, its phases (build, layout, render, present) and the builder's nodes, counters for the caches.", .schema = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"start\",\"stop\"]},\"budget_ms\":{\"type\":\"number\",\"minimum\":1,\"maximum\":10000}},\"required\":[\"action\"]}" },
    .{ .name = "perf", .description = "A performance audit of the last frames shown: findings as diagnostics (ZUI-4001 frames over budget_ms and their slow phase, 4002 frames built for nothing new, 4003 text shaped again every frame, 4004 images shrunk again every frame, 4005 a filter rendering on one thread), each with why and the fix.", .schema = "{\"type\":\"object\",\"properties\":{\"budget_ms\":{\"type\":\"number\",\"minimum\":1,\"maximum\":10000}}}" },
    .{ .name = "inspect", .description = "What's at a point of a window (pixels) in the last frame shown: the builder's node (kind, style by name, text, id, rect; only with pick mode on: on true, recorded from the next frame), the widget's input region (id, rect, what it senses), the semantic node (role, label, states, bounds) and its state (hovered, pressed, focused; the main window only). A pick reads only; turning pick mode on or off (on) is a write, refused to a read-only server.", .schema = "{\"type\":\"object\",\"properties\":{\"on\":{\"type\":\"boolean\"},\"x\":{\"type\":\"number\"},\"y\":{\"type\":\"number\"}," ++ window ++ "}}" },
    .{ .name = "diagnostics", .description = "What zui told the app author is wrong lately (Debug checks, unknown styles): each a code (ZUI-1234), level, impact, message, where, why, the fix and its help page.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "about", .description = "Which app this is: its app id, pid, zui version, the main window's title and how many windows are open.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "actions", .description = "The app's named actions as the window's last frame had them: name, label, shortcut (as menus show it, \"Ctrl+S\"; null for none), enabled, checked (null for one that doesn't toggle).", .schema = "{\"type\":\"object\",\"properties\":{" ++ window ++ "}}" },
    .{ .name = "fire", .description = "Runs one of the app's actions by name in the window's next frame, as a menu item would. A disabled or unknown one is refused.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"the action's name, from actions\"}," ++ window ++ "},\"required\":[\"name\"]}" },
    .{ .name = "values", .description = "The values the app shows its console: name, kind (bool, int, float, text), value, and whether it can be set.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "get", .description = "One of the app's values by name: kind, value, whether it can be set (text past 4096 bytes is cut, cut: true).", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}" },
    .{ .name = "set", .description = "Sets one of the app's values by name, before its next frame: a value of its kind (a bool, an integer, a number, text of at most 4096 bytes); the app may refuse it.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"value\":{\"type\":[\"boolean\",\"integer\",\"number\",\"string\"],\"description\":\"of the value's kind, as values says\"}},\"required\":[\"name\",\"value\"]}" },
};

/// What an MCP server says of itself, and the tools it has.
pub const Info = struct {
    name: []const u8,
    version: []const u8 = "0.1.0",
    /// What the agent is told the server is for.
    instructions: []const u8,
    tools: []const Tool,
};

/// zui-mcp's.
const zui_info: Info = .{
    .name = "zui-mcp",
    .instructions = "Drives a running zui app (such as swala) through its debug server: look with screenshot and tree, act with click, type, key and scroll, then wait_idle before looking again; logs shows what the app logged. Positions are pixels. An app with several windows: windows lists them; pass a window id to the others.",
    .tools = &tools,
};

/// Handles one message (a line of JSON); returns the reply line (no
/// newline), or null for a notification. `fwd.call(arena, method,
/// params_json)` forwards a tool call.
pub fn handle(arena: std.mem.Allocator, line: []const u8, fwd: anytype) Forward.Error!?[]const u8 {
    const Calls = struct {
        fwd: @TypeOf(fwd),
        pub fn callTool(c: @This(), a: std.mem.Allocator, name: []const u8, args: ?std.json.Value) error{OutOfMemory}![]const u8 {
            return forwardTool(a, c.fwd, name, args);
        }
        /// #1027: the app's own methods, each a tool.
        pub fn moreTools(c: @This(), a: std.mem.Allocator) error{OutOfMemory}![]const Tool {
            return appTools(a, c.fwd);
        }
        /// #1027: a tool `moreTools` listed, by its name; null for none.
        pub fn callMore(c: @This(), a: std.mem.Allocator, name: []const u8, args: ?std.json.Value) error{OutOfMemory}!?[]const u8 {
            for (try appTools(a, c.fwd)) |t| if (std.mem.eql(u8, t.name, name)) return try forwardTool(a, c.fwd, t.method, args);
            return null;
        }
    };
    return handleWith(arena, line, zui_info, Calls{ .fwd = fwd });
}

/// Handles one message for the server `info` describes; tool calls go to
/// `server.callTool(arena, name, arguments)`, which returns the call's
/// result as JSON (`toolText`), its arguments an object or null, nested at
/// most `max_depth`.
pub fn handleWith(arena: std.mem.Allocator, line: []const u8, comptime info: Info, server: anytype) error{OutOfMemory}!?[]const u8 {
    const req = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch
        return try replyError(arena, "null", -32700, "parse error");
    if (req != .object) return try replyError(arena, "null", -32600, "invalid request");
    const id_value = req.object.get("id") orelse return null; // a notification
    // MCP ids are strings or integers (never null, never nested: echoed).
    const id = switch (id_value) {
        .integer, .number_string, .string => try stringify(arena, id_value),
        else => return try replyError(arena, "null", -32600, "invalid request"),
    };
    const method = req.object.get("method") orelse return try replyError(arena, id, -32600, "invalid request");
    if (method != .string) return try replyError(arena, id, -32600, "invalid request");
    const params: ?std.json.ObjectMap = if (req.object.get("params")) |p| (if (p == .object) p.object else null) else null;

    if (std.mem.eql(u8, method.string, "initialize")) {
        var version: []const u8 = protocol_version;
        if (params) |p| if (p.get("protocolVersion")) |v| if (v == .string) {
            for (known_versions) |k| if (std.mem.eql(u8, k, v.string)) {
                version = k;
            };
        };
        return try replyResult(arena, id, try std.fmt.allocPrint(arena, "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":\"{s}\",\"version\":\"{s}\"}},\"instructions\":{s}}}", .{ version, info.name, info.version, try stringify(arena, info.instructions) }));
    }
    if (std.mem.eql(u8, method.string, "ping")) return try replyResult(arena, id, "{}");
    if (std.mem.eql(u8, method.string, "tools/list")) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        w.writeAll("{\"tools\":[") catch return error.OutOfMemory;
        const more: []const Tool = if (comptime hasDecl(@TypeOf(server), "moreTools")) try server.moreTools(arena) else &.{};
        var any = false; // a tool written: the next after a comma
        for (info.tools) |t| {
            if (any) w.writeByte(',') catch return error.OutOfMemory;
            any = true;
            w.print("{{\"name\":\"{s}\",\"description\":", .{t.name}) catch return error.OutOfMemory;
            std.json.Stringify.value(t.description, .{}, w) catch return error.OutOfMemory;
            w.print(",\"inputSchema\":{s}}}", .{t.schema}) catch return error.OutOfMemory;
        }
        for (more) |t| {
            if (any) w.writeByte(',') catch return error.OutOfMemory;
            any = true;
            w.writeAll("{\"name\":") catch return error.OutOfMemory;
            std.json.Stringify.value(t.name, .{}, w) catch return error.OutOfMemory;
            w.writeAll(",\"description\":") catch return error.OutOfMemory;
            std.json.Stringify.value(t.description, .{}, w) catch return error.OutOfMemory;
            w.print(",\"inputSchema\":{s}}}", .{t.schema}) catch return error.OutOfMemory;
        }
        w.writeAll("]}") catch return error.OutOfMemory;
        return try replyResult(arena, id, out.written());
    }
    if (std.mem.eql(u8, method.string, "tools/call")) {
        const p = params orelse return try replyError(arena, id, -32602, "params missing");
        const name = p.get("name") orelse return try replyError(arena, id, -32602, "tool name missing");
        if (name != .string) return try replyError(arena, id, -32602, "tool name missing");
        const args = p.get("arguments");
        if (args) |a| if (tooDeep(a)) return try replyError(arena, id, -32602, "arguments nested too deep");
        const tool = for (info.tools) |t| {
            if (std.mem.eql(u8, t.name, name.string)) break t;
        } else {
            if (comptime hasDecl(@TypeOf(server), "callMore")) if (try server.callMore(arena, name.string, args)) |r| return try replyResult(arena, id, r);
            return try replyError(arena, id, -32602, "unknown tool");
        };
        return try replyResult(arena, id, try server.callTool(arena, tool.name, args));
    }
    return try replyError(arena, id, -32601, "method not found");
}

/// Whether `S` (or what it points at) has `name`.
fn hasDecl(comptime S: type, comptime name: []const u8) bool {
    const T = switch (@typeInfo(S)) {
        .pointer => |p| p.child,
        else => S,
    };
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => @hasDecl(T, name),
        else => false,
    };
}

/// #1027: the app's own methods (`methods`) as tools: each named as MCP
/// clients take tool names (`[A-Za-z0-9_-]`), its `.` as `-`
/// (`app.set_zoom` is `app-set_zoom`): no two methods share a name, and a
/// name never moves to another method as methods come and go (a method
/// whose name has a `-` of its own is left out); its description and
/// schema as the app gave them. None when the app can't be reached or
/// sends something else.
fn appTools(arena: std.mem.Allocator, fwd: anytype) error{OutOfMemory}![]const Tool {
    const reply = fwd.call(arena, "methods", "{}") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const json = switch (reply) {
        .result => |j| j,
        .failed => return &.{},
    };
    const list = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return &.{};
    if (list != .array) return &.{};
    var out: std.ArrayList(Tool) = .empty;
    for (list.array.items) |v| {
        if (v != .object) continue;
        const name = v.object.get("name") orelse continue;
        const params = v.object.get("params") orelse continue;
        if (name != .string or params != .object or name.string.len == 0 or name.string.len > 64) continue;
        // `.` as `-`: one method, one tool name, never another's, even as
        // methods come and go. A name with its own `-` could be another's
        // (`app.a-b`, `app.a.b`): left out. zui's own tools have no `-`.
        if (std.mem.indexOfScalar(u8, name.string, '-') != null) continue;
        const tool_name = try arena.dupe(u8, name.string);
        std.mem.replaceScalar(u8, tool_name, '.', '-');
        if (for (out.items) |t| {
            if (std.mem.eql(u8, t.name, tool_name)) break true;
        } else false) continue; // listed twice: the first
        const description: []const u8 = if (v.object.get("description")) |d| (if (d == .string) d.string else "") else "";
        try out.append(arena, .{ .name = tool_name, .description = description, .schema = try stringify(arena, params), .method = name.string });
    }
    return out.items;
}

/// A zui-mcp tool call, forwarded to the debug server.
fn forwardTool(arena: std.mem.Allocator, fwd: anytype, name: []const u8, arguments: ?std.json.Value) error{OutOfMemory}![]const u8 {
    const args = if (arguments) |a| try stringify(arena, a) else "{}";
    const reply = fwd.call(arena, name, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DebugServerGone => return toolText(arena, "the app's debug server can't be reached (is the app running, built with its debug server?)", true),
        error.TimedOut => return toolText(arena, "the app didn't answer in time (busy, or wait_idle on an app that never idles)", true),
        error.BadReply => return toolText(arena, "the debug server's reply couldn't be read (too large, or not JSON-RPC)", true),
    };
    switch (reply) {
        .failed => |message| return toolText(arena, message, true),
        .result => |json| {
            if (std.mem.eql(u8, name, "screenshot")) {
                const shot = std.json.parseFromSliceLeaky(struct { png: []const u8, width: i64, height: i64 }, arena, json, .{ .ignore_unknown_fields = true }) catch
                    return toolText(arena, "the debug server sent no picture", true);
                return std.fmt.allocPrint(arena, "{{\"content\":[{{\"type\":\"image\",\"data\":{s},\"mimeType\":\"image/png\"}},{{\"type\":\"text\",\"text\":\"{d}x{d} pixels\"}}]}}", .{ try stringify(arena, shot.png), shot.width, shot.height });
            }
            return toolText(arena, json, false);
        },
    }
}

/// Longest message read from the agent.
const max_line = 1 << 20;

/// MCP's stdio transport: reads messages from stdin, a line each, and
/// writes `handleFn(arena, line, ctx)`'s replies to stdout, until stdin
/// ends.
pub fn serveStdio(gpa: std.mem.Allocator, ctx: anytype, comptime handleFn: anytype) !void {
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    var buf: [64 << 10]u8 = undefined;
    while (true) {
        while (std.mem.indexOfScalar(u8, pending.items, '\n')) |end| {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const line = std.mem.trim(u8, pending.items[0..end], " \t\r");
            if (line.len > 0) if (try handleFn(arena.allocator(), line, ctx)) |reply| {
                writeAll(reply);
                writeAll("\n");
            };
            pending.replaceRangeAssumeCapacity(0, end + 1, &.{});
        }
        if (pending.items.len > max_line) {
            std.log.err("a message over {d} bytes; stopping", .{max_line});
            return;
        }
        const n = try stdinRead(&buf) orelse continue;
        if (n == 0) { // EOF: the agent is done; a last line without newline still counts
            if (pending.items.len == 0 or pending.items[pending.items.len - 1] == '\n') return;
            try pending.append(gpa, '\n');
        } else try pending.appendSlice(gpa, buf[0..n]);
    }
}

const std_io = struct {
    const STD_INPUT_HANDLE: u32 = @bitCast(@as(i32, -10));
    const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
    const ERROR_BROKEN_PIPE = 109;
    extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn ReadFile(h: ?*anyopaque, buf: [*]u8, len: u32, got: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn WriteFile(h: ?*anyopaque, buf: [*]const u8, len: u32, put: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
};

/// What stdin gave: its bytes, 0 at its end, null to try again (EINTR).
fn stdinRead(buf: []u8) error{ReadFailed}!?usize {
    if (builtin.os.tag == .windows) {
        var got: u32 = 0;
        if (std_io.ReadFile(std_io.GetStdHandle(std_io.STD_INPUT_HANDLE), buf.ptr, @intCast(@min(buf.len, std.math.maxInt(u32))), &got, null) == 0)
            return if (std_io.GetLastError() == std_io.ERROR_BROKEN_PIPE) 0 else error.ReadFailed;
        return got;
    }
    const n = linux.read(0, buf.ptr, buf.len);
    return switch (linux.errno(n)) {
        .SUCCESS => n,
        .INTR => null,
        else => error.ReadFailed,
    };
}

fn writeAll(bytes: []const u8) void {
    var done: usize = 0;
    if (builtin.os.tag == .windows) {
        while (done < bytes.len) {
            var put: u32 = 0;
            if (std_io.WriteFile(std_io.GetStdHandle(std_io.STD_OUTPUT_HANDLE), bytes[done..].ptr, @intCast(@min(bytes.len - done, std.math.maxInt(u32))), &put, null) == 0) std.process.exit(1);
            done += put;
        }
        return;
    }
    while (done < bytes.len) {
        const n = linux.write(1, bytes[done..].ptr, bytes.len - done);
        switch (linux.errno(n)) {
            .SUCCESS => done += n,
            .INTR => {},
            else => std.process.exit(1), // the agent went away
        }
    }
}

/// JSON nested deeper than this isn't written back out (std.json's
/// writer stops at 256 levels).
const max_depth = 64;

/// Whether `v` nests deeper than `max_depth` (walked without recursion:
/// a stack of the containers open, each with its next child).
fn tooDeep(v: std.json.Value) bool {
    if (!isContainer(v)) return false;
    const Open = struct { v: std.json.Value, next: usize };
    var stack: [max_depth]Open = undefined;
    stack[0] = .{ .v = v, .next = 0 };
    var len: usize = 1;
    while (len > 0) {
        const top = &stack[len - 1];
        const children: []const std.json.Value = switch (top.v) {
            .array => |a| a.items,
            .object => |o| o.values(),
            else => unreachable,
        };
        if (top.next == children.len) {
            len -= 1;
            continue;
        }
        const child = children[top.next];
        top.next += 1;
        if (!isContainer(child)) continue;
        if (len == stack.len) return true;
        stack[len] = .{ .v = child, .next = 0 };
        len += 1;
    }
    return false;
}

fn isContainer(v: std.json.Value) bool {
    return v == .array or v == .object;
}

/// A tool's result: its text, an error or not.
pub fn toolText(arena: std.mem.Allocator, text: []const u8, is_error: bool) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"content\":[{{\"type\":\"text\",\"text\":{s}}}],\"isError\":{}}}", .{ try stringify(arena, text), is_error });
}

/// `v` as JSON.
pub fn stringify(arena: std.mem.Allocator, v: anytype) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(arena, v, .{}) catch error.OutOfMemory;
}

fn replyResult(arena: std.mem.Allocator, id: []const u8, result: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id, result });
}

fn replyError(arena: std.mem.Allocator, id: []const u8, code: i32, message: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ id, code, message });
}

/// Forwards tool calls to a debug server's socket, one connection per
/// call.
pub const Socket = struct {
    path: []const u8,
    next_id: u64 = 1,

    /// How long a call may take, in ms, connecting and sending included
    /// (wait_idle waits for the app).
    timeout_ms: i64 = 30_000,
    /// Largest reply read (a 4K screenshot, base64).
    // A screenshot's PNG is compressed (#381); still copied as base64
    // and JSON on its way, so the reply's room stays generous.
    const max_reply = 128 << 20;

    pub fn call(s: *Socket, arena: std.mem.Allocator, method: []const u8, params: []const u8) Forward.Error!Forward.Reply {
        // Non-blocking, so one deadline covers connecting, sending and
        // reading: an app that stops reading can't hold the call.
        const deadline = sock.nowMs() + s.timeout_ms;
        const c = try sock.Client.connect(s.path, deadline);
        defer c.close();
        const id = s.next_id;
        s.next_id += 1;
        const request = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ id, method, params });
        try c.writeAll(request, deadline);
        // The reply: one line.
        var line: std.ArrayList(u8) = .empty;
        var buf: [64 << 10]u8 = undefined;
        while (std.mem.indexOfScalar(u8, line.items, '\n') == null) {
            if (line.items.len > max_reply) return error.BadReply;
            const n = try c.read(&buf, deadline);
            if (n == 0) return error.DebugServerGone;
            try line.appendSlice(arena, buf[0..n]);
        }
        const text = line.items[0..std.mem.indexOfScalar(u8, line.items, '\n').?];
        const reply = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.BadReply;
        if (reply != .object) return error.BadReply;
        if (reply.object.get("result")) |r| {
            if (tooDeep(r)) return error.BadReply;
            return .{ .result = try stringify(arena, r) };
        }
        if (reply.object.get("error")) |e| if (e == .object) if (e.object.get("message")) |m| if (m == .string) return .{ .failed = m.string };
        return error.BadReply;
    }
};
