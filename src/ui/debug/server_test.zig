// SPDX-License-Identifier: MIT

//! Tests of the debug server (`Server.zig`) over a real socket, with the
//! headless window: requests are written before `Ui.run`, which answers
//! them; the replies are read after.

const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const Server = @import("Server.zig");
const Ui = @import("../core/Ui.zig");
const Headless = @import("../platform/headless/Window.zig");
const png = @import("../render/png.zig");

/// An app with one button-like region at (0, 0, 10, 10) counting clicks.
const App = struct {
    clicks: u32 = 0,
    typed: [64]u8 = undefined,
    typed_len: usize = 0,
    keys: u32 = 0,
    scrolls: u32 = 0,
    /// Always another frame, each different: never idle.
    animate: bool = false,
    tick: u8 = 0,

    fn build(app: *App, f: *Ui.Frame) !void {
        if (app.animate) {
            f.redraw = true;
            app.tick +%= 1;
        }
        const id = f.id(@src(), 0);
        try f.describe(.{ .id = id, .role = .button, .label = "OK", .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 } });
        if ((try f.interact(id, .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ .click = true })).clicked) app.clicks += 1;
        for (f.events) |e| switch (e) {
            .text => |t| {
                @memcpy(app.typed[app.typed_len..][0..t.len], t.slice());
                app.typed_len += t.len;
            },
            .key => |k| if (k.pressed and k.sym == .enter and k.mods.ctrl) {
                app.keys += 1;
            },
            .scroll => app.scrolls += 1,
            else => {},
        };
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .color = .hex(0xff0000 | @as(u24, app.tick)) } });
    }
};

const Setup = struct {
    path_buf: [64]u8 = undefined,
    path: [:0]const u8 = "",
    server: Server = undefined,
    client: linux.fd_t = -1,
    ui: Ui = undefined,
    w: Headless = undefined,
    app: App = .{},

    var counter: u32 = 0;

    fn init(s: *Setup) !void {
        counter += 1;
        s.path = try std.fmt.bufPrintSentinel(&s.path_buf, "/tmp/zui-debug-test-{d}-{d}.sock", .{ linux.getpid(), counter }, 0);
        s.server = try Server.listen(testing.allocator, s.path);
        s.ui = Ui.init(testing.allocator);
        s.ui.debug = &s.server;
        s.w = try .open(testing.allocator, 4, 4, 1);
        s.client = try connect(s.path);
    }

    fn deinit(s: *Setup) void {
        _ = linux.close(s.client);
        s.w.close();
        s.ui.deinit();
        s.server.deinit();
    }

    fn send(s: *Setup, line: []const u8) void {
        _ = linux.write(s.client, line.ptr, line.len);
        _ = linux.write(s.client, "\n", 1);
    }

    fn run(s: *Setup) !void {
        s.w.advance(100);
        try s.ui.run(testing.io, &s.w, &s.app, App.build);
    }

    /// The next reply line, parsed (in `arena`).
    fn reply(s: *Setup, arena: std.mem.Allocator) !std.json.Value {
        var line: std.ArrayList(u8) = .empty;
        while (true) {
            var pfd = [_]linux.pollfd{.{ .fd = s.client, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&pfd, 1, 1000) == 0) return error.NoReply;
            var c: [1]u8 = undefined;
            if (linux.read(s.client, &c, 1) != 1) return error.NoReply;
            if (c[0] == '\n') break;
            try line.append(arena, c[0]);
        }
        return std.json.parseFromSliceLeaky(std.json.Value, arena, line.items, .{});
    }
};

