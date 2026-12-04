// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `swala --remote` (#265): a running swala takes commands from other
//! programs (scripts, agents, a terminal), the way `nvim --remote` and
//! `code -r` do. JSON-RPC 2.0 (https://www.jsonrpc.org/specification)
//! over a Unix socket, one request or reply per line, at `$SWALA_SOCKET`
//! or `$XDG_RUNTIME_DIR/swala.sock`: the runtime directory is the user's
//! alone (mode 0700, the XDG Base Directory spec), so only they can
//! connect. The first swala to start serves it.
//!
//! Methods:
//!
//! - `list_commands` → `[{"name", "description", "args"}]`, `args` a
//!   JSON Schema of the command's arguments (`commands.zig`).
//! - `run_command {name, args?, author?}`: runs it as `author` (a
//!   number; the local user, 0, by default) → `null`, or an error with
//!   a message.
//!
//! What clients send is untrusted: bad JSON, params and methods get
//! JSON-RPC errors; a line over `max_line` closes the connection.
// ponytail: one client at a time, on one thread: remote calls are short.
// A client that connects and sends nothing holds up the next ones (not
// swala's window); a timeout if that shows. Opening another file waits
// for swala to hold more than one document.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const Buffer = @import("Buffer.zig");

const log = std.log.scoped(.swala);

/// Longest request line.
pub const max_line = 1 << 20;

/// What the server does with requests (run on its thread: the handler
/// takes care of reaching the editor safely).
pub const Handler = struct {
    ctx: *anyopaque,
    /// The `list_commands` result, as JSON.
    list: []const u8,
    /// Runs a command: its result, or what went wrong.
    run: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Reply,
};

/// What running a command came to.
pub const Reply = union(enum) {
    /// It ran: its result as JSON (in the request's arena), null for none.
    result: ?[]const u8,
    /// It didn't: why, for people.
    failure: []const u8,
};

/// The socket's path: `$SWALA_SOCKET`, else swala.sock in
/// `$XDG_RUNTIME_DIR`; null without either.
pub fn socketPath(buf: []u8, swala_socket: ?[]const u8, runtime_dir: ?[]const u8) ?[]const u8 {
    if (swala_socket) |p| if (p.len > 0) return p;
    const dir = runtime_dir orelse return null;
    if (dir.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/swala.sock", .{dir}) catch null;
}

/// The reply to one request `line` (null for a notification), in `arena`.
pub fn handle(arena: std.mem.Allocator, h: Handler, line: []const u8) error{OutOfMemory}!?[]const u8 {
    const req = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try failure(arena, .null, -32700, "not JSON"),
    };
    if (req != .object) return try failure(arena, .null, -32600, "not a request object");
    const id: ?std.json.Value = req.object.get("id");
    // Echoed back as is: only what JSON-RPC allows (a nested array would
    // be written back recursively, deeper than std.json's writer takes).
    if (id) |i| switch (i) {
        .null, .integer, .float, .number_string, .string => {},
        else => return try failure(arena, .null, -32600, "id: a string, a number or null"),
    };
    const method = req.object.get("method") orelse return try failure(arena, id orelse .null, -32600, "no method");
    if (method != .string) return try failure(arena, id orelse .null, -32600, "no method");
    const params: ?std.json.Value = req.object.get("params");
    if (std.mem.eql(u8, method.string, "list_commands")) {
        const i = id orelse return null;
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(i, .{}), h.list });
    }
    if (std.mem.eql(u8, method.string, "run_command")) {
        const p = params orelse return try failure(arena, id orelse return null, -32602, "params: {name, args?, author?}");
        if (p != .object) return try failure(arena, id orelse return null, -32602, "params: {name, args?, author?}");
        const name = p.object.get("name") orelse .null;
        if (name != .string) return try failure(arena, id orelse return null, -32602, "params.name: a command's name");
        var author: Buffer.Author = Buffer.local;
        if (p.object.get("author")) |a| {
            if (a != .integer or a.integer < 0 or a.integer > std.math.maxInt(Buffer.Author))
                return try failure(arena, id orelse return null, -32602, "params.author: a whole number from 0");
            author = @intCast(a.integer);
        }
        const result = switch (h.run(h.ctx, arena, author, name.string, p.object.get("args"))) {
            .failure => |message| return try failure(arena, id orelse return null, -32000, message),
            .result => |r| r orelse "null",
        };
        const i = id orelse return null;
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(i, .{}), result });
    }
    return try failure(arena, id orelse return null, -32601, "no such method (list_commands, run_command)");
}

