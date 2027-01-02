// SPDX-License-Identifier: MIT

//! Tests of the debug server (`Server.zig`) over a real socket, with the
//! headless window: requests are written before `Ui.run`, which answers
//! them; the replies are read after.

const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const Server = @import("Server.zig");
const Ui = @import("../core/Ui.zig");
const Methods = @import("Methods.zig");
const Headless = @import("../platform/headless/Window.zig");
const png = @import("../render/png.zig");

/// An app with one button-like region at (0, 0, 10, 10) counting clicks.
const App = struct {
    clicks: u32 = 0,
    typed: [64]u8 = undefined,
    typed_len: usize = 0,
    keys: u32 = 0,
    scrolls: u32 = 0,
    /// The modifiers the last scroll came with.
    scroll_mods: @import("../platform/key.zig").Mods = .{},
    /// Always another frame, each different: never idle.
    animate: bool = false,
    tick: u8 = 0,
    /// Draws `noise` over the window: a screenshot the PNG compressor
    /// can't shrink (#381), for tests of big replies.
    noise: []const u32 = &.{},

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
            .scroll => |sc| {
                app.scrolls += 1;
                app.scroll_mods = sc.mods;
            },
            else => {},
        };
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .color = .hex(0xff0000 | @as(u24, app.tick)) } });
        if (app.noise.len == noise_side * noise_side) try f.draw(.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = noise_side, .h = noise_side }, .pixel_width = noise_side, .pixel_height = noise_side, .pixels = app.noise, .filter = .nearest } });
    }
};

const noise_side = 600;

/// Opaque pixels of random colours: `App.noise`.
fn makeNoise() ![]u32 {
    const px = try testing.allocator.alloc(u32, noise_side * noise_side);
    var rng: std.Random.DefaultPrng = .init(381);
    for (px) |*p| p.* = 0xff000000 | @as(u32, rng.random().int(u24));
    return px;
}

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

test "scroll carries modifiers, as key does: Ctrl+wheel reaches the app with Ctrl held; a name it doesn't know is refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try s.run();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"scroll\",\"params\":{\"x\":2,\"y\":2,\"dy\":-30,\"mods\":[\"ctrl\",\"shift\"]}}");
    try s.run();
    try testing.expect((try s.reply(arena)).object.get("result") != null);
    try testing.expectEqual(1, s.app.scrolls);
    try testing.expect(s.app.scroll_mods.ctrl and s.app.scroll_mods.shift and !s.app.scroll_mods.alt);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"scroll\",\"params\":{\"x\":2,\"y\":2,\"dy\":5,\"mods\":[\"hyper\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"scroll\",\"params\":{\"x\":2,\"y\":2,\"dy\":5,\"mods\":\"ctrl\"}}");
    try s.run();
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(1, s.app.scrolls);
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

test "review of #944: about's title is the main window's; the main one closed, none, not another's" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: TwoApp = .{};
    _ = try s.ui.openWindow(.{ .width = 6, .height = 5 });
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"about\"}");
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    const before = (try s.reply(arena)).object.get("result").?.object;
    try testing.expectEqualStrings("Main", before.get("title").?.string);
    try testing.expectEqual(2, before.get("windows").?.integer);

    s.w.inject(.close); // the main window retired, the second still open
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"about\"}");
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    const after = (try s.reply(arena)).object.get("result").?.object;
    try testing.expectEqual(1, after.get("windows").?.integer);
    try testing.expectEqualStrings("", after.get("title").?.string);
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
    s.w = try .open(testing.allocator, 600, 600, 1);
    s.app.noise = try makeNoise(); // a screenshot far bigger than the socket's buffer
    defer testing.allocator.free(s.app.noise);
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
    s.w = try .open(testing.allocator, 600, 600, 1);
    s.app.noise = try makeNoise(); // ~1.4 MB a screenshot, compressed or not
    defer testing.allocator.free(s.app.noise);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"screenshot\"}");
    try s.run();
    for (s.server.clients) |c| try testing.expectEqual(null, c);
}

test "a client done sending, its reply waiting for room, leaves nothing pending: the loop sleeps" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    s.w.close();
    s.w = try .open(testing.allocator, 600, 600, 1);
    s.app.noise = try makeNoise(); // a screenshot far bigger than the socket's buffer
    defer testing.allocator.free(s.app.noise);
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

const action = @import("../core/action.zig");
const Desktop = @import("../platform/portal/Desktop.zig");

/// The `event` notifications waiting, their params, and the `dropped`
/// events counted.
const Heard = struct {
    events: std.ArrayList(std.json.ObjectMap) = .empty,
    dropped: u64 = 0,

    fn of(s: *Setup, arena: std.mem.Allocator) !Heard {
        var h: Heard = .{};
        while (try lineWithin(s, arena, 100)) |v| {
            const method = v.object.get("method") orelse continue; // a reply
            const p = v.object.get("params").?.object;
            if (std.mem.eql(u8, method.string, "dropped")) {
                try testing.expectEqualStrings("events", p.get("stream").?.string);
                h.dropped += @intCast(p.get("count").?.integer);
            } else if (std.mem.eql(u8, method.string, "event")) try h.events.append(arena, p);
        }
        return h;
    }

    fn count(h: *const Heard, kind: []const u8) usize {
        var n: usize = 0;
        for (h.events.items) |e| n += @intFromBool(std.mem.eql(u8, e.get("kind").?.string, kind));
        return n;
    }

    /// The first event of `kind` whose field `name` is `value`.
    fn find(h: *const Heard, kind: []const u8, name: []const u8, value: []const u8) ?usize {
        for (h.events.items, 0..) |e, i| if (std.mem.eql(u8, e.get("kind").?.string, kind)) if (e.get(name)) |v| if (v == .string and std.mem.eql(u8, v.string, value)) return i;
        return null;
    }
};

/// Whether `needle` is anywhere in the server's events ring.
fn inRing(s: *Setup, needle: []const u8) bool {
    return std.mem.indexOf(u8, s.server.event_ring.buf, needle) != null;
}

fn rect(x: f32, y: f32) @import("../render/DrawList.zig").Rect {
    return .{ .x = x, .y = y, .w = 2, .h = 2 };
}

/// A button, a text field and a password field, each focusable; Ctrl+S
/// fires "save".
const FieldsApp = struct {
    /// Focuses the field (0) or the password (1) in the next frame.
    focus: ?u8 = null,
    saved: u32 = 0,
    clicks: u8 = 0,

    const actions = [_]action.Action{.{ .name = "save", .label = "Save", .shortcut = .ctrl(.s) }};

    fn build(app: *FieldsApp, f: *Ui.Frame) !void {
        const ok = f.id(@src(), 0);
        try f.describe(.{ .id = ok, .role = .button, .label = "OK", .bounds = rect(0, 0) });
        if ((try f.interact(ok, rect(0, 0), .{ .click = true, .focus = true })).clicked) app.clicks +%= 1;
        const field = f.id(@src(), 0);
        try f.describe(.{ .id = field, .role = .text_input, .label = "Name", .bounds = rect(2, 0) });
        _ = try f.interact(field, rect(2, 0), .{ .focus = true });
        const pass = f.id(@src(), 0);
        try f.describe(.{ .id = pass, .role = .password_input, .label = "Password", .bounds = rect(0, 2) });
        _ = try f.interact(pass, rect(0, 2), .{ .focus = true });
        if (app.focus) |k| {
            f.focus(if (k == 0) field else pass);
            app.focus = null;
        }
        app.saved += @intCast((try action.dispatch(f, &actions)).len);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0x223300 | @as(u24, app.clicks)) } });
    }
};

fn runFields(s: *Setup, app: *FieldsApp) !void {
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, app, FieldsApp.build);
}

test "#943: events streams input as the frame takes it, then the frame shown; once each" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true}}");
    try runFields(&s, &app);
    const kept = (try s.reply(arena)).object.get("result").?.array.items;
    // The first frames shown are kept: at least one.
    var frames: usize = 0;
    for (kept) |e| frames += @intFromBool(std.mem.eql(u8, e.object.get("kind").?.string, "frame"));
    try testing.expect(frames > 0);
    _ = try Heard.of(&s, arena);
    // Two events in one frame (a click: motion, press, release), the
    // frame built again without them: each told once, before its frame.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"click\",\"params\":{\"x\":1,\"y\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"scroll\",\"params\":{\"x\":1,\"y\":1,\"dy\":10}}");
    try runFields(&s, &app);
    try runFields(&s, &app); // what the last turn noted
    const h = try Heard.of(&s, arena);
    try testing.expectEqual(1, app.clicks);
    const press = h.find("pointer", "type", "pointer_button").?;
    try testing.expect(h.events.items[press].get("pressed").?.bool);
    try testing.expectEqual(1, h.events.items[press].get("x").?.integer);
    var buttons: usize = 0;
    for (h.events.items) |e| if (e.get("type")) |t| {
        buttons += @intFromBool(std.mem.eql(u8, t.string, "pointer_button"));
    };
    try testing.expectEqual(2, buttons);
    try testing.expectEqual(1, h.count("scroll"));
    // The frame that showed the click, after it.
    const frame = for (h.events.items, 0..) |e, i| {
        if (i > press and std.mem.eql(u8, e.get("kind").?.string, "frame")) break i;
    } else return error.NoFrame;
    const fr = h.events.items[frame];
    try testing.expectEqual(0, fr.get("window").?.integer);
    try testing.expect(fr.get("build_ns").?.integer >= 0 and fr.get("damage_px").?.integer > 0);
    // Seqs go up, times are ms since 1970.
    var last: i64 = -1;
    for (h.events.items) |e| {
        try testing.expect(e.get("seq").?.integer > last);
        last = e.get("seq").?.integer;
        try testing.expect(e.get("time").?.integer > 1_600_000_000_000);
    }
}