fn connect(path: []const u8) !linux.fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const fd: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    if (linux.errno(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.ConnectFailed;
    return fd;
}

test "the socket is the user's alone, and goes away with the server" {
    var s: Setup = .{};
    try s.init();
    var st: linux.Statx = undefined;
    try testing.expectEqual(0, linux.statx(linux.AT.FDCWD, s.path, 0, .{ .MODE = true }, &st));
    try testing.expectEqual(0o600, st.mode & 0o777);
    s.deinit();
    try testing.expect(linux.errno(linux.statx(linux.AT.FDCWD, s.path, 0, .{ .MODE = true }, &st)) == .NOENT);
}

test "click, type, key and scroll reach the app as input; tree describes it" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try s.run(); // a first frame: clicks go to what it showed
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"click\",\"params\":{\"x\":5,\"y\":5}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"type\",\"params\":{\"text\":\"héllo, a long text past one event's thirty bytes\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"key\",\"params\":{\"key\":\"enter\",\"mods\":[\"ctrl\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":\"four\",\"method\":\"scroll\",\"params\":{\"x\":2,\"y\":2,\"dy\":30}}");
    try s.run();
    for ([_]std.json.Value{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 }, .{ .string = "four" } }) |id| {
        const r = try s.reply(arena);
        try testing.expectEqualDeep(id, r.object.get("id").?);
        try testing.expect(r.object.get("result") != null);
    }
    try testing.expectEqual(1, s.app.clicks);
    try testing.expectEqualStrings("héllo, a long text past one event's thirty bytes", s.app.typed[0..s.app.typed_len]);
    try testing.expectEqual(1, s.app.keys);
    try testing.expectEqual(1, s.app.scrolls);

    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tree\"}");
    try s.run();
    const tree = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqualStrings("button", tree[0].object.get("role").?.string);
    try testing.expectEqualStrings("OK", tree[0].object.get("label").?.string);
    try testing.expectEqual(10, tree[0].object.get("bounds").?.object.get("w").?.integer);
}

test "screenshot is a PNG of the frame; wait_idle answers once nothing is left to do" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"screenshot\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"wait_idle\"}");
    try s.run();
    const shot = try s.reply(arena);
    const b64 = shot.object.get("result").?.object.get("png").?.string;
    const bytes = try arena.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(b64));
    try std.base64.standard.Decoder.decode(bytes, b64);
    var image = try png.decode(testing.allocator, bytes);
    defer image.deinit(testing.allocator);
    try testing.expectEqual(4, image.width);
    try testing.expectEqual(2, (try s.reply(arena)).object.get("id").?.integer);
}

test "#684: audit answers the next frame's findings: the 10 px button is under the least target" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"audit\"}");
    try s.run();
    const found = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(1, found.len);
    const x = found[0].object;
    try testing.expectEqualStrings("target_size", x.get("rule").?.string);
    try testing.expectEqualStrings("2.5.8", x.get("criterion").?.string);
    try testing.expectEqualStrings("OK", x.get("label").?.string);
    try testing.expectEqual(10, x.get("bounds").?.object.get("w").?.integer);
}

test "malformed requests get JSON-RPC errors; a line too long closes the connection" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{not json");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"fly\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"click\",\"params\":{\"x\":\"left\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"key\",\"params\":{\"key\":\"nosuchkey\"}}");
    s.send("[1,2]");
    try s.run();
    const codes = [_]i64{ -32700, -32601, -32602, -32602, -32600 };
    for (codes) |code| {
        const r = try s.reply(arena);
        try testing.expectEqual(code, r.object.get("error").?.object.get("code").?.integer);
    }
    const huge = try arena.alloc(u8, Server.max_line + 10);
    @memset(huge, 'x');
    _ = linux.write(s.client, huge.ptr, huge.len);
    try s.run();
    var c: [1]u8 = undefined;
    var pfd = [_]linux.pollfd{.{ .fd = s.client, .events = linux.POLL.IN, .revents = 0 }};
    _ = linux.poll(&pfd, 1, 1000);
    try testing.expectEqual(0, linux.read(s.client, &c, 1)); // closed
}

test "deeply nested JSON is refused, not a crash" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"tree\",\"id\":");
    try line.appendNTimes(arena, '[', 300);
    try line.appendNTimes(arena, ']', 300);
    try line.append(arena, '}');
    s.send(line.items);
    try s.run();
    try testing.expectEqual(-32600, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
}

test "a request and the end of input together: one reply, waiting requests still answered" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try s.run(); // shown: no frame callback until the clock moves
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"key\",\"params\":{\"key\":\"enter\",\"mods\":[\"ctrl\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"wait_idle\"}");
    _ = linux.shutdown(s.client, linux.SHUT.WR);
    try s.run();
    try testing.expectEqual(1, (try s.reply(arena)).object.get("id").?.integer);
    try testing.expectEqual(2, (try s.reply(arena)).object.get("id").?.integer);
    try testing.expectError(error.NoReply, s.reply(arena)); // then closed, nothing else
}