fn failure(arena: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":{d},\"message\":{f}}}}}", .{
        std.json.fmt(id, .{}), code, std.json.fmt(message, .{}),
    });
}

/// The listening socket and the thread serving it.
pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    listener: net.Server,
    handler: Handler,
    thread: std.Thread = undefined,
    quit: std.atomic.Value(bool) = .init(false),
    /// The socket file made, so `stop` removes it only if it's still ours.
    inode: ?Io.File.INode = null,
    /// The connection being served, for `stop` to end.
    client_lock: Io.Mutex = .init,
    client: ?net.Stream = null,

    pub const StartError = error{ OutOfMemory, InUse, Unavailable } || std.Thread.SpawnError;

    /// Listens at `path`, unless a running swala already does (`InUse`).
    /// A socket left by one that's gone is replaced.
    // ponytail: on Windows (where swala doesn't run yet) a refused
    // connection comes back as `error.Unexpected` from std, so a stale
    // socket is never replaced; map NTSTATUS CONNECTION_REFUSED there
    // when swala gets a Windows window.
    pub fn start(gpa: std.mem.Allocator, io: Io, path: []const u8, handler: Handler) StartError!*Server {
        const address = net.UnixAddress.init(path) catch return error.Unavailable;
        // Anything at the path that isn't a socket is someone's file: left
        // alone, and never connected to (macOS fails that with ENOTSOCK,
        // which std takes for a bug and panics on in debug builds).
        if (Io.Dir.cwd().statFile(io, path, .{})) |st| {
            if (st.kind != .unix_domain_socket) {
                log.warn("remote: {s} is not a socket; not serving", .{path});
                return error.Unavailable;
            }
        } else |_| {}
        if (address.connect(io)) |stream| {
            stream.close(io);
            return error.InUse;
        } else |e| switch (e) {
            error.FileNotFound => {},
            // A socket no one listens at: left by a swala that's gone.
            error.ConnectionRefused => {
                const st = Io.Dir.cwd().statFile(io, path, .{}) catch return error.Unavailable;
                if (st.kind != .unix_domain_socket) return error.Unavailable; // replaced meanwhile
                Io.Dir.cwd().deleteFile(io, path) catch return error.Unavailable;
            },
            else => return error.Unavailable,
        }
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        s.* = .{ .gpa = gpa, .io = io, .path = owned, .handler = handler, .listener = address.listen(io, .{}) catch |e| {
            log.warn("remote: can't listen at {s}: {t}", .{ path, e });
            return error.Unavailable;
        } };
        errdefer s.listener.deinit(io);
        // The user's only, whatever the umask; and `serve` turns away
        // peers that aren't the user (`SWALA_SOCKET` may be in /tmp).
        if (builtin.os.tag == .linux) {
            var z: [std.fs.max_path_bytes:0]u8 = undefined;
            @memcpy(z[0..path.len], path);
            z[path.len] = 0;
            if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, &z, 0o600)) != .SUCCESS) {
                log.warn("remote: can't make {s} private; not serving", .{path});
                Io.Dir.cwd().deleteFile(io, path) catch {};
                return error.Unavailable;
            }
        }
        if (Io.Dir.cwd().statFile(io, path, .{})) |st| {
            s.inode = st.inode;
        } else |_| {}
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
        return s;
    }

    /// Stops serving (ending the connection being served), removes the
    /// socket and frees `s`.
    pub fn stop(s: *Server) void {
        s.quit.store(true, .release);
        s.client_lock.lockUncancelable(s.io);
        if (s.client) |c| c.shutdown(s.io, .both) catch {};
        s.client_lock.unlock(s.io);
        // Wakes accept (SocketNotListening), whatever became of the file.
        const listening: net.Stream = .{ .socket = s.listener.socket };
        listening.shutdown(s.io, .both) catch {};
        s.thread.join();
        s.listener.deinit(s.io);
        // Removed or replaced since (another swala's socket): left alone.
        if (Io.Dir.cwd().statFile(s.io, s.path, .{})) |st| {
            if (s.inode != null and st.inode == s.inode.?) Io.Dir.cwd().deleteFile(s.io, s.path) catch {};
        } else |_| {}
        s.gpa.free(s.path);
        s.gpa.destroy(s);
    }

    fn serve(s: *Server) void {
        const buf = s.gpa.alloc(u8, max_line) catch {
            log.err("remote: out of memory; not serving", .{});
            return;
        };
        defer s.gpa.free(buf);
        while (!s.quit.load(.acquire)) {
            const stream = s.listener.accept(s.io) catch |e| switch (e) {
                error.SocketNotListening => return, // `stop`
                else => {
                    // Out of fds or memory: the connection waits in the
                    // backlog; try again in a while, not in a busy loop.
                    log.warn("remote: accept: {t}", .{e});
                    s.io.sleep(.fromMilliseconds(500), .awake) catch return;
                    continue;
                },
            };
            if (!fromUs(stream)) {
                log.warn("remote: a connection from another user; closed", .{});
                stream.close(s.io);
                continue;
            }
            s.client_lock.lockUncancelable(s.io);
            s.client = stream;
            s.client_lock.unlock(s.io);
            if (!s.quit.load(.acquire)) s.serveClient(stream, buf);
            s.client_lock.lockUncancelable(s.io);
            s.client = null;
            stream.close(s.io);
            s.client_lock.unlock(s.io);
        }
    }

    fn serveClient(s: *Server, stream: net.Stream, buf: []u8) void {
        var reader = net.Stream.Reader.init(stream, s.io, buf);
        var out: [4096]u8 = undefined;
        var writer = net.Stream.Writer.init(stream, s.io, &out);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        while (true) {
            const line = reader.interface.takeDelimiter('\n') catch |e| {
                if (e == error.StreamTooLong) log.info("remote: a line over {d} bytes; closing that connection", .{max_line});
                return;
            } orelse return;
            _ = arena.reset(.retain_capacity);
            const reply = handle(arena.allocator(), s.handler, line) catch return orelse continue;
            writer.interface.writeAll(reply) catch return;
            writer.interface.writeByte('\n') catch return;
            writer.interface.flush() catch return;
        }
    }
};