test "#1142: frames lists frames alone with why each was built; kinds refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"click\",\"params\":{\"x\":1,\"y\":1}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    _ = try s.reply(arena);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"frames\",\"params\":{}}");
    try s.run();
    const kept = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expect(kept.len >= 2);
    var first = false;
    var input = false;
    for (kept) |e| {
        try testing.expectEqualStrings("frame", e.object.get("kind").?.string);
        try testing.expect(e.object.get("slowest") != null);
        for (e.object.get("reasons").?.array.items) |r| {
            first = first or std.mem.eql(u8, r.string, "first");
            input = input or std.mem.eql(u8, r.string, "input");
        }
    }
    try testing.expect(first and input);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"frames\",\"params\":{\"kinds\":[\"key\"]}}");
    try s.run();
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
}

test "#1143: counts turn on, reset and off; overlay set; bad params refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"counts\",\"params\":{\"on\":true}}");
    try runFields(&s, &app);
    const on = (try s.reply(arena)).object.get("result").?.object;
    try testing.expect(on.get("on").?.bool);
    try testing.expect(on.get("nodes").? == .array);
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"counts\",\"params\":{\"reset\":true}}");
    try runFields(&s, &app);
    try testing.expectEqual(0, (try s.reply(arena)).object.get("result").?.object.get("frames").?.integer);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"counts\",\"params\":{\"on\":false}}");
    try runFields(&s, &app);
    try testing.expect(!(try s.reply(arena)).object.get("result").?.object.get("on").?.bool);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"overlay\",\"params\":{\"damage\":true}}");
    try runFields(&s, &app);
    const o = (try s.reply(arena)).object.get("result").?.object;
    try testing.expect(o.get("damage").?.bool and !o.get("widgets").?.bool);
    for ([_][]const u8{ "counts\",\"params\":{\"on\":1}", "overlay\",\"params\":{\"widgets\":\"yes\"}" }, 10..) |m, i| {
        var line: [256]u8 = undefined;
        s.send(try std.fmt.bufPrint(&line, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}}}", .{ i, m }));
    }
    try runFields(&s, &app);
    for (0..2) |_| try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
}

test "#1143 #1144: read-only refuses counting, the overlay and a profile's start; reading them still answers" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    s.ui.debug_read_only = true;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"counts\",\"params\":{\"on\":true}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"overlay\",\"params\":{\"widgets\":true}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"profile\",\"params\":{\"action\":\"start\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"counts\",\"params\":{}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"overlay\",\"params\":{}}");
    try runFields(&s, &app);
    for (0..3) |_| try testing.expectEqualStrings(Server.read_only_message, (try s.reply(arena)).object.get("error").?.object.get("message").?.string);
    try testing.expect(!(try s.reply(arena)).object.get("result").?.object.get("on").?.bool);
    try testing.expect(!(try s.reply(arena)).object.get("result").?.object.get("widgets").?.bool);
    try testing.expect(!s.ui.counts.on and !s.ui.overlay.damage and !s.ui.overlay.widgets and s.ui.overlay.connected == .read_only and !s.ui.profile.on);
    // A profile a writable client started isn't stopped by a read-only one.
    s.ui.profile.start(0);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"profile\",\"params\":{\"action\":\"stop\"}}");
    try runFields(&s, &app);
    try testing.expectEqualStrings(Server.read_only_message, (try s.reply(arena)).object.get("error").?.object.get("message").?.string);
    try testing.expect(s.ui.profile.on);
}

test "#1144: a profile over a few frames: a Chrome trace of frames and phases, a summary" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"profile\",\"params\":{\"action\":\"start\"}}");
    try runFields(&s, &app);
    _ = try s.reply(arena);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"click\",\"params\":{\"x\":1,\"y\":1}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    _ = try s.reply(arena);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"profile\",\"params\":{\"action\":\"stop\",\"budget_ms\":1000}}");
    try runFields(&s, &app);
    const r = (try s.reply(arena)).object.get("result").?.object;
    const summary = r.get("summary").?.object;
    try testing.expect(summary.get("frames").?.integer >= 1);
    try testing.expectEqual(0, summary.get("over_budget").?.integer);
    var phases: usize = 0;
    for (r.get("trace").?.object.get("traceEvents").?.array.items) |e| {
        if (e.object.get("cat")) |c| phases += @intFromBool(std.mem.eql(u8, c.string, "phase"));
    }
    try testing.expect(phases >= 3);
    for ([_][]const u8{ "{}", "{\"action\":\"go\"}", "{\"action\":\"stop\",\"budget_ms\":0}" }, 10..) |p, i| {
        var line: [256]u8 = undefined;
        s.send(try std.fmt.bufPrint(&line, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"profile\",\"params\":{s}}}", .{ i, p }));
    }
    try runFields(&s, &app);
    for (0..3) |_| try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
}

test "#1145: perf answers the audit of the frames kept; a bad budget refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    // Frames known to be slow: 50 ms each to build, over a 1 ms budget.
    for (0..12) |_| s.ui.frame_times.add(.{ .build_ns = 50 * std.time.ns_per_ms, .render_ns = 0, .present_ns = 0 });
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"perf\",\"params\":{\"budget_ms\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"perf\",\"params\":{\"budget_ms\":0}}");
    try runFields(&s, &app);
    const items = (try s.reply(arena)).object.get("result").?.object.get("items").?.array.items;
    var slow = false;
    for (items) |d| {
        const code = d.object.get("code").?.string;
        try testing.expect(std.mem.startsWith(u8, code, "ZUI-4"));
        slow = slow or std.mem.eql(u8, code, "ZUI-4001");
    }
    try testing.expect(slow);
    try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
}

test "#1146: inspect picks the region and semantic node at a point, read-only too (pick mode not); bad points refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    s.ui.debug_read_only = true;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"inspect\",\"params\":{\"on\":true}}");
    try runFields(&s, &app);
    try testing.expectEqualStrings(Server.read_only_message, (try s.reply(arena)).object.get("error").?.object.get("message").?.string);
    try testing.expect(!s.ui.inspector.on);
    s.ui.debug_read_only = false;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"inspect\",\"params\":{\"on\":true}}");
    try runFields(&s, &app);
    try testing.expect((try s.reply(arena)).object.get("result").?.object.get("on").?.bool);
    try runFields(&s, &app);
    s.ui.debug_read_only = true;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"inspect\",\"params\":{\"x\":1,\"y\":1}}");
    try runFields(&s, &app);
    const r = (try s.reply(arena)).object.get("result").?.object;
    try testing.expect(r.get("region").? == .object);
    try testing.expect(r.get("state").? == .object);
    for ([_][]const u8{ "{\"x\":1}", "{\"x\":\"a\",\"y\":1}", "{\"on\":2}" }, 10..) |p, i| {
        var line: [256]u8 = undefined;
        s.send(try std.fmt.bufPrint(&line, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"inspect\",\"params\":{s}}}", .{ i, p }));
    }
    try runFields(&s, &app);
    for (0..3) |_| try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
}