test "requests run in order: lines after a waiting request wait for it" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"wait_idle\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tree\"}");
    try s.run();
    try testing.expectEqual(1, (try s.reply(arena)).object.get("id").?.integer);
    try testing.expectEqual(2, (try s.reply(arena)).object.get("id").?.integer);
}

test "notifications are handled without a reply" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"method\":\"key\",\"params\":{\"key\":\"enter\",\"mods\":[\"ctrl\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"method\":\"fly\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tree\"}");
    try s.run();
    try testing.expectEqual(3, (try s.reply(arena)).object.get("id").?.integer);
    try testing.expectEqual(1, s.app.keys);
}

test "input past the event queue's room waits its turn; long text is refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var all: std.ArrayList(u8) = .empty;
    for (0..150) |i| try all.print(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"key\",\"params\":{{\"key\":\"enter\",\"mods\":[\"ctrl\"]}}}}\n", .{i});
    _ = linux.write(s.client, all.items.ptr, all.items.len); // 300 events in one write
    for (0..10) |_| try s.run();
    try testing.expectEqual(150, s.app.keys);
    try testing.expectEqual(0, s.w.events.dropped);
    for (0..150) |_| _ = try s.reply(arena);

    const long = try arena.alloc(u8, Server.max_text + 1);
    @memset(long, 'a');
    s.send(try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"type\",\"params\":{{\"text\":\"{s}\"}}}}", .{long}));
    try s.run();
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
}

test "screenshot and wait_idle are answered while the window can't draw (hidden)" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try s.run(); // shown: no frame callback until the clock moves
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"key\",\"params\":{\"key\":\"enter\",\"mods\":[\"ctrl\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"screenshot\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"wait_idle\"}");
    s.w.frame_due = s.w.clock + 1_000_000; // hidden: no frame callback comes
    try testing.expect(!s.w.canDraw());
    try s.ui.run(testing.io, &s.w, &s.app, App.build); // the clock doesn't move
    try testing.expectEqual(1, (try s.reply(arena)).object.get("id").?.integer);
    try testing.expect((try s.reply(arena)).object.get("result").?.object.get("png") != null);
    try testing.expectEqual(3, (try s.reply(arena)).object.get("id").?.integer);
    try testing.expectEqual(1, s.app.keys);
}

test "bad scroll amounts are refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"scroll\",\"params\":{\"x\":1,\"y\":1,\"dy\":\"down\"}}");
    try s.run();
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
}

test "listen replaces only a stale socket: not a file, not a live server" {
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/zui-debug-test-{d}-file", .{linux.getpid()}, 0);
    const fd: linux.fd_t = @intCast(linux.open(path, .{ .CREAT = true, .ACCMODE = .WRONLY, .CLOEXEC = true }, 0o600));
    _ = linux.close(fd);
    defer _ = linux.unlink(path);
    try testing.expectError(error.AddressInUse, Server.listen(testing.allocator, path));
    var st: linux.Statx = undefined;
    try testing.expectEqual(0, linux.statx(linux.AT.FDCWD, path, 0, .{ .MODE = true }, &st)); // still there

    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    try testing.expectError(error.AddressInUse, Server.listen(testing.allocator, s.path));
}

test "a client that hangs up while waiting gives its slot back" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    s.app.animate = true; // wait_idle never comes
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"wait_idle\"}");
    try s.run();
    _ = linux.close(s.client); // gave up (an MCP timeout)
    s.client = -1;
    try s.run();
    for (s.server.clients) |c| try testing.expectEqual(null, c);
}

test "input past what the app's queue holds waits on a hidden window too" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try s.run();
    s.w.frame_due = s.w.clock + 1_000_000; // hidden: no frame callback comes
    var all: std.ArrayList(u8) = .empty;
    for (0..150) |i| try all.print(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"key\",\"params\":{{\"key\":\"enter\",\"mods\":[\"ctrl\"]}}}}\n", .{i});
    try all.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":150,\"method\":\"wait_idle\"}\n");
    _ = linux.write(s.client, all.items.ptr, all.items.len);
    try s.ui.run(testing.io, &s.w, &s.app, App.build); // the clock doesn't move
    for (0..151) |_| _ = try s.reply(arena);
    try testing.expectEqual(150, s.app.keys);
    try testing.expectEqual(0, s.ui.pending.dropped);
}