/// Sends one request to the swala at `path` and returns its reply line
/// (in `gpa`).
pub fn call(gpa: std.mem.Allocator, io: Io, path: []const u8, method: []const u8, params: ?std.json.Value) ![]u8 {
    const address = try net.UnixAddress.init(path);
    // Never connect to what isn't a socket (see `Server.start`).
    if (Io.Dir.cwd().statFile(io, path, .{})) |st| {
        if (st.kind != .unix_domain_socket) return error.NotASocket;
    } else |_| {}
    const stream = try address.connect(io);
    defer stream.close(io);
    var out: [4096]u8 = undefined;
    var writer = net.Stream.Writer.init(stream, io, &out);
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":{f}", .{std.json.fmt(method, .{})});
    if (params) |p| try writer.interface.print(",\"params\":{f}", .{std.json.fmt(p, .{})});
    try writer.interface.writeAll("}\n");
    try writer.interface.flush();
    const buf = try gpa.alloc(u8, 16 << 20);
    defer gpa.free(buf);
    var reader = net.Stream.Reader.init(stream, io, buf);
    const line = (try reader.interface.takeDelimiter('\n')) orelse return error.NoReply;
    return gpa.dupe(u8, line);
}

/// Whether the peer of `stream` runs as this process's user (Linux:
/// SO_PEERCRED). Elsewhere the socket's mode is all there is.
// ponytail: other systems (getpeereid) when swala runs there.
fn fromUs(stream: net.Stream) bool {
    if (builtin.os.tag != .linux) return true;
    const linux = std.os.linux;
    // struct ucred (socket(7)); std doesn't name it.
    const Cred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Cred = undefined;
    var len: linux.socklen_t = @sizeOf(Cred);
    if (linux.errno(linux.getsockopt(stream.socket.handle, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len)) != .SUCCESS) return false;
    return cred.uid == linux.getuid();
}

const testing = std.testing;

const TestHandler = struct {
    ran: std.ArrayList(u8) = .empty,
    fn run(ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Reply {
        const t: *TestHandler = @ptrCast(@alignCast(ctx));
        _ = arena;
        if (std.mem.eql(u8, name, "fail")) return .{ .failure = "it failed" };
        if (std.mem.eql(u8, name, "count")) return .{ .result = "{\"n\":3}" };
        t.ran.print(testing.allocator, "{s} by {d} with {s}", .{ name, author, if (args) |a| @tagName(a) else "nothing" }) catch {};
        return .{ .result = null };
    }
    fn handler(t: *TestHandler) Handler {
        return .{ .ctx = t, .list = "[{\"name\":\"x\"}]", .run = run };
    }
};

test "requests: list_commands, run_command with an author; errors as JSON-RPC errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const h = t.handler();
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"name\":\"x\"}]}", (try handle(a, h, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"list_commands\"}")).?);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":null}", (try handle(a, h, "{\"id\":\"a\",\"method\":\"run_command\",\"params\":{\"name\":\"insert\",\"args\":{},\"author\":7}}")).?);
    try testing.expectEqualStrings("insert by 7 with object", t.ran.items);
    // A notification: run, no reply.
    try testing.expectEqual(null, try handle(a, h, "{\"method\":\"run_command\",\"params\":{\"name\":\"undo\"}}"));
    try testing.expectEqualStrings("insert by 7 with objectundo by 0 with nothing", t.ran.items);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"it failed\"}}", (try handle(a, h, "{\"id\":2,\"method\":\"run_command\",\"params\":{\"name\":\"fail\"}}")).?);
    // A command with a result: it's the reply's.
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"n\":3}}", (try handle(a, h, "{\"id\":4,\"method\":\"run_command\",\"params\":{\"name\":\"count\"}}")).?);
    for ([_]struct { []const u8, []const u8 }{
        .{ "{oops", "-32700" },
        .{ "[1]", "-32600" },
        .{ "{\"id\":3}", "-32600" },
        .{ "{\"id\":3,\"method\":\"explode\"}", "-32601" },
        .{ "{\"id\":3,\"method\":\"run_command\"}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":1}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":-1}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":99999999999}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":1.5}}", "-32602" },
    }) |c| {
        const reply = (try handle(a, h, c[0])).?;
        try testing.expect(std.mem.indexOf(u8, reply, c[1]) != null);
    }
}