test "#943: text typed only for a client asking for it, never in a backlog; nothing routed to a password field" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true}}");
    app.focus = 0;
    try runFields(&s, &app);
    _ = try s.reply(arena);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"type\",\"params\":{\"text\":\"abc\"}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    var h = try Heard.of(&s, arena);
    // Focus came to the field; what was typed there isn't told.
    const focus = h.events.items[h.find("focus", "label", "Name").?];
    try testing.expectEqualStrings("text_input", focus.get("role").?.string);
    try testing.expectEqual(0, h.count("text"));
    try testing.expect(!inRing(&s, "abc"));
    // Asked for: told as it comes, not before.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"events\",\"params\":{\"follow\":true,\"kinds\":[\"text\",\"key\",\"focus\",\"action\"]}}");
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"type\",\"params\":{\"text\":\"xyz\"}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    h = try Heard.of(&s, arena);
    try testing.expectEqualStrings("xyz", h.events.items[h.find("text", "type", "text").?].get("text").?.string);
    // Tab to the password field: the focus told, then nothing typed
    // there, nor its keys (Ctrl+S's action still is: no secret).
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"key\",\"params\":{\"key\":\"tab\"}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    h = try Heard.of(&s, arena);
    try testing.expectEqualStrings("password_input", h.events.items[h.find("focus", "label", "Password").?].get("role").?.string);
    const keys_before = h.count("key");
    try testing.expect(keys_before > 0); // the Tab, to the field
    s.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"type\",\"params\":{\"text\":\"hunter2\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"key\",\"params\":{\"key\":\"s\",\"mods\":[\"ctrl\"]}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    h = try Heard.of(&s, arena);
    try testing.expectEqual(0, h.count("text"));
    try testing.expectEqual(0, h.count("key"));
    try testing.expect(h.find("action", "name", "save") != null);
    try testing.expectEqual(1, app.saved);
    try testing.expect(!inRing(&s, "hunter2"));
    // A backlog never holds text, even asked for.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"events\",\"params\":{\"kinds\":[\"text\"]}}");
    try runFields(&s, &app);
    var r = try s.reply(arena);
    while (r.object.get("id") == null) r = try s.reply(arena);
    try testing.expectEqual(0, r.object.get("result").?.array.items.len);
}

test "#943: keys that type are text: kept only for a client asking for text, never in a backlog nor to a password field" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{};
    try runFields(&s, &app);
    // Every kind but text (the default), the field focused.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true}}");
    app.focus = 0;
    try runFields(&s, &app);
    _ = try s.reply(arena);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"key\",\"params\":{\"key\":\"q\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"key\",\"params\":{\"key\":\"w\",\"mods\":[\"shift\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"key\",\"params\":{\"key\":\"7\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"key\",\"params\":{\"key\":\"space\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"key\",\"params\":{\"key\":\"s\",\"mods\":[\"ctrl\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"key\",\"params\":{\"key\":\"enter\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"key\",\"params\":{\"key\":\"left\"}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    var h = try Heard.of(&s, arena);
    for ([_][]const u8{ "q", "w", "7", "space" }) |typed| {
        try testing.expect(h.find("key", "key", typed) == null);
        try testing.expect(h.find("text", "key", typed) == null);
        try testing.expect(!inRing(&s, try std.fmt.allocPrint(arena, "\"key\":\"{s}\"", .{typed})));
    }
    for ([_][]const u8{ "s", "enter", "left" }) |kept| try testing.expect(h.find("key", "key", kept) != null);
    try testing.expectEqual(1, app.saved);
    // A follower of text: the letter streamed as text, as it comes.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"events\",\"params\":{\"follow\":true,\"kinds\":[\"text\",\"key\",\"focus\"]}}");
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"key\",\"params\":{\"key\":\"j\"}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    h = try Heard.of(&s, arena);
    try testing.expect(h.find("text", "key", "j") != null);
    try testing.expect(h.find("key", "key", "j") == null);
    // A letter key to the password field, text followed: never kept.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"key\",\"params\":{\"key\":\"tab\"}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    h = try Heard.of(&s, arena);
    try testing.expect(h.find("focus", "label", "Password") != null);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"key\",\"params\":{\"key\":\"x\"}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    h = try Heard.of(&s, arena);
    try testing.expect(h.find("text", "key", "x") == null);
    try testing.expect(h.find("key", "key", "x") == null);
    try testing.expect(!inRing(&s, "\"key\":\"x\""));
    // Never in a later backlog, asked for or not.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"events\",\"params\":{\"kinds\":[\"text\",\"key\"]}}");
    try runFields(&s, &app);
    var r = try s.reply(arena);
    while (r.object.get("id") == null) r = try s.reply(arena);
    var keys_kept: usize = 0;
    for (r.object.get("result").?.array.items) |e| {
        try testing.expect(!std.mem.eql(u8, e.object.get("kind").?.string, "text"));
        if (e.object.get("key")) |k| {
            try testing.expect(!std.mem.eql(u8, k.string, "j"));
            keys_kept += 1;
        }
    }
    try testing.expect(keys_kept > 0); // Ctrl+S, Enter, Left
}

test "#943: windows opening and closing are told; a window filter keeps to one" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: TwoApp = .{};
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true,\"kinds\":[\"window\",\"frame\"]}}");
    const other = try s.ui.openWindow(.{ .title = "Second", .width = 6, .height = 5 });
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    // Opened before the request was read: in its backlog.
    const kept = (try s.reply(arena)).object.get("result").?.array.items;
    const opened = for (kept) |e| {
        if (std.mem.eql(u8, e.object.get("kind").?.string, "window")) break e.object;
    } else return error.NoOpen;
    try testing.expectEqual(1, opened.get("window").?.integer);
    try testing.expectEqualStrings("Second", opened.get("title").?.string);
    try testing.expect(opened.get("open").?.bool);
    var h = try Heard.of(&s, arena);
    try testing.expect(h.count("frame") >= 2); // both windows'
    var windows: [2]bool = .{ false, false };
    for (h.events.items) |e| windows[@intCast(e.get("window").?.integer)] = true;
    try testing.expect(windows[0] and windows[1]);
    // Window 1 only.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"events\",\"params\":{\"follow\":true,\"window\":1}}");
    s.ui.windows.close(other);
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, TwoApp.build);
    h = try Heard.of(&s, arena); // the backlog reply passed over
    var closes: usize = 0;
    for (h.events.items) |e| {
        try testing.expectEqual(1, e.get("window").?.integer);
        if (std.mem.eql(u8, e.get("kind").?.string, "window")) {
            try testing.expect(!e.get("open").?.bool);
            closes += 1;
        }
    }
    try testing.expectEqual(1, closes);
}

test "#943: portal answers are told by what and outcome, never what came with them" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    defer _ = linux.close(sp[1]);
    s.ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    const d = &s.ui.desktop.?;
    try d.opened.append(testing.allocator, .{ .id = 1, .result = .cancelled });
    try d.keyring.answers.append(testing.allocator, .{ .id = 2, .op = .look_up, .result = try testing.allocator.dupe(u8, "hunter2") });
    try d.keyring.answers.append(testing.allocator, .{ .id = 3, .op = .store, .result = error.Locked });
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true,\"kinds\":[\"portal\"]}}");
    try s.run();
    try s.run();
    _ = try s.reply(arena);
    const h = try Heard.of(&s, arena);
    try testing.expectEqualStrings("cancelled", h.events.items[h.find("portal", "what", "open").?].get("outcome").?.string);
    try testing.expectEqualStrings("ok", h.events.items[h.find("portal", "what", "secret_look_up").?].get("outcome").?.string);
    try testing.expectEqualStrings("Locked", h.events.items[h.find("portal", "what", "secret_store").?].get("outcome").?.string);
    try testing.expect(!inRing(&s, "hunter2"));
}

test "#943: a ring too small for a slow client: those it missed counted, the newest kept" {
    var buf: [4 << 10]u8 = undefined;
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    s.server.event_ring = .init(&buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true,\"kinds\":[\"action\"]}}");
    try s.run();
    _ = try s.reply(arena);
    for (0..1000) |i| {
        var name: [16]u8 = undefined;
        s.server.note(.{ .action = .{ .window = 0, .name = std.fmt.bufPrint(&name, "a{d}", .{i}) catch unreachable } });
    }
    try s.run();
    const h = try Heard.of(&s, arena);
    try testing.expect(h.dropped > 0);
    try testing.expectEqualStrings("a999", h.events.items[h.events.items.len - 1].get("name").?.string);
    // Every record the ring let go counts, the other kinds' too.
    try testing.expect(h.dropped + h.events.items.len >= 1000);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"events\",\"params\":{\"kinds\":[\"action\"],\"last\":5}}");
    try s.run();
    var r = try s.reply(arena);
    while (r.object.get("id") == null) r = try s.reply(arena);
    const last = r.object.get("result").?.array.items;
    try testing.expectEqual(5, last.len);
    try testing.expectEqualStrings("a995", last[0].object.get("name").?.string);
}