/// An app of two windows, each with a button counting its clicks.
const TwoApp = struct {
    clicks: [2]u32 = .{ 0, 0 },

    fn build(app: *TwoApp, f: *Ui.Frame) !void {
        const k: usize = if (f.window_id == .main) 0 else 1;
        f.title = if (k == 0) "Main" else "Second";
        const id = f.id(@src(), 0);
        try f.describe(.{ .id = id, .role = .button, .label = if (k == 0) "One" else "Two", .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 4 } });
        if ((try f.interact(id, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .{ .click = true })).clicked) app.clicks[k] += 1;
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0x112233) } });
    }
};

test "#562: windows lists the open windows; each method takes a window, the main one by default" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: TwoApp = .{};
    const other = try s.ui.openWindow(.{ .width = 6, .height = 5 });
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);

    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"windows\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"click\",\"params\":{\"x\":1,\"y\":1,\"window\":" ++ "1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tree\",\"params\":{\"window\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tree\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"screenshot\",\"params\":{\"window\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"click\",\"params\":{\"x\":1,\"y\":1,\"window\":9}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"key\",\"params\":{\"key\":\"a\",\"window\":\"one\"}}");
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    try testing.expectEqual(@as(u32, @backingInt(other)), 1);

    const list = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(2, list.len);
    try testing.expectEqual(0, list[0].object.get("id").?.integer);
    try testing.expectEqualStrings("Main", list[0].object.get("title").?.string);
    try testing.expectEqual(4, list[0].object.get("width").?.integer);
    try testing.expectEqual(1, list[1].object.get("id").?.integer);
    try testing.expectEqualStrings("Second", list[1].object.get("title").?.string);
    try testing.expectEqual(6, list[1].object.get("width").?.integer);
    try testing.expectEqual(5, list[1].object.get("height").?.integer);
    try testing.expect(list[0].object.get("focused").? == .bool);

    try testing.expect((try s.reply(arena)).object.get("result") != null);
    const tree1 = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqualStrings("Two", tree1[0].object.get("label").?.string);
    const tree0 = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqualStrings("One", tree0[0].object.get("label").?.string);
    const shot = (try s.reply(arena)).object.get("result").?.object;
    try testing.expectEqual(6, shot.get("width").?.integer);
    try testing.expectEqual(5, shot.get("height").?.integer);
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer); // no window 9
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer); // not an id
    try testing.expectEqual([2]u32{ 0, 1 }, app.clicks);
}

test "review of #719: a screenshot or audit waiting on a window that closes is answered with an error; later requests go on" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: TwoApp = .{};
    const other = try s.ui.openWindow(.{ .width = 6, .height = 5 });
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);

    // Taken while it is open; it closes before its next frame.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"screenshot\",\"params\":{\"window\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"audit\",\"params\":{\"window\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"windows\"}");
    s.ui.platformWindow(Headless, other).?.inject(.close);
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);

    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(1, (try s.reply(arena)).object.get("result").?.array.items.len);
}

fn msNow() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

/// Reads what has come on `fd` into `out` until `want` lines are in,
/// letting the server write more between reads (`poll`).
fn drain(s: *Setup, out: *std.ArrayList(u8), want: usize) !void {
    var buf: [64 << 10]u8 = undefined;
    for (0..5000) |_| {
        if (std.mem.count(u8, out.items, "\n") >= want) return;
        _ = try s.server.poll(&s.w, &.{}, .{}, 0);
        var pfd = [_]linux.pollfd{.{ .fd = s.client, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&pfd, 1, 1) == 0) continue;
        const n = linux.read(s.client, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return error.NoReply;
        try out.appendSlice(testing.allocator, buf[0..n]);
    }
    return error.NoReply;
}

test "a client slow to read its replies holds nothing up; they come whole as it reads" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    s.w.close();
    s.w = try .open(testing.allocator, 600, 600, 1); // a screenshot far bigger than the socket's buffer
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"screenshot\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"wait_idle\"}");
    const start = msNow();
    try s.run(); // nobody reads yet
    try testing.expect(msNow() - start < 500);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try drain(&s, &out, 2);
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"png\"") != null);
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"id\":2") != null);
}

test "a client whose unread replies pile up past the limit is dropped" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    s.server.max_queued = 1 << 20;
    s.w.close();
    s.w = try .open(testing.allocator, 600, 600, 1); // ~2 MB a screenshot
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"screenshot\"}");
    try s.run();
    for (s.server.clients) |c| try testing.expectEqual(null, c);
}