test "the socket path: $SWALA_SOCKET, else the runtime directory's" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/s", socketPath(&buf, "/s", "/run/user/1").?);
    try testing.expectEqualStrings("/run/user/1/swala.sock", socketPath(&buf, null, "/run/user/1").?);
    try testing.expectEqual(null, socketPath(&buf, null, null));
    try testing.expectEqual(null, socketPath(&buf, "", ""));
}

test "a server answers over its socket; a second one finds it in use; stop is quick" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // see Server.start
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/swala.sock", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const s = try Server.start(testing.allocator, testing.io, path, t.handler());
    try testing.expectError(error.InUse, Server.start(testing.allocator, testing.io, path, t.handler()));
    const reply = try call(testing.allocator, testing.io, path, "list_commands", null);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"name\":\"x\"}]}", reply);
    // A client that connects and says nothing doesn't hold up stop.
    const idle = try (try net.UnixAddress.init(path)).connect(testing.io);
    defer idle.close(testing.io);
    s.stop();
    // The socket is gone: a new server starts.
    const again = try Server.start(testing.allocator, testing.io, path, t.handler());
    again.stop();
}

test "an id that isn't a string, number or null is refused, however deep (never echoed)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const deep = @as([300]u8, @splat('[')) ++ @as([300]u8, @splat(']'));
    for ([_][]const u8{ "{\"id\":" ++ &deep ++ ",\"method\":\"list_commands\"}", "{\"id\":{\"a\":1},\"method\":\"nope\"}", "{\"id\":true,\"method\":\"list_commands\"}" }) |line| {
        try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"id: a string, a number or null\"}}", (try handle(arena.allocator(), t.handler(), line)).?);
    }
}

test "start never deletes a file that isn't a socket; stop works when the socket file is gone" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // see Server.start
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "keep me" });
    try testing.expectError(error.Unavailable, Server.start(testing.allocator, testing.io, path, t.handler()));
    const kept = try tmp.dir.readFileAlloc(testing.io, "notes.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("keep me", kept);
    const sock = try std.fmt.bufPrint(&path_buf, "{s}/s.sock", .{dir});
    const s = try Server.start(testing.allocator, testing.io, sock, t.handler());
    try tmp.dir.deleteFile(testing.io, "s.sock");
    // Another file at the path since: stop leaves it alone.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.sock", .data = "theirs" });
    s.stop();
    const theirs = try tmp.dir.readFileAlloc(testing.io, "s.sock", testing.allocator, .limited(64));
    defer testing.allocator.free(theirs);
    try testing.expectEqualStrings("theirs", theirs);
}

test "a notification gets no reply, not even for bad params" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    for ([_][]const u8{
        "{\"method\":\"run_command\"}",
        "{\"method\":\"run_command\",\"params\":{}}",
        "{\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":-1}}",
    }) |line| try testing.expectEqual(null, try handle(arena.allocator(), t.handler(), line));
}

test "the socket is the user's only (0600), whatever the umask" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/swala.sock", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const linux = std.os.linux;
    const old = linux.syscall1(.umask, 0);
    defer _ = linux.syscall1(.umask, old);
    const s = try Server.start(testing.allocator, testing.io, path, t.handler());
    defer s.stop();
    const st = try Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
}

test "call refuses a path that isn't a socket without connecting to it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "mine" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    try testing.expectError(error.NotASocket, call(testing.allocator, testing.io, path, "list_commands", null));
}