test "#943: events params are checked" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad = [_][]const u8{
        "{\"kinds\":\"key\"}",
        "{\"kinds\":[\"keys\"]}",
        "{\"kinds\":[1]}",
        "{\"window\":-1}",
        "{\"window\":\"one\"}",
        "{\"window\":4294967296}",
        "{\"last\":-1}",
        "{\"last\":10001}",
        "{\"follow\":\"yes\"}",
    };
    for (bad, 0..) |p, i| {
        var line: [256]u8 = undefined;
        s.send(try std.fmt.bufPrint(&line, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"events\",\"params\":{s}}}", .{ i, p }));
    }
    try s.run();
    for (bad) |_| try testing.expectEqual(-32602, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(0, s.server.event_ring.followers);
    // Every kind there is, text too, is taken.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"events\",\"params\":{\"kinds\":[\"pointer\",\"scroll\",\"key\",\"text\",\"touch\",\"pen\",\"gesture\",\"resize\",\"close\",\"drag\",\"paste\",\"frame\",\"focus\",\"window\",\"action\",\"message\",\"portal\"]}}");
    try s.run();
    try testing.expect((try s.reply(arena)).object.get("result").? == .array);
}

test "#943: a follower's events out of memory stay for the next turn" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true,\"kinds\":[\"action\"]}}");
    try s.run();
    _ = try s.reply(arena);
    var fail: usize = 0;
    while (true) : (fail += 1) {
        s.server.note(.{ .action = .{ .window = 0, .name = "kept" } });
        const c = &s.server.clients[0].?;
        c.out.clearAndFree(testing.allocator);
        c.sent = 0;
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail });
        s.server.gpa = failing.allocator();
        try s.run();
        s.server.gpa = testing.allocator;
        if (failing.has_induced_failure) try s.run();
        const h = try Heard.of(&s, arena);
        try testing.expectEqual(1, h.events.items.len);
        _ = arena_state.reset(.retain_capacity);
        if (!failing.has_induced_failure) break;
    }
}

test "#943: a frame's actions follow its input; events waiting for a follower keep the loop awake" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: FieldsApp = .{ .focus = 0 };
    try runFields(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true,\"kinds\":[\"key\",\"action\"]}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"key\",\"params\":{\"key\":\"s\",\"mods\":[\"ctrl\"]}}");
    try runFields(&s, &app);
    try runFields(&s, &app);
    const h = try Heard.of(&s, arena);
    const press = for (h.events.items, 0..) |e, i| {
        if (std.mem.eql(u8, e.get("kind").?.string, "key") and e.get("pressed").?.bool) break i;
    } else return error.NoKey;
    try testing.expect(h.find("action", "name", "save").? > press);
    // Noted after the last poll: the loop polls again before it sleeps.
    _ = try s.server.poll(&s.w, &.{}, true, 0); // what the run's end noted
    try testing.expect(!s.server.pending(&s.w, 0));
    s.server.note(.{ .action = .{ .window = 0, .name = "late" } });
    try testing.expect(s.server.pending(&s.w, 0));
}

const discover = @import("discover.zig");
const build_options = @import("build_options");

/// The next reply line on `fd`, parsed (in `arena`).
fn replyOn(fd: linux.fd_t, arena: std.mem.Allocator) !std.json.Value {
    var line: std.ArrayList(u8) = .empty;
    while (true) {
        var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&pfd, 1, 1000) == 0) return error.NoReply;
        var c: [1]u8 = undefined;
        if (linux.read(fd, &c, 1) != 1) return error.NoReply;
        if (c[0] == '\n') break;
        try line.append(arena, c[0]);
    }
    return std.json.parseFromSliceLeaky(std.json.Value, arena, line.items, .{});
}

fn sendOn(fd: linux.fd_t, line: []const u8) void {
    _ = linux.write(fd, line.ptr, line.len);
    _ = linux.write(fd, "\n", 1);
}

test "#944: wanted: ZUI_DEBUG set, not empty or 0, and the mode lets it; auto only in Debug builds" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    for ([_]Server.Mode{ .auto, .allow, .never }) |m| for ([_]bool{ false, true }) |dbg| try testing.expect(!Server.wanted(m, dbg, &env));
    for ([_][]const u8{ "", "0" }) |v| {
        try env.put("ZUI_DEBUG", v);
        try testing.expect(!Server.wanted(.allow, true, &env));
    }
    for ([_][]const u8{ "1", "yes" }) |v| {
        try env.put("ZUI_DEBUG", v);
        try testing.expect(Server.wanted(.auto, true, &env));
        try testing.expect(Server.wanted(.auto, false, &env)); // #1148: a release build: read-only (`startsReadOnly`)
        try testing.expect(Server.wanted(.allow, false, &env));
        try testing.expect(!Server.wanted(.never, true, &env));
    }
}

test "#944: listenRuntime listens at <runtime>/zui/<app id>-<pid>.sock, 0600 in a 0700 dir; about tells who; gone after" {
    var rt: discover.TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", rt.path);
    var server = (try Server.listenRuntime(testing.allocator, &env, "org.example.Debug")).?;
    var want_buf: [discover.max_path]u8 = undefined;
    const want = try discover.socketPath(&want_buf, rt.path, "org.example.Debug", linux.getpid());
    try testing.expectEqualStrings(want, server.path);
    var st: linux.Statx = undefined;
    try testing.expectEqual(0, linux.statx(linux.AT.FDCWD, want, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true }, &st));
    try testing.expectEqual(0o600, st.mode & 0o777);
    var found: [discover.max_found]discover.Found = undefined;
    try testing.expectEqual(1, discover.list(rt.path, &found));
    try testing.expectEqualStrings("org.example.Debug", found[0].appId());

    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.debug = &server;
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    const client = try connect(want);
    defer _ = linux.close(client);
    sendOn(client, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"about\"}");
    var app: App = .{};
    w.advance(100);
    try ui.run(testing.io, &w, &app, App.build);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const about = (try replyOn(client, arena_state.allocator())).object.get("result").?.object;
    try testing.expectEqualStrings("org.example.Debug", about.get("app_id").?.string);
    try testing.expectEqual(linux.getpid(), about.get("pid").?.integer);
    try testing.expectEqualStrings(build_options.version, about.get("version").?.string);
    try testing.expectEqual(1, about.get("windows").?.integer);
    try testing.expect(about.get("title").? == .string);

    server.deinit();
    try testing.expect(linux.errno(linux.statx(linux.AT.FDCWD, want, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true }, &st)) == .NOENT);
    ui.debug = null;
}

test "#944: no runtime dir, no socket (never /tmp); a zui dir open to others refused" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(null, try Server.listenRuntime(testing.allocator, &env, "org.example.Debug"));
    try env.put("XDG_RUNTIME_DIR", "relative/dir");
    try testing.expectEqual(null, try Server.listenRuntime(testing.allocator, &env, "org.example.Debug"));
    var rt: discover.TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    try env.put("XDG_RUNTIME_DIR", rt.path);
    var b: [discover.max_path]u8 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, try rt.sub(&b, "zui"), 0o755)));
    _ = linux.fchmodat(linux.AT.FDCWD, try rt.sub(&b, "zui"), 0o755); // past the umask
    try testing.expectError(error.AccessDenied, Server.listenRuntime(testing.allocator, &env, "org.example.Debug"));
}

/// A `Ui.run` on a headless window whose environment is `env`.
fn runWith(ui: *Ui, env: *const std.process.Environ.Map) !void {
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    w.zone_env = env;
    var app: App = .{};
    w.advance(100);
    try ui.run(testing.io, &w, &app, App.build);
}

test "#944: ZUI_DEBUG=1 starts a server in Ui.run where tools find it, once; deinit removes it" {
    if (@import("builtin").mode != .debug) return error.SkipZigTest; // `auto`: Debug builds only
    var rt: discover.TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", rt.path);
    try env.put("ZUI_DEBUG", "1");
    var found: [discover.max_found]discover.Found = undefined;
    {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        ui.app_id = "org.example.Auto";
        try runWith(&ui, &env);
        try testing.expect(ui.debug != null and ui.debug == ui.debug_owned);
        try testing.expectEqual(1, discover.list(rt.path, &found));
        try testing.expectEqualStrings("org.example.Auto", found[0].appId());
        try testing.expectEqual(linux.getpid(), found[0].pid);
        const first = ui.debug;
        try runWith(&ui, &env); // a second run: the same one
        try testing.expectEqual(first, ui.debug);
        try testing.expectEqual(1, discover.list(rt.path, &found));
        // It answers.
        const client = try connect(found[0].path());
        defer _ = linux.close(client);
        sendOn(client, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"about\"}");
        try runWith(&ui, &env);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        try testing.expectEqualStrings("org.example.Auto", (try replyOn(client, arena_state.allocator())).object.get("result").?.object.get("app_id").?.string);
    }
    try testing.expectEqual(0, discover.list(rt.path, &found));
}