test "a client done sending, its reply waiting for room, leaves nothing pending: the loop sleeps" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    s.w.close();
    s.w = try .open(testing.allocator, 600, 600, 1); // a screenshot far bigger than the socket's buffer
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"screenshot\"}");
    _ = linux.shutdown(s.client, linux.SHUT.WR); // as `nc -N` or `echo … |` do
    try s.run();
    try testing.expect(!s.server.pending(&s.w, 0)); // nothing to do until the client reads
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try drain(&s, &out, 1);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"png\"") != null);
}

test "stats: frame times with percentiles, cache sizes and hit rates, and what the app adds" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Extra = struct {
        parses: u32 = 7,
        fn write(ctx: *anyopaque, w: *std.json.Stringify) std.json.Stringify.Error!void {
            const e: *@This() = @ptrCast(@alignCast(ctx));
            try w.objectField("parse_count");
            try w.write(e.parses);
        }
    };
    var extra: Extra = .{};
    s.ui.stats_hook = .{ .ctx = &extra, .write = Extra.write };
    s.app.animate = true; // frames to time
    for (0..3) |_| {
        s.w.advance(20);
        try s.ui.run(testing.io, &s.w, &s.app, App.build);
    }
    s.app.animate = false;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"stats\"}");
    try s.run();
    const r = (try s.reply(arena)).object.get("result").?.object;
    const frames = r.get("frames").?.object;
    try testing.expect(frames.get("shown").?.integer >= 3);
    // Every frame shown is timed (fewer than the 240 kept).
    try testing.expectEqual(frames.get("shown").?.integer, frames.get("kept").?.integer);
    const total = frames.get("total_us").?.object;
    for ([_][]const u8{ "p50", "p95", "p99", "max" }) |name| try testing.expect(total.get(name).?.integer >= 0);
    try testing.expect(total.get("max").?.integer >= total.get("p50").?.integer);
    for ([_][]const u8{ "build_us", "render_us", "present_us" }) |name| try testing.expect(frames.get(name) != null);
    const caches = r.get("caches").?.object;
    for ([_][]const u8{ "glyphs", "runs", "images" }) |name| {
        const c = caches.get(name).?.object;
        for ([_][]const u8{ "entries", "hits", "misses" }) |field| try testing.expect(c.get(field).?.integer >= 0);
    }
    for ([_][]const u8{ "glyphs", "images" }) |name| for ([_][]const u8{ "bytes", "budget" }) |field| try testing.expect(caches.get(name).?.object.get(field) != null);
    try testing.expect(caches.get("widget_state").?.object.get("entries") != null);
    try testing.expectEqual(7, r.get("app").?.object.get("parse_count").?.integer);
}

const Log = @import("log.zig");

/// The next line on the client, parsed, waiting at most `ms`.
fn lineWithin(s: *Setup, arena: std.mem.Allocator, ms: i32) !?std.json.Value {
    var line: std.ArrayList(u8) = .empty;
    while (true) {
        var pfd = [_]linux.pollfd{.{ .fd = s.client, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&pfd, 1, ms) == 0) return null;
        var c: [1]u8 = undefined;
        if (linux.read(s.client, &c, 1) != 1) return null;
        if (c[0] == '\n') break;
        try line.append(arena, c[0]);
    }
    return try std.json.parseFromSliceLeaky(std.json.Value, arena, line.items, .{});
}

test "#942: logs answers the lines kept, by least level and scopes, the last of them" {
    var buf: [64 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&buf);
    const r = &ring;
    var s: Setup = .{};
    try s.init();
    defer s.deinit(); // before the ring goes
    s.server.log_ring = r;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    r.push(.debug, "wayland", "a debug line");
    r.push(.info, "core", "an info line");
    r.push(.warn, "x11", "a warning");
    r.push(.err, "core", "an error");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"logs\",\"params\":{\"level\":\"warning\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"logs\",\"params\":{\"scopes\":[\"core\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"logs\",\"params\":{\"level\":\"info\",\"last\":2}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"logs\",\"params\":{\"level\":\"err\",\"scopes\":[\"x11\",\"core\"]}}");
    try s.run();
    const all = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(4, all.len);
    const first = all[0].object;
    try testing.expectEqual(0, first.get("seq").?.integer);
    try testing.expectEqualStrings("debug", first.get("level").?.string);
    try testing.expectEqualStrings("wayland", first.get("scope").?.string);
    try testing.expectEqualStrings("a debug line", first.get("text").?.string);
    try testing.expect(first.get("time").?.integer > 1_600_000_000_000);
    const warned = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(2, warned.len);
    try testing.expectEqualStrings("warning", warned[0].object.get("level").?.string);
    const core = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(2, core.len);
    try testing.expectEqualStrings("an error", core[1].object.get("text").?.string);
    const last = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(2, last.len);
    try testing.expectEqualStrings("a warning", last[0].object.get("text").?.string);
    const errs = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(1, errs.len);
    try testing.expectEqualStrings("error", errs[0].object.get("level").?.string);
}