test "#944: no server for ZUI_DEBUG unset, empty or 0, without a runtime dir, or when the app has its own" {
    var rt: discover.TestRuntime = .{};
    try rt.init();
    defer rt.deinit();
    var found: [discover.max_found]discover.Found = undefined;
    for ([_]?[]const u8{ null, "", "0" }) |v| {
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_RUNTIME_DIR", rt.path);
        if (v) |x| try env.put("ZUI_DEBUG", x);
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        try runWith(&ui, &env);
        try testing.expectEqual(null, ui.debug);
    }
    {
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("ZUI_DEBUG", "1");
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        try runWith(&ui, &env);
        try testing.expectEqual(null, ui.debug);
    }
    {
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_RUNTIME_DIR", rt.path);
        try env.put("ZUI_DEBUG", "1");
        var s: Setup = .{};
        try s.init();
        defer s.deinit();
        s.w.zone_env = &env;
        s.ui.app_id = "org.example.Own";
        try s.run();
        try testing.expectEqual(&s.server, s.ui.debug.?);
        try testing.expectEqual(null, s.ui.debug_owned);
        try testing.expectEqualStrings("org.example.Own", s.server.appId()); // told for `about`
    }
    try testing.expectEqual(0, discover.list(rt.path, &found));
}

test "#944: singleInstance keeps a copy of the app id when none was set" {
    var env: std.process.Environ.Map = .init(testing.allocator); // no bus: `first`
    defer env.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var id_buf = "org.example.One".*;
    _ = try ui.singleInstance(&env, &id_buf, &.{});
    id_buf[0] = 'X';
    try testing.expectEqualStrings("org.example.One", ui.app_id);
    _ = try ui.singleInstance(&env, "org.example.Two", &.{});
    try testing.expectEqualStrings("org.example.One", ui.app_id); // set: kept
}

/// An app with a console (#946): values, and actions it dispatches.
const ConsoleApp = struct {
    zoom: i64 = 1,
    /// `zoom` as the last frame saw it.
    seen: i64 = 0,
    ratio: f64 = 0.5,
    title: []const u8 = "Untitled",
    on: bool = false,
    frames: i64 = 0,
    /// The actions heard, in order, by first letter.
    heard: [32]u8 = undefined,
    heard_len: usize = 0,
    export_on: bool = false,

    fn getZoom(a: *ConsoleApp) i64 {
        return a.zoom;
    }
    fn setZoom(a: *ConsoleApp, x: i64) error{TooBig}!void {
        if (x > 8) return error.TooBig;
        a.zoom = x;
    }
    fn getRatio(a: *ConsoleApp) f64 {
        return a.ratio;
    }
    fn setRatio(a: *ConsoleApp, x: f64) !void {
        a.ratio = x;
    }
    fn getTitle(a: *ConsoleApp) []const u8 {
        return a.title;
    }
    fn setTitle(a: *ConsoleApp, x: []const u8) !void {
        a.title = if (std.mem.eql(u8, x, "Notes")) "Notes" else "Other";
    }
    fn getOn(a: *ConsoleApp) bool {
        return a.on;
    }
    fn setOn(a: *ConsoleApp, x: bool) !void {
        a.on = x;
    }
    fn getFrames(a: *ConsoleApp) i64 {
        return a.frames;
    }

    fn register(a: *ConsoleApp, ui: *Ui) !void {
        try ui.values.add("zoom", a, getZoom, setZoom);
        try ui.values.add("ratio", a, getRatio, setRatio);
        try ui.values.add("title", a, getTitle, setTitle);
        try ui.values.add("on", a, getOn, setOn);
        try ui.values.add("frames", a, getFrames, null);
    }

    fn build(app: *ConsoleApp, f: *Ui.Frame) !void {
        app.seen = app.zoom;
        app.frames += 1;
        const acts = [_]action.Action{
            .{ .name = "save", .label = "Save", .shortcut = .{ .key = .s, .mods = .{ .ctrl = true, .shift = true } } },
            .{ .name = "open", .label = "Open…" },
            .{ .name = "export", .label = "Export", .enabled = app.export_on },
            .{ .name = "grid", .label = "Grid", .checked = true },
        };
        for (try action.dispatch(f, &acts)) |k| {
            app.heard[app.heard_len] = acts[k].name[0];
            app.heard_len += 1;
        }
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0x101010 | @as(u24, @intCast(app.zoom & 0xf))) } });
    }

    fn heardText(app: *const ConsoleApp) []const u8 {
        return app.heard[0..app.heard_len];
    }
};

fn runConsole(s: *Setup, app: *ConsoleApp) !void {
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, app, ConsoleApp.build);
}

fn errorOf(r: std.json.Value) []const u8 {
    return r.object.get("error").?.object.get("message").?.string;
}

test "#946: values lists the app's values; get reads one, set is seen by the next frame" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: ConsoleApp = .{};
    try app.register(&s.ui);
    try runConsole(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"values\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"get\",\"params\":{\"name\":\"title\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"set\",\"params\":{\"name\":\"zoom\",\"value\":4}}");
    try runConsole(&s, &app);
    const list = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(5, list.len);
    try testing.expectEqualStrings("zoom", list[0].object.get("name").?.string);
    try testing.expectEqualStrings("int", list[0].object.get("kind").?.string);
    try testing.expectEqual(1, list[0].object.get("value").?.integer);
    try testing.expect(list[0].object.get("writable").?.bool);
    try testing.expectEqualStrings("float", list[1].object.get("kind").?.string);
    try testing.expectEqualStrings("text", list[2].object.get("kind").?.string);
    try testing.expectEqualStrings("bool", list[3].object.get("kind").?.string);
    try testing.expect(!list[4].object.get("writable").?.bool);
    const got = (try s.reply(arena)).object.get("result").?.object;
    try testing.expectEqualStrings("Untitled", got.get("value").?.string);
    try testing.expect(got.get("cut") == null);
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    try testing.expectEqual(4, app.seen); // the frame after the set saw it
}

test "#946: set checks the kind and the value; the setter decides; unknown and read-only refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: ConsoleApp = .{};
    try app.register(&s.ui);
    try runConsole(&s, &app);
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"set\",\"params\":{\"name\":\"title\",\"value\":\"");
    try long.appendNTimes(arena, 'x', 4097);
    try long.appendSlice(arena, "\"}}");
    const lines = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"set\",\"params\":{\"name\":\"zoom\",\"value\":\"4\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"set\",\"params\":{\"name\":\"zoom\",\"value\":1.5}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"set\",\"params\":{\"name\":\"zoom\",\"value\":99999999999999999999}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"set\",\"params\":{\"name\":\"ratio\",\"value\":1e400}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"set\",\"params\":{\"name\":\"frames\",\"value\":1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"set\",\"params\":{\"name\":\"nope\",\"value\":1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"set\",\"params\":{\"name\":\"zoom\",\"value\":9}}",
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"get\",\"params\":{\"name\":\"nope\"}}",
        long.items,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"set\",\"params\":{\"name\":\"zoom\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"set\",\"params\":{\"name\":\"on\",\"value\":1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"set\",\"params\":{\"name\":\"ratio\",\"value\":2}}",
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"set\",\"params\":{\"name\":\"title\",\"value\":\"Notes\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"set\",\"params\":{\"name\":\"on\",\"value\":true}}",
    };
    for (lines) |l| s.send(l);
    try runConsole(&s, &app);
    const want = [_][]const u8{ "wrong type", "wrong type", "invalid value", "invalid value", "read-only", "unknown value", "TooBig", "unknown value", "invalid value", "invalid params", "wrong type" };
    for (want) |w| try testing.expectEqualStrings(w, errorOf(try s.reply(arena)));
    for (0..3) |_| try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    try testing.expectEqual(1, app.zoom);
    try testing.expectEqual(2, app.ratio); // an integer is a float's value
    try testing.expectEqualStrings("Notes", app.title);
    try testing.expect(app.on);
}

test "#946: a getter's text past max_text is cut on a character and said so; bad bytes U+FFFD" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: ConsoleApp = .{};
    var long: [5000]u8 = @splat('a');
    @memcpy(long[4094..][0..3], "\u{20ac}"); // across the cut
    long[10] = 0xff;
    app.title = &long;
    try app.register(&s.ui);
    try runConsole(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"get\",\"params\":{\"name\":\"title\"}}");
    try runConsole(&s, &app);
    const got = (try s.reply(arena)).object.get("result").?.object;
    const v = got.get("value").?.string;
    try testing.expect(got.get("cut").?.bool);
    try testing.expect(v.len <= 4096);
    try testing.expect(std.unicode.utf8ValidateSlice(v));
    try testing.expectEqualStrings("\u{fffd}", v[10..13]);
}