test "#942: logs with follow streams later lines as notifications, filtered; another logs replaces it" {
    var buf: [64 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&buf);
    const r = &ring;
    var s: Setup = .{};
    try s.init();
    defer s.deinit(); // before the ring goes
    s.server.log_ring = r;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    r.push(.info, "core", "before");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"follow\":true,\"level\":\"info\"}}");
    try s.run();
    try testing.expectEqual(1, (try s.reply(arena)).object.get("result").?.array.items.len);
    r.push(.debug, "core", "too chatty");
    r.push(.warn, "x11", "after \"quoted\"\nnew line \x01 control");
    try s.run();
    const n = (try lineWithin(&s, arena, 1000)).?.object;
    try testing.expect(n.get("id") == null);
    try testing.expectEqualStrings("log", n.get("method").?.string);
    const p = n.get("params").?.object;
    try testing.expectEqualStrings("after \"quoted\"\nnew line \x01 control", p.get("text").?.string);
    try testing.expectEqual(2, p.get("seq").?.integer);
    try testing.expectEqualStrings("warning", p.get("level").?.string);
    try testing.expectEqual(null, try lineWithin(&s, arena, 50)); // the debug line not sent
    // Replaced: no follow now.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"logs\",\"params\":{\"last\":0}}");
    try s.run();
    try testing.expectEqual(0, (try s.reply(arena)).object.get("result").?.array.items.len);
    r.push(.err, "core", "unheard");
    try s.run();
    try testing.expectEqual(null, try lineWithin(&s, arena, 50));
    try testing.expectEqual(0, r.followers);
}

test "#942: a line from another thread wakes the loop only while a client follows" {
    var buf: [64 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&buf);
    const r = &ring;
    var s: Setup = .{};
    try s.init();
    defer s.deinit(); // before the ring goes
    s.server.log_ring = r;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try s.run();
    const T = struct {
        fn run(to: *Log.Ring) void {
            to.push(.info, "net", "from a thread");
        }
    };
    var t = try std.Thread.spawn(.{}, T.run, .{r});
    t.join();
    try testing.expect(!readable(s.server.epoll));
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"follow\":true}}");
    try s.run();
    try testing.expectEqual(1, (try s.reply(arena)).object.get("result").?.array.items.len);
    try testing.expect(!readable(s.server.epoll));
    t = try std.Thread.spawn(.{}, T.run, .{r});
    t.join();
    try testing.expect(readable(s.server.epoll));
    try s.run();
    try testing.expectEqualStrings("from a thread", (try lineWithin(&s, arena, 1000)).?.object.get("params").?.object.get("text").?.string);
    try testing.expect(!readable(s.server.epoll)); // drained
    // Heard: the next line wakes it again.
    t = try std.Thread.spawn(.{}, T.run, .{r});
    t.join();
    try testing.expect(readable(s.server.epoll));
    // Lines waiting for a follower with room: the loop handles them
    // before it sleeps.
    try testing.expect(s.server.pending(&s.w, 0));
    try s.run();
    try testing.expect(!s.server.pending(&s.w, 0));
    _ = (try lineWithin(&s, arena, 1000)).?;
    _ = linux.close(s.client);
    s.client = try connect(s.path);
    try s.run(); // the follower gone
    try testing.expectEqual(0, r.followers);
    t = try std.Thread.spawn(.{}, T.run, .{r});
    t.join();
    try testing.expect(!readable(s.server.epoll)); // nobody follows: no wake
}

fn readable(fd: linux.fd_t) bool {
    var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&pfd, 1, 0) == 1;
}

test "#942: logs params are checked" {
    var buf: [64 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&buf);
    const r = &ring;
    var s: Setup = .{};
    try s.init();
    defer s.deinit(); // before the ring goes
    s.server.log_ring = r;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var seventeen: std.ArrayList(u8) = .empty;
    try seventeen.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"scopes\":[");
    for (0..17) |i| try seventeen.print(arena, "{s}\"s{d}\"", .{ if (i > 0) "," else "", i });
    try seventeen.appendSlice(arena, "]}}");
    const bad = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"level\":\"loud\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"level\":3}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"scopes\":\"core\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"scopes\":[1]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"scopes\":[\"\"]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"scopes\":[\"abcdefghijklmnopqrstuvwxyz0123456\"]}}",
        seventeen.items,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"last\":-1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"last\":10001}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"last\":1.5}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"follow\":1}}",
    };
    for (bad) |line| s.send(line);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"logs\",\"params\":{\"scopes\":[\"abcdefghijklmnopqrstuvwxyz012345\"],\"last\":10000}}");
    try s.run();
    for (bad) |_| try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(2, (try s.reply(arena)).object.get("id").?.integer);
    try testing.expectEqual(0, r.followers); // a bad follow follows nothing
}

test "#942: a follower slow to read is kept: lines it missed are counted, then the newest come" {
    var buf: [32 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&buf);
    const r = &ring;
    var s: Setup = .{};
    try s.init();
    defer s.deinit(); // before the ring goes
    s.server.log_ring = r;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"follow\":true}}");
    try s.run();
    _ = try s.reply(arena);
    // 1 MiB of lines while the client reads nothing.
    var line: [1000]u8 = @splat('z');
    var pushed: u64 = 0;
    for (0..64) |_| {
        for (0..16) |_| { // under the ring's size between turns
            _ = std.fmt.bufPrint(line[0..12], "{d:0>12}", .{pushed}) catch unreachable;
            r.push(.info, "core", &line);
            pushed += 1;
        }
        try s.run();
        // What waits unread is held near the window, not all of it.
        const c = s.server.clients[0].?;
        try testing.expect(c.out.items.len - c.sent < Server.stream_window + (32 << 10));
    }
    try testing.expect(s.server.clients[0] != null);
    var got: u64 = 0;
    var dropped: u64 = 0;
    var last_seq: i64 = -1;
    while (try lineWithin(&s, arena, 200)) |v| {
        const method = v.object.get("method").?.string;
        const p = v.object.get("params").?.object;
        if (std.mem.eql(u8, method, "dropped")) {
            try testing.expectEqualStrings("logs", p.get("stream").?.string);
            dropped += @intCast(p.get("count").?.integer);
        } else {
            const seq = p.get("seq").?.integer;
            try testing.expect(seq > last_seq);
            last_seq = seq;
            got += 1;
        }
        // Reading lets the server send more.
        if (got % 50 == 0) try s.run();
        _ = arena_state.reset(.retain_capacity);
    }
    try s.run();
    while (try lineWithin(&s, arena, 200)) |v| {
        if (std.mem.eql(u8, v.object.get("method").?.string, "dropped")) dropped += @intCast(v.object.get("params").?.object.get("count").?.integer) else {
            last_seq = v.object.get("params").?.object.get("seq").?.integer;
            got += 1;
        }
    }
    try testing.expect(dropped > 0);
    try testing.expectEqual(pushed, got + dropped);
    try testing.expectEqual(@as(i64, @intCast(pushed - 1)), last_seq);
    try testing.expect(s.server.clients[0] != null);
}

test "#942: the backlog reply fails cleanly out of memory" {
    var buf: [8 << 10]u8 = undefined;
    var r: Log.Ring = .init(&buf);
    for (0..20) |i| {
        var line: [16]u8 = undefined;
        r.push(.info, "core", std.fmt.bufPrint(&line, "line {d}", .{i}) catch unreachable);
    }
    try testing.checkAllAllocationFailures(testing.allocator, backlogOnce, .{&r});
}

fn backlogOnce(gpa: std.mem.Allocator, r: *Log.Ring) !void {
    const filter: Server.Filter = .{ .least = .info };
    const lines = try Server.backlog(gpa, r, &filter, 5);
    defer gpa.free(lines.json);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, lines.json, .{});
    defer parsed.deinit();
    try testing.expectEqual(5, parsed.value.array.items.len);
    try testing.expectEqualStrings("line 19", parsed.value.array.items[4].object.get("text").?.string);
    try testing.expectEqual(20, lines.next.seq);
}