test "#946: actions lists the last frame's; fire runs one the next frame, disabled and unknown refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: ConsoleApp = .{};
    try runConsole(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"actions\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"fire\",\"params\":{\"name\":\"export\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"fire\",\"params\":{\"name\":\"rm\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"fire\",\"params\":{\"name\":\"open\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"fire\",\"params\":{\"name\":\"grid\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"fire\",\"params\":{\"name\":\"open\",\"window\":3}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"fire\"}");
    try runConsole(&s, &app);
    const list = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(4, list.len);
    const save = list[0].object;
    try testing.expectEqualStrings("save", save.get("name").?.string);
    try testing.expectEqualStrings("Save", save.get("label").?.string);
    try testing.expectEqualStrings("Ctrl+Shift+S", save.get("shortcut").?.string);
    try testing.expect(save.get("enabled").?.bool);
    try testing.expect(save.get("checked").? == .null);
    try testing.expect(list[1].object.get("shortcut").? == .null);
    try testing.expectEqualStrings("Open…", list[1].object.get("label").?.string);
    try testing.expect(!list[2].object.get("enabled").?.bool);
    try testing.expect(list[3].object.get("checked").?.bool);
    try testing.expectEqualStrings("action disabled", errorOf(try s.reply(arena)));
    try testing.expectEqualStrings("unknown action", errorOf(try s.reply(arena)));
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    try testing.expectEqualStrings("invalid params", errorOf(try s.reply(arena))); // no window 3
    try testing.expectEqualStrings("invalid params", errorOf(try s.reply(arena)));
    try testing.expectEqualStrings("og", app.heardText()); // once each, in order
    try runConsole(&s, &app);
    try testing.expectEqualStrings("og", app.heardText());
    // Enabled now: the list follows the frames.
    app.export_on = true;
    try runConsole(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"fire\",\"params\":{\"name\":\"export\"}}");
    try runConsole(&s, &app);
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    try testing.expectEqualStrings("oge", app.heardText());
}

test "#946: a shortcut pressed and an action fired in one frame: the key's first; fires past max_fired refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: ConsoleApp = .{};
    try runConsole(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fire\",\"params\":{\"name\":\"open\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"key\",\"params\":{\"key\":\"s\",\"mods\":[\"ctrl\",\"shift\"]}}");
    try runConsole(&s, &app);
    try testing.expectEqualStrings("so", app.heardText());
    _ = try s.reply(arena);
    _ = try s.reply(arena);
    // Many at once: the first max_fired wait, the rest are refused.
    for (0..Server.max_fired + 1) |_| s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"fire\",\"params\":{\"name\":\"grid\"}}");
    try runConsole(&s, &app);
    for (0..Server.max_fired) |_| try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    try testing.expectEqualStrings("too many fired", errorOf(try s.reply(arena)));
    try testing.expectEqual(2 + Server.max_fired, app.heard_len);
}

test "#946: the console reaches nothing else: unknown methods stay unknown" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: ConsoleApp = .{};
    try runConsole(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"peek\",\"params\":{\"address\":0}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eval\",\"params\":{\"code\":\"1\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"values\"}");
    try runConsole(&s, &app);
    try testing.expectEqual(-32601, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(-32601, (try s.reply(arena)).object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(0, (try s.reply(arena)).object.get("result").?.array.items.len); // none registered
}

/// An app whose label shows how often "inc" was heard, drawn before the
/// actions are dispatched (review of #946).
const CountApp = struct {
    count: u32 = 0,
    /// Per window: how often each heard "inc".
    per: [2]u32 = .{ 0, 0 },

    fn build(app: *CountApp, f: *Ui.Frame) !void {
        var buf: [16]u8 = undefined;
        const text = try f.arena.dupe(u8, try std.fmt.bufPrint(&buf, "n={d}", .{app.count}));
        try f.describe(.{ .id = f.id(@src(), 0), .role = .label, .label = text, .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 4 } });
        // Red before any "inc", green after: drawn before it is heard.
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(if (app.count == 0) 0xff0000 else 0x00ff00) } });
        const acts = [_]action.Action{.{ .name = "inc", .label = "Inc" }};
        for (try action.dispatch(f, &acts)) |_| {
            app.count += 1;
            app.per[if (f.window_id == .main) 0 else 1] += 1;
        }
    }
};

test "review of #946: a frame that heard a fire is built again before it's shown, the fire heard once" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var app: CountApp = .{};
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, CountApp.build);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fire\",\"params\":{\"name\":\"inc\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"screenshot\"}");
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, CountApp.build);
    try testing.expectEqual(1, app.count);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    // The frame shown after the fire shows its outcome, not the state
    // before it.
    const b64 = (try s.reply(arena)).object.get("result").?.object.get("png").?.string;
    const bytes = try arena.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(b64));
    try std.base64.standard.Decoder.decode(bytes, b64);
    var image = try png.decode(testing.allocator, bytes);
    defer image.deinit(testing.allocator);
    try testing.expectEqual(0xff00ff00, image.pixels[0]);
}

test "review of #946: a fire for a second window runs in its frame alone; a notification fires and sets with no reply" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: CountApp = .{};
    var on = false;
    const B = struct {
        fn get(p: *bool) bool {
            return p.*;
        }
        fn set(p: *bool, x: bool) !void {
            p.* = x;
        }
    };
    try s.ui.values.add("on", &on, B.get, B.set);
    _ = try s.ui.openWindow(.{ .width = 6, .height = 5 });
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, CountApp.build);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fire\",\"params\":{\"name\":\"inc\",\"window\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"method\":\"fire\",\"params\":{\"name\":\"inc\",\"window\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"method\":\"set\",\"params\":{\"name\":\"on\",\"value\":true}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"values\"}");
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, CountApp.build);
    try testing.expectEqual([2]u32{ 0, 2 }, app.per);
    try testing.expect(on);
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    // The notifications answered nothing: the next reply is the list.
    try testing.expect((try s.reply(arena)).object.get("result").?.array.items[0].object.get("value").?.bool);
    // Removed while running: gone from the console too.
    try testing.expect(s.ui.values.remove("on"));
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"get\",\"params\":{\"name\":\"on\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"set\",\"params\":{\"name\":\"on\",\"value\":false}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"values\"}");
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, CountApp.build);
    try testing.expectEqualStrings("unknown value", errorOf(try s.reply(arena)));
    try testing.expectEqualStrings("unknown value", errorOf(try s.reply(arena)));
    try testing.expectEqual(0, (try s.reply(arena)).object.get("result").?.array.items.len);
    try testing.expect(on);
}

/// The actions the server keeps for `window`, as "name:enabled ..." in
/// `buf`.
fn keptActs(s: *const Server, window: u32, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (&s.acts) |*slot| if (slot.*) |*a| if (a.window == window) {
        for (a.items.items) |x| w.print("{s}:{d} ", .{ x.name, @intFromBool(x.enabled) }) catch {};
    };
    return w.buffered();
}

test "review of #946: a window closing drops its actions and the fires waiting for it" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w2: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w2.close();
    const T = Server.Target(Headless);
    const both = [_]T{ .{ .window = &s.w, .nodes = &.{} }, .{ .id = 1, .window = &w2, .nodes = &.{} } };
    const acts = [_]action.Action{.{ .name = "inc", .label = "Inc" }};
    s.server.seeActions(1, 1, &acts);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fire\",\"params\":{\"name\":\"inc\",\"window\":1}}");
    for (0..50) |_| if (s.server.fired.items.len == 0) {
        _ = try s.server.pollWindows(&both, .{});
    };
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    try testing.expectEqual(1, s.server.fired.items.len);
    _ = try s.server.pollWindows(both[0..1], .{});
    try testing.expectEqual(0, s.server.fired.items.len);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", keptActs(&s.server, 1, &buf));
    for (s.server.acts) |slot| if (slot) |a| try testing.expect(a.window != 1);
}

test "review of #946: actions kept out of memory keep the last list whole; a later entry of a name wins" {
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/zui-debug-test-{d}-oom946.sock", .{linux.getpid()}, 0);
    var server = try Server.listen(fa.allocator(), path);
    defer server.deinit();
    const a = [_]action.Action{ .{ .name = "one", .label = "One" }, .{ .name = "two", .label = "Two" } };
    const b = [_]action.Action{ .{ .name = "x", .label = "X" }, .{ .name = "y", .label = "Y", .enabled = false }, .{ .name = "y", .label = "Y" } };
    var buf: [128]u8 = undefined;
    var serial: u64 = 1;
    server.seeActions(0, serial, &a);
    try testing.expectEqualStrings("one:1 two:1 ", keptActs(&server, 0, &buf));
    var k: usize = 0;
    while (true) : (k += 1) {
        serial += 1;
        // Back to `a` first, so each try copies `b` anew.
        fa.fail_index = std.math.maxInt(usize);
        fa.resize_fail_index = std.math.maxInt(usize);
        server.seeActions(0, serial, &a);
        try testing.expectEqualStrings("one:1 two:1 ", keptActs(&server, 0, &buf));
        serial += 1;
        fa.has_induced_failure = false;
        fa.fail_index = fa.alloc_index + k;
        fa.resize_fail_index = fa.resize_index + k;
        server.seeActions(0, serial, &b);
        const got = keptActs(&server, 0, &buf);
        if (!fa.has_induced_failure) {
            try testing.expectEqualStrings("x:1 y:1 ", got);
            break;
        }
        try testing.expectEqualStrings("one:1 two:1 ", got);
    }
    fa.fail_index = std.math.maxInt(usize);
    fa.resize_fail_index = std.math.maxInt(usize);
    // A second list the same frame: added, its entries winning.
    server.seeActions(0, serial, &a);
    try testing.expectEqualStrings("x:1 y:1 one:1 two:1 ", keptActs(&server, 0, &buf));
}

test "review of #946: takeFired out of memory takes none and keeps them all" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    for ([_][]const u8{ "a", "b", "c" }, 0..) |n, i| try s.server.fired.append(testing.allocator, .{ .window = @intCast(i % 2), .name = try testing.allocator.dupe(u8, n) });
    var k: usize = 0;
    while (true) : (k += 1) {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var fa: std.testing.FailingAllocator = .init(arena_state.allocator(), .{ .fail_index = k, .resize_fail_index = k });
        const got = s.server.takeFired(0, fa.allocator()) catch {
            try testing.expectEqual(3, s.server.fired.items.len);
            continue;
        };
        try testing.expectEqual(2, got.items.len);
        try testing.expectEqualStrings("a", got.items[0]);
        try testing.expectEqualStrings("c", got.items[1]);
        try testing.expectEqual(1, s.server.fired.items.len);
        break;
    }
}

test "review of #946: names an action list can't carry are left out of it" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    const long: [1025]u8 = @splat('n');
    const acts = [_]action.Action{ .{ .name = &long, .label = "Long" }, .{ .name = "caf\xff", .label = "Bad" }, .{ .name = "ok", .label = "OK" } };
    s.server.seeActions(0, 1, &acts);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("ok:1 ", keptActs(&s.server, 0, &buf));
}

test "review of #946: a read-only value is read-only whatever the kind sent" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: ConsoleApp = .{};
    try app.register(&s.ui);
    try runConsole(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"set\",\"params\":{\"name\":\"frames\",\"value\":\"x\"}}");
    try runConsole(&s, &app);
    try testing.expectEqualStrings("read-only", errorOf(try s.reply(arena)));
}

/// An app whose frames read a `State` the console sees (#839).
const StateApp = struct {
    count: *@import("../core/state.zig").State(i32),
    seen: i32 = 0,
    fn build(app: *StateApp, f: *Ui.Frame) !void {
        app.seen = app.count.get(f);
    }
};

test "#839: a State exposed is listed and set over the debug socket; the window reading it sees the set" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var count: @import("../core/state.zig").State(i32) = .init(&s.ui, 2);
    defer count.deinit();
    try count.expose("count");
    var app: StateApp = .{ .count = &count };
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, StateApp.build);
    try testing.expectEqual(2, app.seen);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"values\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"set\",\"params\":{\"name\":\"count\",\"value\":5}}");
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, StateApp.build);
    const list = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqualStrings("count", list[0].object.get("name").?.string);
    try testing.expectEqual(2, list[0].object.get("value").?.integer);
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    try testing.expectEqual(5, app.seen);
}

/// The app's own methods for #1027's tests: its zoom as JSON, a rename
/// that writes, one that fails saying why.
const MethodApp = struct {
    console: ConsoleApp = .{},
    fn state(a: *MethodApp, call: *Methods.Call) !void {
        try std.json.Stringify.value(.{ .zoom = a.console.zoom, .title = a.console.title }, .{}, call.out);
    }
    fn setZoom(a: *MethodApp, call: *Methods.Call) !void {
        const v = call.params.get("zoom") orelse {
            call.why = "give a \"zoom\"";
            return error.InvalidParams;
        };
        if (v != .integer) return error.InvalidParams;
        a.console.zoom = v.integer;
    }
    fn register(a: *MethodApp, ui: *Ui) !void {
        try ui.methods.add(.{ .name = "app.state", .description = "Zoom and title.", .params = "{\"type\":\"object\",\"properties\":{}}" }, a, state);
        try ui.methods.add(.{ .name = "app.set_zoom", .description = "Sets the zoom.", .params = "{\"type\":\"object\",\"properties\":{\"zoom\":{\"type\":\"integer\"}},\"required\":[\"zoom\"]}", .writes = true }, a, setZoom);
    }
};

test "#1027: methods lists the app's with their schemas; a call answers its JSON; a write is seen by the next frame" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: MethodApp = .{};
    try app.register(&s.ui);
    try runConsole(&s, &app.console);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"methods\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"app.state\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"app.set_zoom\",\"params\":{\"zoom\":5}}");
    try runConsole(&s, &app.console);
    const list = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("app.state", list[0].object.get("name").?.string);
    try testing.expectEqualStrings("Zoom and title.", list[0].object.get("description").?.string);
    try testing.expectEqualStrings("object", list[0].object.get("params").?.object.get("type").?.string);
    try testing.expect(!list[0].object.get("writes").?.bool);
    try testing.expect(list[1].object.get("writes").?.bool);
    const st = (try s.reply(arena)).object.get("result").?.object;
    try testing.expectEqual(1, st.get("zoom").?.integer);
    try testing.expectEqualStrings("Untitled", st.get("title").?.string);
    try testing.expect((try s.reply(arena)).object.get("result").? == .null);
    try testing.expectEqual(5, app.console.seen); // the frame after the write saw it
}

test "#1027: an unknown method, params that aren't an object or nest too deep, and a handler's error in its words" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: MethodApp = .{};
    try app.register(&s.ui);
    try runConsole(&s, &app.console);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"app.nope\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"app.set_zoom\",\"params\":[1]}");
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"app.set_zoom\",\"params\":{\"zoom\":");
    for (0..Methods.max_depth + 4) |_| try deep.append(arena, '[');
    for (0..Methods.max_depth + 4) |_| try deep.append(arena, ']');
    try deep.appendSlice(arena, "}}");
    s.send(deep.items);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"app.set_zoom\",\"params\":{}}");
    try runConsole(&s, &app.console);
    try testing.expectEqualStrings("method not found", errorOf(try s.reply(arena)));
    try testing.expectEqualStrings("invalid params", errorOf(try s.reply(arena)));
    try testing.expectEqualStrings("invalid params", errorOf(try s.reply(arena)));
    try testing.expectEqualStrings("give a \"zoom\"", errorOf(try s.reply(arena)));
    try testing.expectEqual(1, app.console.zoom);
}

/// Tells an app's event each frame it hears a key (#1028).
const EventApp = struct {
    saves: u32 = 0,
    bad: ?anyerror = null,
    fn build(app: *EventApp, f: *Ui.Frame) !void {
        for (f.events) |e| if (e == .key and e.key.pressed) {
            app.saves += 1;
            var buf: [64]u8 = undefined;
            try f.debugEvent("file.saved", try std.fmt.bufPrint(&buf, "{{\n  \"count\": {d}\n}}", .{app.saves}));
            f.debugEvent("bad name", "1") catch |err| {
                app.bad = err;
            };
        };
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0x101010) } });
    }
};

test "#1028: an app's events are followed as kind app, in the backlog too; a bad one refused, never told" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: EventApp = .{};
    s.w.inject(.{ .key = .{ .sym = .s, .code = 31, .pressed = true, .mods = .{ .ctrl = true } } });
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, EventApp.build);
    try testing.expectEqual(error.InvalidEvent, app.bad.?);
    // Told before the request: in its backlog.
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"events\",\"params\":{\"follow\":true,\"kinds\":[\"app\"]}}");
    s.w.inject(.{ .key = .{ .sym = .s, .code = 31, .pressed = true, .mods = .{ .ctrl = true } } });
    s.w.advance(100);
    try s.ui.run(testing.io, &s.w, &app, EventApp.build);
    const kept = (try s.reply(arena)).object.get("result").?.array.items;
    try testing.expectEqual(1, kept.len);
    try testing.expectEqualStrings("app", kept[0].object.get("kind").?.string);
    try testing.expectEqualStrings("file.saved", kept[0].object.get("name").?.string);
    try testing.expectEqual(1, kept[0].object.get("data").?.object.get("count").?.integer);
    const h = try Heard.of(&s, arena);
    try testing.expectEqual(1, h.count("app"));
    try testing.expectEqual(2, h.events.items[0].get("data").?.object.get("count").?.integer);
    try testing.expect(!inRing(&s, "bad name"));
}

/// Removes its own method as it runs, adding others (#1027 review).
const SelfRemoving = struct {
    ui: *Ui,
    fn go(a: *SelfRemoving, call: *Methods.Call) !void {
        _ = a.ui.methods.remove("app.once");
        var buf: [16]u8 = undefined;
        for (0..40) |i| try a.ui.methods.add(.{ .name = try std.fmt.bufPrint(&buf, "app.m{d}", .{i}) }, a, go);
        try call.out.writeAll("{\n  \"gone\": true\n}");
    }
};