test "#942: a follower whose window is full isn't woken for each line; read, its lines flow and wake it again" {
    var buf: [32 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&buf);
    const r = &ring;
    var s: Setup = .{};
    try s.init();
    defer s.deinit(); // before the ring goes
    s.server.log_ring = r;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"follow\":true}}");
    try s.run();
    _ = try s.reply(arena);
    var line: [1000]u8 = @splat('w');
    var turns: usize = 0;
    while (s.server.clients[0].?.out.items.len - s.server.clients[0].?.sent < Server.stream_window) : (turns += 1) {
        try testing.expect(turns < 500);
        for (0..16) |_| r.push(.info, "core", &line);
        try s.run();
    }
    // The turn that filled it armed the wake: one more, then none.
    r.push(.info, "core", "no room for it");
    try s.run();
    r.push(.info, "core", "nor this");
    try testing.expect(!readable(s.server.epoll));
    try s.run();
    r.push(.info, "core", "nor that");
    try testing.expect(!readable(s.server.epoll));
    // Read all: the server sends the rest as room comes.
    var got: usize = 0;
    while (try lineWithin(&s, arena, 200)) |_| {
        got += 1;
        if (got % 50 == 0) try s.run();
        _ = arena_state.reset(.retain_capacity);
    }
    try s.run();
    while (try lineWithin(&s, arena, 200)) |_| _ = arena_state.reset(.retain_capacity);
    // Caught up: the next line wakes the loop.
    r.push(.info, "core", "the newest");
    try testing.expect(readable(s.server.epoll));
    try s.run();
    try testing.expectEqualStrings("the newest", (try lineWithin(&s, arena, 1000)).?.object.get("params").?.object.get("text").?.string);
}

test "#942: lines streamed out of memory stay for the next turn, the loop going on" {
    var buf: [32 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&buf);
    const r = &ring;
    var s: Setup = .{};
    try s.init();
    defer s.deinit(); // before the ring goes
    s.server.log_ring = r;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"follow\":true}}");
    try s.run();
    _ = try s.reply(arena);
    // Each allocation in turn fails, the notifications' and the queue's.
    for ([_]usize{ 1, 16 }) |n| {
        var fail: usize = 0;
        while (true) : (fail += 1) {
            for (0..n) |j| {
                var text: [600]u8 = @splat('q');
                _ = std.fmt.bufPrint(&text, "{d}-{d}-{d}", .{ n, fail, j }) catch unreachable;
                r.push(.info, "core", &text);
            }
            // All sent: the queue let go, so the send must allocate.
            const c = &s.server.clients[0].?;
            try testing.expectEqual(c.sent, c.out.items.len);
            c.out.clearAndFree(testing.allocator);
            c.sent = 0;
            var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail });
            s.server.gpa = failing.allocator();
            try s.run();
            s.server.gpa = testing.allocator;
            if (failing.has_induced_failure) {
                try testing.expectEqual(null, try lineWithin(&s, arena, 20));
                try s.run();
            }
            for (0..n) |j| {
                const v = (try lineWithin(&s, arena, 1000)).?.object;
                try testing.expectEqualStrings("log", v.get("method").?.string);
                var want: [32]u8 = undefined;
                try testing.expect(std.mem.startsWith(u8, v.get("params").?.object.get("text").?.string, try std.fmt.bufPrint(&want, "{d}-{d}-{d}q", .{ n, fail, j })));
            }
            _ = arena_state.reset(.retain_capacity);
            if (!failing.has_induced_failure) break;
        }
    }
}

test "#942: a server going leaves another's wake attached to the ring" {
    var buf: [8 << 10]u8 = undefined;
    var ring: Log.Ring = .init(&buf);
    const r = &ring;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b: Setup = .{};
    try b.init();
    defer b.deinit(); // before the ring goes
    b.server.log_ring = r;
    var a: Setup = .{};
    try a.init();
    var a_open = true;
    defer if (a_open) a.deinit();
    a.server.log_ring = r;
    const follow = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logs\",\"params\":{\"follow\":true}}";
    a.send(follow);
    try a.run();
    _ = try a.reply(arena);
    b.send(follow);
    try b.run();
    _ = try b.reply(arena);
    a.deinit();
    a_open = false;
    r.push(.info, "core", "for b");
    try testing.expect(readable(b.server.epoll));
}