test "#1027 review: a method removing itself as it runs; a result on several lines answered on one" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: MethodApp = .{};
    var self: SelfRemoving = .{ .ui = &s.ui };
    try s.ui.methods.add(.{ .name = "app.once", .writes = true }, &self, SelfRemoving.go);
    try runConsole(&s, &app.console);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"app.once\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"app.once\"}");
    try runConsole(&s, &app.console);
    try testing.expect((try s.reply(arena)).object.get("result").?.object.get("gone").?.bool);
    try testing.expectEqualStrings("method not found", errorOf(try s.reply(arena)));
}

test "#1029: clients listed with their pid and hello's name; read-only refuses every write, reads answered, writes timed" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: MethodApp = .{};
    try app.register(&s.ui);
    try app.console.register(&s.ui);
    try runConsole(&s, &app.console);
    var buf: [Server.max_clients]Server.ClientInfo = undefined;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"hello\",\"params\":{\"name\":\"studio-agent\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"hello\",\"params\":{\"name\":\"bad\\nname\"}}");
    try runConsole(&s, &app.console);
    try testing.expect(!(try s.reply(arena)).object.get("result").?.object.get("read_only").?.bool);
    try testing.expectEqualStrings("invalid params", errorOf(try s.reply(arena)));
    const list = s.ui.debug.?.clientList(&buf);
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings("studio-agent", list[0].name);
    try testing.expectEqual(@as(i32, @intCast(linux.getpid())), list[0].pid); // the test is its own client
    try testing.expectEqual(0, list[0].last_write_ms);

    s.ui.debug_read_only = true;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"set\",\"params\":{\"name\":\"zoom\",\"value\":4}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"click\",\"params\":{\"x\":1,\"y\":1}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"fire\",\"params\":{\"name\":\"save\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"app.set_zoom\",\"params\":{\"zoom\":5}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"app.state\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"get\",\"params\":{\"name\":\"zoom\"}}");
    try runConsole(&s, &app.console);
    for (0..4) |_| try testing.expectEqualStrings(Server.read_only_message, errorOf(try s.reply(arena)));
    try testing.expectEqual(1, (try s.reply(arena)).object.get("result").?.object.get("zoom").?.integer);
    try testing.expectEqual(1, (try s.reply(arena)).object.get("result").?.object.get("value").?.integer);
    try testing.expectEqual(1, app.console.zoom);
    try testing.expectEqual(0, s.ui.debug.?.clientList(&buf)[0].last_write_ms); // refused: no write

    s.ui.debug_read_only = false;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"app.set_zoom\",\"params\":{\"zoom\":3}}");
    try runConsole(&s, &app.console);
    _ = try s.reply(arena);
    try testing.expectEqual(3, app.console.zoom);
    try testing.expect(s.ui.debug.?.clientList(&buf)[0].last_write_ms > 0);
}

test "#1029 review: a write refused for its params, or an app method's params not an object, leaves last_write_ms" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: MethodApp = .{};
    try app.register(&s.ui);
    try app.console.register(&s.ui);
    try runConsole(&s, &app.console);
    var buf: [Server.max_clients]Server.ClientInfo = undefined;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"click\",\"params\":{}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"app.set_zoom\",\"params\":[1]}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"set\",\"params\":{\"name\":\"zoom\",\"value\":\"x\"}}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"fire\",\"params\":{\"name\":\"nothing\"}}");
    try runConsole(&s, &app.console);
    for (0..4) |_| _ = errorOf(try s.reply(arena));
    try testing.expectEqual(0, s.ui.debug.?.clientList(&buf)[0].last_write_ms);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"click\",\"params\":{\"x\":1,\"y\":1}}");
    try runConsole(&s, &app.console);
    _ = try s.reply(arena);
    try testing.expect(s.ui.debug.?.clientList(&buf)[0].last_write_ms > 0);
}

const Ran = struct {
    yes: bool = false,
    fn bump(r: *Ran, call: *Methods.Call) !void {
        r.yes = true;
        try call.out.writeAll("{\"bumped\":[1,2,3,4,5,6,7,8]}");
    }
};

test "#1029 review: a writing method's handler run, then out of memory: its write still noted" {
    var i: usize = 0;
    var seen_ran_and_failed = false;
    while (i < 256) : (i += 1) {
        var s: Setup = .{};
        try s.init();
        defer s.deinit();
        var app: MethodApp = .{};
        var ran: Ran = .{};
        try s.ui.methods.add(.{ .name = "app.bump", .description = "Bumps and says so.", .params = "{\"type\":\"object\"}", .writes = true }, &ran, Ran.bump);
        try runConsole(&s, &app.console);
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        const gpa = s.server.gpa;
        s.server.gpa = failing.allocator();
        s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"app.bump\",\"params\":{}}");
        runConsole(&s, &app.console) catch {};
        s.server.gpa = gpa;
        var buf: [Server.max_clients]Server.ClientInfo = undefined;
        const list = s.server.clientList(&buf);
        if (ran.yes) {
            if (list.len > 0) try testing.expect(list[0].last_write_ms > 0);
            if (failing.has_induced_failure) seen_ran_and_failed = true;
        }
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(seen_ran_and_failed);
}

test "#1029 review: an action fired, then read-only before its frame: it doesn't run" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: ConsoleApp = .{};
    try runConsole(&s, &app);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fire\",\"params\":{\"name\":\"open\"}}");
    // Polled (answered true) without a frame built after it.
    _ = try s.server.poll(&s.w, &.{}, .{}, 0);
    try testing.expect((try s.reply(arena)).object.get("result").?.bool);
    s.ui.debug_read_only = true;
    try runConsole(&s, &app);
    try testing.expectEqualStrings("", app.heardText());
}

const ReadOnlySwitch = struct {
    ui: *Ui,
    fn go(a: *ReadOnlySwitch, call: *Methods.Call) !void {
        _ = call;
        a.ui.debug_read_only = true;
    }
};

test "#1029 review: a handler turning read-only on: the writes after it in the same poll refused" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: MethodApp = .{};
    try app.register(&s.ui);
    var sw: ReadOnlySwitch = .{ .ui = &s.ui };
    try s.ui.methods.add(.{ .name = "app.lock", .writes = true }, &sw, ReadOnlySwitch.go);
    try runConsole(&s, &app.console);
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"app.lock\"}");
    s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"app.set_zoom\",\"params\":{\"zoom\":7}}");
    try runConsole(&s, &app.console);
    _ = try s.reply(arena);
    try testing.expectEqualStrings(Server.read_only_message, errorOf(try s.reply(arena)));
    try testing.expectEqual(1, app.console.zoom);
}

test "#1029 review: read-only seen drops every window's fires, not just the one building" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    const server = &s.server;
    try server.fired.append(testing.allocator, .{ .window = 3, .name = try testing.allocator.dupe(u8, "open") });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    server.read_only = true;
    _ = try server.takeFired(0, arena_state.allocator()); // window 0 builds while read-only
    server.read_only = false;
    try testing.expectEqual(0, (try server.takeFired(3, arena_state.allocator())).items.len);
}

test "#1027 review: a whole line past max_line closes the connection before its method runs" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var app: MethodApp = .{};
    try app.register(&s.ui);
    try runConsole(&s, &app.console);
    const pad = try testing.allocator.alloc(u8, Server.max_line + 1024);
    defer testing.allocator.free(pad);
    @memset(pad, 'a');
    const line = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"app.set_zoom\",\"params\":{{\"zoom\":9,\"pad\":\"{s}\"}}}}", .{pad});
    defer testing.allocator.free(line);
    s.send(line);
    try runConsole(&s, &app.console);
    try runConsole(&s, &app.console);
    try testing.expectEqual(1, app.console.zoom);
}

const BadWriter = struct {
    console: *ConsoleApp,
    fn go(a: *BadWriter, call: *Methods.Call) !void {
        a.console.zoom = 6;
        try call.out.writeAll("not-json");
    }
};

test "#1027 review: a writing method answering what isn't JSON still asks a frame" {
    var s: Setup = .{};
    try s.init();
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var app: MethodApp = .{};
    var bad: BadWriter = .{ .console = &app.console };
    try s.ui.methods.add(.{ .name = "app.bad", .writes = true }, &bad, BadWriter.go);
    try runConsole(&s, &app.console);
    s.server.methods = &s.ui.methods;
    s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"app.bad\"}");
    try testing.expect(try s.server.poll(&s.w, &.{}, .{}, 0)); // a frame asked
    try testing.expectEqualStrings("result too large or not JSON", errorOf(try s.reply(arena_state.allocator())));
}
