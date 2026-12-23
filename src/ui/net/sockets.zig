// SPDX-License-Identifier: MIT

//! WebSockets from frames (#804, `Frame.socket`): a connection per
//! socket over `Net`'s HTTP client (TLS with the system's certificates
//! for `wss:`), upgraded by the opening handshake (RFC 6455 §4: a fresh
//! key, `101 Switching Protocols`, `Sec-WebSocket-Accept` checked, no
//! extension the client didn't ask for, a subprotocol only one asked),
//! then frames both ways through `websocket.zig`.
//!
//! Each socket is a task in `Net.group`: the handshake, then a reader
//! (messages, pings answered, the server's close echoed) beside a
//! writer (what frames `send`, masked). What comes waits for frames
//! (`take`), at most `Options.max_unread` bytes, past which the reader
//! pauses: the server waits. A close (`close`) waits for the server's
//! own, then its end of the connection, at most `Options.close_ms` on
//! the frame clock (`poll`): a server that never closes is dropped. A
//! server breaking the protocol is closed with the code RFC 6455 gives
//! (1002, 1007, 1009) and dropped.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc6455
//
// On `wss:` std's TLS client is one state for both ways (a KeyUpdate
// read changes the write keys), so the reader waits for a whole record
// on the raw socket alone, then decrypts it under `Socket.tls`, the lock
// the writer holds while it writes.
// ponytail: a writer blocked by a server that doesn't read holds the
// TLS lock, so reading waits too; no reconnection (the app opens
// another); one connecting socket per host and port (§4.1) not
// enforced; `release` drops open sockets without a 1001; no idle check
// (a half-open connection stays open).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const Net = @import("Net.zig");
const ws = @import("websocket.zig");
const log = std.log.scoped(.net);

/// At most this many sockets at once (open or with events unheard).
pub const max_sockets = 32;

/// What to open (`Frame.socket`). Borrowed: `open` copies it.
pub const Options = struct {
    /// A `ws:` or `wss:` URL.
    url: []const u8,
    /// Sent with the handshake (at most `Net.max_headers`); the
    /// handshake's own (`Upgrade`, `Connection`, `Sec-WebSocket-*`) and
    /// `Host`, `Content-Length`, `Transfer-Encoding` are zui's.
    headers: []const Net.Header = &.{},
    /// Subprotocols asked for, in order of preference
    /// (`Sec-WebSocket-Protocol`); the server's pick is in `open`'s event.
    protocols: []const []const u8 = &.{},
    /// The largest message taken; bigger closes with 1009.
    max_message: usize = ws.default_max_message,
    /// Messages read and not yet taken by frames, in bytes, past which
    /// reading pauses. At least `max_message`, and 1.
    max_unread: usize = 4 * ws.default_max_message,
    /// Connecting and the handshake, on the frame clock; null: no limit.
    connect_ms: ?u32 = 5_000,
    /// How long a close waits for the server's (`close`).
    close_ms: u32 = 5_000,
};

pub const Kind = enum {
    /// Connected: `protocol` the server picked, else empty.
    open,
    text,
    binary,
    /// Gone, its last event: `code` and `data` (the reason) from the
    /// server's close, if it sent one; `err` null when it closed cleanly.
    closed,
};

/// Why a socket ended other than cleanly.
pub const Error = error{
    /// Couldn't connect, or the connection broke.
    Network,
    Tls,
    /// `connect_ms` or `close_ms` passed.
    Timeout,
    /// The server didn't upgrade, or its handshake was wrong.
    Refused,
    /// The server broke the protocol: closed with `code`'s value.
    Protocol,
    OutOfMemory,
};

/// What happened to a socket (`Frame.socket_events`), in the frame's
/// arena, oldest first.
pub const Event = struct {
    id: u32,
    kind: Kind,
    data: []const u8 = "",
    protocol: []const u8 = "",
    code: ?u16 = null,
    err: ?Error = null,
};

pub const OpenError = error{ InvalidUrl, InvalidHeader, TooManyRequests, NoIo, OutOfMemory };
pub const SendError = error{
    /// Not open yet, closing or gone.
    NotOpen,
    /// Text that isn't UTF-8.
    InvalidText,
    /// Past `max_message`, or `max_unread` bytes wait to be written.
    TooLarge,
    OutOfMemory,
};

/// A message's kind for `send`.
pub const Message = enum { text, binary };

const State = enum { connecting, open, closing, ended };

/// An event waiting for a frame, its bytes the socket's.
const Queued = struct { kind: Kind, data: []u8 = &.{}, code: ?u16 = null, err: ?Error = null };

/// A socket's state, shared by the frame thread and its task. What
/// `Net.mutex` guards is marked.
pub const Socket = struct {
    net: *Net,
    id: u32,
    /// The URL (as `http:`/`https:` for std's client), headers and the
    /// protocols asked, one allocation.
    owned: []u8,
    url: []const u8,
    headers: []Net.Header,
    protocols: []const u8,
    asked: []const []const u8,
    max_message: usize,
    max_unread: usize,
    connect_ms: ?u32,
    close_ms: u32,
    started_ms: i64,
    /// The frame's: when a close stops waiting for the server.
    close_due: ?i64 = null,
    /// Set to end the task; set by the task when it ended.
    stop: Io.Event = .unset,
    timed_out: std.atomic.Value(bool) = .init(false),
    /// Under the mutex: where it is, what waits for frames (`unread`
    /// bytes of messages), what waits to be written, a close sent, the
    /// reader gone, the server's close, the error it ends with, its
    /// `closed` event queued.
    state: State = .connecting,
    inbox: std.ArrayList(Queued) = .empty,
    unread: usize = 0,
    outbox: std.ArrayList(u8) = .empty,
    close_sent: bool = false,
    /// A pong waits in `outbox`: one may, past `max_unread`.
    pong_queued: bool = false,
    reader_done: bool = false,
    peer_code: ?u16 = null,
    peer_reason: [123]u8 = undefined,
    peer_reason_len: u8 = 0,
    /// The server's close came (it may carry no code).
    close_heard: bool = false,
    /// The code we closed a server breaking the protocol with.
    fail_code: ?u16 = null,
    err: ?Error = null,
    /// The `closed` event, after the inbox's.
    closed: ?Queued = null,
    /// The writer waits for bytes, the reader for room.
    cond: Io.Condition = .init,
    /// A `wss:` connection's TLS state, taken by one task at a time.
    tls: Io.Mutex = .init,
    /// The app closed it while connecting: no error.
    dropped: bool = false,

    fn destroy(sk: *Socket) void {
        const gpa = sk.net.gpa;
        for (sk.inbox.items) |q| gpa.free(q.data);
        if (sk.closed) |q| gpa.free(q.data);
        sk.inbox.deinit(gpa);
        sk.outbox.deinit(gpa);
        gpa.free(sk.asked);
        gpa.free(sk.headers);
        gpa.free(sk.owned);
        gpa.destroy(sk);
    }

    /// Queues a frame to write, masked. Under the mutex.
    fn queueFrame(sk: *Socket, op: ws.Opcode, payload: []const u8) error{OutOfMemory}!void {
        const gpa = sk.net.gpa;
        try sk.outbox.ensureUnusedCapacity(gpa, ws.max_head + payload.len);
        var mask: [4]u8 = undefined;
        // Not randomSecure: that's a cancellation point, and swallowed
        // here it would lose the task's cancel. io.random is a CSPRNG.
        sk.net.io.?.random(&mask);
        const n = ws.writeFrame(sk.outbox.unusedCapacitySlice(), op, payload, mask).len;
        sk.outbox.items.len += n;
        sk.cond.broadcast(sk.net.io.?);
    }
};

/// The handshake's headers, which an app may not send.
fn isOwnHeader(name: []const u8) bool {
    for ([_][]const u8{ "host", "connection", "upgrade", "content-length", "transfer-encoding" }) |own| {
        if (std.ascii.eqlIgnoreCase(name, own)) return true;
    }
    return std.ascii.startsWithIgnoreCase(name, "sec-websocket-");
}

fn validToken(t: []const u8) bool {
    if (t.len == 0) return false;
    for (t) |c| if (!Net.isTokenChar(c)) return false;
    return true;
}

fn validValue(v: []const u8) bool {
    return std.mem.indexOfAny(u8, v, "\r\n\x00") == null;
}

/// Opens a socket to `opts.url` at `now_ms` (the frame clock): its id
/// at once, its events in later frames (`take`).
pub fn open(net: *Net, opts: Options, now_ms: i64) OpenError!u32 {
    const colon = std.mem.indexOfScalar(u8, opts.url, ':') orelse return error.InvalidUrl;
    const scheme = opts.url[0..colon];
    const secure = std.ascii.eqlIgnoreCase(scheme, "wss");
    if (!secure and !std.ascii.eqlIgnoreCase(scheme, "ws")) return error.InvalidUrl;
    if (opts.url.len > Net.max_url or !validValue(opts.url) or std.mem.indexOfScalar(u8, opts.url, ' ') != null) return error.InvalidUrl;
    const uri = std.Uri.parse(opts.url) catch return error.InvalidUrl;
    if (uri.host == null) return error.InvalidUrl;
    if (opts.headers.len > Net.max_headers) return error.InvalidHeader;
    for (opts.headers) |h| if (!validToken(h.name) or !validValue(h.value) or isOwnHeader(h.name)) return error.InvalidHeader;
    for (opts.protocols) |p| if (!validToken(p)) return error.InvalidHeader;
    const io = net.io orelse return error.NoIo;
    if (builtin.single_threaded) return error.NoIo;
    const gpa = net.gpa;
    const http_scheme = if (secure) "https" else "http";
    var size: usize = http_scheme.len + opts.url.len - colon;
    for (opts.headers) |h| size += h.name.len + h.value.len;
    for (opts.protocols) |p| size += p.len + 2;
    const owned = try gpa.alloc(u8, size);
    errdefer gpa.free(owned);
    const headers = try gpa.alloc(Net.Header, opts.headers.len);
    errdefer gpa.free(headers);
    const asked = try gpa.alloc([]const u8, opts.protocols.len);
    errdefer gpa.free(asked);
    var at: usize = 0;
    const url = owned[0 .. http_scheme.len + opts.url.len - colon];
    @memcpy(url[0..http_scheme.len], http_scheme);
    @memcpy(url[http_scheme.len..], opts.url[colon..]);
    at = url.len;
    for (headers, opts.headers) |*to, from| {
        to.* = .{ .name = put(owned, &at, from.name), .value = put(owned, &at, from.value) };
    }
    const joined_start = at;
    for (asked, opts.protocols, 0..) |*to, p, i| {
        if (i > 0) _ = put(owned, &at, ", ");
        to.* = put(owned, &at, p);
    }
    const sk = try gpa.create(Socket);
    errdefer gpa.destroy(sk);
    sk.* = .{
        .net = net,
        .id = 0, // under the mutex, below
        .owned = owned,
        .url = url,
        .headers = headers,
        .protocols = owned[joined_start..at],
        .asked = asked,
        .max_message = opts.max_message,
        .max_unread = @max(opts.max_unread, opts.max_message, 1),
        .connect_ms = opts.connect_ms,
        .close_ms = opts.close_ms,
        .started_ms = now_ms,
    };
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    if (net.web_sockets.items.len >= max_sockets) return error.TooManyRequests;
    try net.web_sockets.ensureUnusedCapacity(gpa, 1);
    if (net.client == null) net.client = .{ .allocator = gpa, .io = io, .read_buffer_size = Net.max_head_bytes };
    net.group.concurrent(io, watch, .{sk}) catch return error.NoIo;
    if (net.next_id == 0) net.next_id = 1;
    sk.id = net.next_id;
    net.next_id +%= 1;
    net.web_sockets.appendAssumeCapacity(sk);
    return sk.id;
}

fn put(buf: []u8, at: *usize, s: []const u8) []const u8 {
    @memcpy(buf[at.*..][0..s.len], s);
    at.* += s.len;
    return buf[at.* - s.len .. at.*];
}

/// The socket `id`, under the mutex.
fn find(net: *Net, id: u32) ?*Socket {
    for (net.web_sockets.items) |sk| if (sk.id == id) return sk;
    return null;
}

/// Sends a message on an open socket: text checked as UTF-8.
pub fn send(net: *Net, id: u32, kind: Message, bytes: []const u8) SendError!void {
    const io = net.io orelse return error.NotOpen;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    const sk = find(net, id) orelse return error.NotOpen;
    if (sk.state != .open) return error.NotOpen;
    if (kind == .text and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidText;
    if (bytes.len > sk.max_message or sk.outbox.items.len + bytes.len > sk.max_unread) return error.TooLarge;
    try sk.queueFrame(if (kind == .text) .text else .binary, bytes);
}

/// Closes socket `id` with `code` and `reason` (cut to fit) at `now_ms`;
/// still connecting, it's dropped. Its `closed` event follows.
pub fn close(net: *Net, id: u32, code: u16, reason: []const u8, now_ms: i64) void {
    const io = net.io orelse return;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    const sk = find(net, id) orelse return;
    switch (sk.state) {
        .connecting => {
            sk.dropped = true;
            sk.stop.set(io);
        },
        .open => {
            var buf: [125]u8 = undefined;
            // 1005, 1006, 1015 and the rest mayn't be sent (§7.4.1); the
            // reason must be UTF-8 (§5.5.1).
            const sent: u16 = if (ws.validCode(code)) code else 1000;
            const why = if (std.unicode.utf8ValidateSlice(reason)) reason else "";
            sk.queueFrame(.close, ws.closePayload(&buf, sent, why)) catch {
                sk.err = error.OutOfMemory;
                sk.stop.set(io);
                return;
            };
            sk.close_sent = true;
            sk.state = .closing;
            sk.close_due = now_ms + sk.close_ms;
        },
        .closing, .ended => {},
    }
}

/// The sockets' events since the last call, oldest first within each
/// socket, a socket's after another's, copied into
/// `arena`: all or none on out of memory. A socket whose `closed` is
/// taken is gone.
pub fn take(net: *Net, arena: std.mem.Allocator) error{OutOfMemory}![]const Event {
    const io = net.io orelse return &.{};
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    var n: usize = 0;
    for (net.web_sockets.items) |sk| n += sk.inbox.items.len + @intFromBool(sk.closed != null);
    if (n == 0) return &.{};
    const out = try arena.alloc(Event, n);
    var i: usize = 0;
    for (net.web_sockets.items) |sk| {
        for (sk.inbox.items) |q| {
            out[i] = try eventOf(arena, sk.id, q);
            i += 1;
        }
        if (sk.closed) |q| {
            out[i] = try eventOf(arena, sk.id, q);
            i += 1;
        }
    }
    var k: usize = 0;
    while (k < net.web_sockets.items.len) {
        const sk = net.web_sockets.items[k];
        for (sk.inbox.items) |q| net.gpa.free(q.data);
        sk.inbox.clearRetainingCapacity();
        sk.unread = 0;
        sk.cond.broadcast(io);
        if (sk.closed != null) {
            _ = net.web_sockets.orderedRemove(k);
            sk.destroy();
        } else k += 1;
    }
    return out;
}

fn eventOf(arena: std.mem.Allocator, id: u32, q: Queued) error{OutOfMemory}!Event {
    const data = try arena.dupe(u8, q.data);
    return .{ .id = id, .kind = q.kind, .data = if (q.kind == .open) "" else data, .protocol = if (q.kind == .open) data else "", .code = q.code, .err = q.err };
}

/// Ends sockets past a deadline at `now_ms`: connecting past
/// `connect_ms`, closing past `close_ms`. The next deadline.
pub fn poll(net: *Net, now_ms: i64) ?i64 {
    const io = net.io orelse return null;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    var next: ?i64 = null;
    for (net.web_sockets.items) |sk| {
        const due: i64 = switch (sk.state) {
            .connecting => sk.started_ms + (sk.connect_ms orelse continue),
            .closing => sk.close_due orelse blk: {
                sk.close_due = now_ms + sk.close_ms; // the server's close, echoed
                break :blk sk.close_due.?;
            },
            .open, .ended => continue,
        };
        if (now_ms >= due) {
            sk.timed_out.store(true, .release);
            sk.stop.set(io);
        } else next = if (next) |x| @min(x, due) else due;
    }
    return next;
}

/// Whether events wait to be taken.
pub fn answered(net: *Net) bool {
    const io = net.io orelse return false;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    return answeredLocked(net);
}

/// `answered` with the mutex held (`Net.answered`).
pub fn answeredLocked(net: *Net) bool {
    for (net.web_sockets.items) |sk| if (sk.inbox.items.len > 0 or sk.closed != null) return true;
    return false;
}

/// Ends every socket (`Net.release`, with the mutex not held): their
/// tasks are in `Net.group`, which it awaits next.
pub fn release(net: *Net) void {
    const io = net.io orelse return;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    for (net.web_sockets.items) |sk| sk.stop.set(io);
}

/// Frees what's left (`Net.deinit`, after `release`).
pub fn deinit(net: *Net) void {
    for (net.web_sockets.items) |sk| sk.destroy();
    net.web_sockets.deinit(net.gpa);
}

/// A socket's watchdog: the work, ended when the socket stops; then its
/// `closed` event.
fn watch(sk: *Socket) void {
    const net = sk.net;
    const io = net.io.?;
    var work = io.concurrent(talk, .{sk}) catch {
        log.info("socket {d}: no thread to run it on", .{sk.id});
        end(sk, error.Network);
        return;
    };
    sk.stop.waitUncancelable(io);
    const outcome = work.cancel(io);
    end(sk, if (sk.timed_out.load(.acquire)) error.Timeout else if (outcome) |_| null else |e| e);
}

/// Queues the `closed` event; nothing touches `sk` after.
fn end(sk: *Socket, outcome: ?Error) void {
    const net = sk.net;
    const io = net.io.?;
    const id = sk.id;
    {
        net.mutex.lockUncancelable(io);
        defer net.mutex.unlock(io);
        sk.state = .ended;
        // The server's close heard: clean, whatever the connection did.
        const err: ?Error = sk.err orelse if (sk.close_heard or sk.dropped) null else outcome orelse error.Network;
        const code = sk.peer_code orelse sk.fail_code;
        // Its reason dropped on out of memory, never the event.
        const reason: []u8 = net.gpa.dupe(u8, sk.peer_reason[0..sk.peer_reason_len]) catch &.{};
        sk.closed = .{ .kind = .closed, .data = reason, .code = code, .err = err };
        if (err) |e| log.info("socket {d} ended: {t}", .{ id, e });
    }
    if (net.waker) |w| w.wake();
}

/// The connection, the handshake, then reading beside writing.
fn talk(sk: *Socket) Error!void {
    const net = sk.net;
    const io = net.io.?;
    const gpa = net.gpa;
    defer sk.stop.set(io);
    const client = &net.client.?;
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const key = ws.key(nonce);
    var extra: std.ArrayList(Net.Header) = .empty;
    defer extra.deinit(gpa);
    try extra.appendSlice(gpa, &.{
        .{ .name = "Upgrade", .value = "websocket" },
        .{ .name = "Sec-WebSocket-Key", .value = &key },
        .{ .name = "Sec-WebSocket-Version", .value = "13" },
    });
    if (sk.protocols.len > 0) try extra.append(gpa, .{ .name = "Sec-WebSocket-Protocol", .value = sk.protocols });
    var user_agent: ?[]const u8 = null;
    for (sk.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) user_agent = h.value else try extra.append(gpa, h);
    }
    const uri = std.Uri.parse(sk.url) catch return error.Refused;
    const lone = Net.isHttps(uri) and !Net.caLoaded(client, io);
    if (lone) net.ca_mutex.lock(io) catch return error.Network;
    var req = client.request(.GET, uri, .{
        .redirect_behavior = .not_allowed,
        // Kept open past the head: it becomes the socket.
        .keep_alive = true,
        .headers = .{
            .connection = .{ .override = "Upgrade" },
            .accept_encoding = .omit,
            .authorization = .omit,
            .user_agent = if (user_agent) |ua| .{ .override = ua } else .default,
        },
        .extra_headers = extra.items,
    }) catch |err| {
        if (lone) net.ca_mutex.unlock(io);
        return switch (Net.connectError(err)) {
            error.Tls => error.Tls,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Network,
        };
    };
    if (lone) net.ca_mutex.unlock(io);
    defer {
        // Never back in the pool: it spoke WebSocket.
        if (req.connection) |c| c.closing = true;
        req.deinit();
    }
    req.sendBodiless() catch return error.Network;
    const bytes = req.reader.receiveHead() catch |err| return switch (err) {
        error.HttpHeadersOversize => error.Refused,
        else => error.Network,
    };
    const head = http.Client.Response.Head.parse(bytes) catch return error.Refused;
    if (head.status != .switching_protocols) return error.Refused;
    var upgrade = false;
    var connection = false;
    var accepted = false;
    var protocol: []const u8 = "";
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "upgrade")) {
            upgrade = std.ascii.eqlIgnoreCase(std.mem.trim(u8, h.value, " \t"), "websocket");
        } else if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
            var tokens = std.mem.tokenizeAny(u8, h.value, ", \t");
            while (tokens.next()) |t| if (std.ascii.eqlIgnoreCase(t, "upgrade")) {
                connection = true;
            };
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept")) {
            accepted = ws.accepts(key, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-protocol")) {
            protocol = std.mem.trim(u8, h.value, " \t");
            const ours = for (sk.asked) |a| {
                if (std.mem.eql(u8, a, protocol)) break true;
            } else false;
            if (!ours) return error.Refused;
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-extensions")) {
            return error.Refused; // none asked (§4.1)
        }
    }
    if (!upgrade or !connection or !accepted) return error.Refused;
    const conn = req.connection.?;
    {
        const picked = try gpa.dupe(u8, protocol);
        net.mutex.lockUncancelable(io);
        defer net.mutex.unlock(io);
        // Closed, timed out or released meanwhile: never open.
        if (sk.stop.isSet()) {
            gpa.free(picked);
            return error.Network;
        }
        sk.inbox.append(gpa, .{ .kind = .open, .data = picked }) catch |err| {
            gpa.free(picked);
            return err;
        };
        if (sk.state == .connecting) sk.state = .open;
    }
    if (net.waker) |w| w.wake();
    var reading = io.concurrent(readLoop, .{ sk, conn }) catch return error.Network;
    defer _ = reading.cancel(io) catch {};
    try writeLoop(sk, conn);
    try reading.await(io);
}

/// Writes what frames and the reader queue, until the reader is done
/// and nothing is left.
fn writeLoop(sk: *Socket, conn: *http.Client.Connection) Error!void {
    const net = sk.net;
    const io = net.io.?;
    var local: std.ArrayList(u8) = .empty;
    defer local.deinit(net.gpa);
    while (true) {
        {
            net.mutex.lockUncancelable(io);
            defer net.mutex.unlock(io);
            while (sk.outbox.items.len == 0 and !sk.reader_done) sk.cond.wait(io, &net.mutex) catch return error.Network;
            if (sk.outbox.items.len == 0) return;
            std.mem.swap(std.ArrayList(u8), &local, &sk.outbox);
            sk.pong_queued = false;
        }
        {
            const tls = conn.protocol == .tls;
            if (tls) try lockTls(sk);
            defer if (tls) sk.tls.unlock(io);
            conn.writer().writeAll(local.items) catch return error.Network;
            conn.flush() catch return error.Network;
        }
        local.clearRetainingCapacity();
    }
}

/// Reads frames until the server ends the connection or breaks the
/// protocol (closed with its code).
fn readLoop(sk: *Socket, conn: *http.Client.Connection) Error!void {
    const net = sk.net;
    const io = net.io.?;
    const gpa = net.gpa;
    var rd: ws.Reader = .{ .max_message = sk.max_message };
    defer rd.deinit(gpa);
    defer {
        net.mutex.lockUncancelable(io);
        sk.reader_done = true;
        sk.cond.broadcast(io);
        net.mutex.unlock(io);
    }
    const r = conn.reader();
    while (true) {
        {
            net.mutex.lockUncancelable(io);
            defer net.mutex.unlock(io);
            while (sk.unread >= sk.max_unread) sk.cond.wait(io, &net.mutex) catch return error.Network;
        }
        const got = (if (conn.protocol == .tls) peekTls(sk, conn) else r.peekGreedy(1)) catch |err| return switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => error.Network,
            error.Canceled => error.Network,
        };
        var in: []const u8 = got;
        defer r.toss(got.len - in.len);
        while (true) {
            const ev = rd.next(gpa, &in) catch |err| switch (err) {
                error.Failed => return fail(sk, rd.failure.?),
                error.OutOfMemory => return error.OutOfMemory,
            } orelse break;
            try heard(sk, ev);
            // One read may hold many messages: stop at the cap, the rest
            // left in the buffer until frames take what waits.
            net.mutex.lockUncancelable(io);
            const full = sk.unread >= sk.max_unread;
            net.mutex.unlock(io);
            if (full) break;
        }
    }
}

fn lockTls(sk: *Socket) Error!void {
    sk.tls.lock(sk.net.io.?) catch return error.Network;
}

/// A `wss:` connection's next plaintext: a whole record waited for on
/// the raw socket (only the reader reads it), then decrypted under the
/// TLS lock, one record a time (std's TLS reader reads one a call).
fn peekTls(sk: *Socket, conn: *http.Client.Connection) (Io.Reader.Error || Io.Cancelable)![]u8 {
    const r = conn.reader();
    const raw = &conn.stream_reader.interface;
    while (r.bufferedLen() == 0) {
        const head = try raw.peek(5);
        const whole = 5 + @as(usize, std.mem.readInt(u16, head[3..5], .big));
        // One too big for the buffer: TLS refuses it.
        if (whole <= raw.buffer.len) _ = try raw.peek(whole);
        try sk.tls.lock(sk.net.io.?);
        defer sk.tls.unlock(sk.net.io.?);
        try r.fillMore();
    }
    return r.buffered();
}

/// The server broke the protocol: close with `why`, then drop it once
/// the close is written.
fn fail(sk: *Socket, why: ws.Failure) Error!void {
    const net = sk.net;
    net.mutex.lockUncancelable(net.io.?);
    defer net.mutex.unlock(net.io.?);
    sk.err = error.Protocol;
    sk.fail_code = @backingInt(why);
    if (!sk.close_sent) {
        var buf: [125]u8 = undefined;
        try sk.queueFrame(.close, ws.closePayload(&buf, @backingInt(why), ""));
        sk.close_sent = true;
    }
    sk.state = .closing;
    // So `poll` starts the close's deadline, the writer maybe blocked.
    if (net.waker) |w| w.wake();
}

fn heard(sk: *Socket, ev: ws.Event) Error!void {
    const net = sk.net;
    const io = net.io.?;
    switch (ev) {
        .text, .binary => |bytes| {
            const copy = try net.gpa.dupe(u8, bytes);
            {
                net.mutex.lockUncancelable(io);
                defer net.mutex.unlock(io);
                sk.inbox.append(net.gpa, .{ .kind = if (ev == .text) .text else .binary, .data = copy }) catch |err| {
                    net.gpa.free(copy);
                    return err;
                };
                // Each message costs its record too: empty ones count.
                sk.unread += copy.len + @sizeOf(Queued);
            }
            if (net.waker) |w| w.wake();
        },
        .ping => |bytes| {
            net.mutex.lockUncancelable(io);
            defer net.mutex.unlock(io);
            // A pong while what waits to be written stays within
            // `max_unread`, and one more past it (§5.5.2: every ping
            // answered, whatever the limit): a flood of pings to one that
            // doesn't read is answered by some (§5.5.3 allows it).
            if (!sk.close_sent and (!sk.pong_queued or sk.outbox.items.len + bytes.len + ws.max_head <= sk.max_unread)) {
                try sk.queueFrame(.pong, bytes);
                sk.pong_queued = true;
            }
        },
        .pong => {},
        .close => |c| {
            net.mutex.lockUncancelable(io);
            defer net.mutex.unlock(io);
            sk.close_heard = true;
            sk.peer_code = c.code;
            const n = @min(c.reason.len, sk.peer_reason.len);
            @memcpy(sk.peer_reason[0..n], c.reason[0..n]);
            sk.peer_reason_len = @intCast(n);
            if (!sk.close_sent) {
                // Echo its code (§5.5.1); the server ends the connection.
                var buf: [2]u8 = undefined;
                const payload: []const u8 = if (c.code) |code| blk: {
                    std.mem.writeInt(u16, &buf, code, .big);
                    break :blk &buf;
                } else "";
                try sk.queueFrame(.close, payload);
                sk.close_sent = true;
            }
            sk.state = .closing;
            // So `poll` starts the close's deadline.
            if (net.waker) |w| w.wake();
        },
    }
}

const testing = std.testing;
const TestServer = @import("test_server.zig");
const Waker = @import("../core/wake.zig");

const Harness = struct {
    net: Net,
    server: TestServer,
    arena: std.heap.ArenaAllocator,
    events: std.ArrayList(Event) = .empty,

    fn init() !Harness {
        var h: Harness = .{ .net = .init(testing.allocator), .server = try .start(testing.io), .arena = .init(testing.allocator) };
        h.net.io = testing.io;
        return h;
    }

    fn deinit(h: *Harness) void {
        h.net.deinit();
        h.server.stop();
        h.arena.deinit();
    }

    fn url(h: *const Harness, buf: []u8, path: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "ws://127.0.0.1:{d}{s}", .{ h.server.port(), path }) catch unreachable;
    }

    /// Takes events (polling at `now_ms`) until one of `kind` came, at
    /// most 5 s real time.
    fn waitFor(h: *Harness, kind: Kind, now_ms: i64) !Event {
        for (0..5000) |_| {
            _ = poll(&h.net, now_ms);
            for (try take(&h.net, h.arena.allocator())) |e| {
                try h.events.append(h.arena.allocator(), e);
                if (e.kind == kind) return e;
            }
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimedOut;
    }

    /// Accepts the handshake and answers it: its head, and the conn.
    fn accept(h: *Harness, extra: []const u8) !struct { *TestServer.Conn, []const u8 } {
        const c = try h.server.accept();
        errdefer TestServer.done(c);
        const head = try h.arena.allocator().dupe(u8, try TestServer.upgrade(c, extra));
        return .{ c, head };
    }
};

/// Test helper: reads one client frame from `c`, unmasked, into `out`.
fn readClientFrame(c: *TestServer.Conn, out: []u8) !struct { u8, []const u8 } {
    const r = &c.reader.interface;
    const head = try r.takeArray(2);
    try testing.expect(head[1] & 0x80 != 0); // clients mask
    var len: usize = head[1] & 0x7f;
    if (len == 126) len = try r.takeInt(u16, .big) else if (len == 127) len = @intCast(try r.takeInt(u64, .big));
    const mask = try r.takeArray(4);
    const body = out[0..len];
    try r.readSliceAll(body);
    for (body, 0..) |*b, i| b.* ^= mask[i % 4];
    return .{ head[0], body };
}

/// Test helper: a server frame.
fn frame(out: []u8, b0: u8, payload: []const u8) []const u8 {
    out[0] = b0;
    out[1] = @intCast(payload.len);
    @memcpy(out[2..][0..payload.len], payload);
    return out[0 .. 2 + payload.len];
}

test "#804: the handshake asks to upgrade with a key, protocols and headers; messages both ways; a ping answered; a clean close" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    const id = try open(&h.net, .{
        .url = h.url(&ub, "/chat"),
        .headers = &.{.{ .name = "X-Test", .value = "1" }},
        .protocols = &.{ "chat.v2", "chat.v1" },
    }, 0);
    try testing.expectError(error.NotOpen, send(&h.net, id, .text, "early"));
    const c, const head = try h.accept("Sec-WebSocket-Protocol: chat.v1\r\n");
    defer TestServer.done(c);
    try testing.expect(std.mem.startsWith(u8, head, "GET /chat HTTP/1.1\r\n"));
    try testing.expectEqualStrings("websocket", TestServer.headerOf(head, "upgrade").?);
    try testing.expectEqualStrings("Upgrade", TestServer.headerOf(head, "connection").?);
    try testing.expectEqualStrings("13", TestServer.headerOf(head, "sec-websocket-version").?);
    try testing.expectEqualStrings("chat.v2, chat.v1", TestServer.headerOf(head, "sec-websocket-protocol").?);
    try testing.expectEqualStrings("1", TestServer.headerOf(head, "x-test").?);
    try testing.expectEqual(24, TestServer.headerOf(head, "sec-websocket-key").?.len);
    const opened = try h.waitFor(.open, 0);
    try testing.expectEqual(id, opened.id);
    try testing.expectEqualStrings("chat.v1", opened.protocol);
    try send(&h.net, id, .text, "hello");
    try testing.expectError(error.InvalidText, send(&h.net, id, .text, "\xff"));
    var fb: [200]u8 = undefined;
    const b0, const body = try readClientFrame(c, &fb);
    try testing.expectEqual(0x81, b0);
    try testing.expectEqualStrings("hello", body);
    var sb: [200]u8 = undefined;
    try c.send(frame(&sb, 0x01, "wor"));
    try c.send(frame(&sb, 0x89, "pi")); // a ping between fragments
    try c.send(frame(&sb, 0x80, "ld"));
    const pong_b0, const pong = try readClientFrame(c, &fb);
    try testing.expectEqual(0x8a, pong_b0);
    try testing.expectEqualStrings("pi", pong);
    const msg = try h.waitFor(.text, 0);
    try testing.expectEqualStrings("world", msg.data);
    close(&h.net, id, 1000, "done", 0);
    try testing.expectError(error.NotOpen, send(&h.net, id, .text, "late"));
    const close_b0, const close_body = try readClientFrame(c, &fb);
    try testing.expectEqual(0x88, close_b0);
    try testing.expectEqualSlices(u8, "\x03\xe8done", close_body);
    try c.send(frame(&sb, 0x88, "\x03\xe8"));
    c.close();
    const closed = try h.waitFor(.closed, 0);
    try testing.expectEqual(@as(?u16, 1000), closed.code);
    try testing.expectEqual(@as(?Error, null), closed.err);
    try testing.expectError(error.NotOpen, send(&h.net, id, .text, "gone"));
    try testing.expect(!answered(&h.net));
}

test "#804: the server closes first: its close echoed, its code heard" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    _ = try open(&h.net, .{ .url = h.url(&ub, "/") }, 0);
    const c, _ = try h.accept("");
    defer TestServer.done(c);
    _ = try h.waitFor(.open, 0);
    var sb: [64]u8 = undefined;
    try c.send(frame(&sb, 0x88, "\x03\xe9bye"));
    var fb: [200]u8 = undefined;
    const b0, const body = try readClientFrame(c, &fb);
    try testing.expectEqual(0x88, b0);
    try testing.expectEqualSlices(u8, "\x03\xe9", body);
    c.close();
    const closed = try h.waitFor(.closed, 0);
    try testing.expectEqual(@as(?u16, 1001), closed.code);
    try testing.expectEqualStrings("bye", closed.data);
    try testing.expectEqual(@as(?Error, null), closed.err);
}

test "#804: invalid text and an oversize message: closed with 1007 and 1009, then dropped" {
    if (builtin.single_threaded) return error.SkipZigTest;
    for ([_]struct { []const u8, []const u8 }{ .{ "\x81\x02\xc3\x28", "\x03\xef" }, .{ "\x82\x09123456789", "\x03\xf1" } }) |case| {
        var h: Harness = try .init();
        defer h.deinit();
        var ub: [64]u8 = undefined;
        _ = try open(&h.net, .{ .url = h.url(&ub, "/"), .max_message = 8, .max_unread = 8 }, 0);
        const c, _ = try h.accept("");
        defer TestServer.done(c);
        _ = try h.waitFor(.open, 0);
        try c.send(case[0]);
        var fb: [200]u8 = undefined;
        const b0, const body = try readClientFrame(c, &fb);
        try testing.expectEqual(0x88, b0);
        try testing.expectEqualSlices(u8, case[1], body[0..2]);
        const closed = try h.waitFor(.closed, 0);
        try testing.expectEqual(@as(?Error, error.Protocol), closed.err);
        try testing.expectEqual(@as(?u16, std.mem.readInt(u16, case[1][0..2], .big)), closed.code);
    }
}

test "#804: a server that never answers our close is dropped after close_ms; one that never connects after connect_ms" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    const id = try open(&h.net, .{ .url = h.url(&ub, "/"), .close_ms = 100 }, 0);
    const c, _ = try h.accept("");
    defer TestServer.done(c);
    _ = try h.waitFor(.open, 0);
    close(&h.net, id, 1000, "", 10);
    var fb: [200]u8 = undefined;
    _ = try readClientFrame(c, &fb); // its close, never answered
    try testing.expectEqual(@as(?i64, 110), poll(&h.net, 50));
    const closed = try h.waitFor(.closed, 111);
    try testing.expectEqual(@as(?Error, error.Timeout), closed.err);
    // Never upgraded: the head never comes.
    const id2 = try open(&h.net, .{ .url = h.url(&ub, "/"), .connect_ms = 100 }, 1000);
    const c2 = try h.server.accept();
    defer TestServer.done(c2);
    _ = try c2.readRequest();
    const gone = try h.waitFor(.closed, 1101);
    try testing.expectEqual(id2, gone.id);
    try testing.expectEqual(@as(?Error, error.Timeout), gone.err);
}

test "#804: a handshake that isn't one is refused" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const answers = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: nope\r\n\r\n",
    };
    for (answers) |a| {
        var h: Harness = try .init();
        defer h.deinit();
        var ub: [64]u8 = undefined;
        _ = try open(&h.net, .{ .url = h.url(&ub, "/") }, 0);
        const c = try h.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send(a);
        const closed = try h.waitFor(.closed, 0);
        try testing.expectEqual(@as(?Error, error.Refused), closed.err);
    }
    // A protocol not asked for, an extension not asked for.
    for ([_][]const u8{ "Sec-WebSocket-Protocol: other\r\n", "Sec-WebSocket-Extensions: permessage-deflate\r\n" }) |extra| {
        var h: Harness = try .init();
        defer h.deinit();
        var ub: [64]u8 = undefined;
        _ = try open(&h.net, .{ .url = h.url(&ub, "/"), .protocols = &.{"chat"} }, 0);
        const c, _ = try h.accept(extra);
        defer TestServer.done(c);
        const closed = try h.waitFor(.closed, 0);
        try testing.expectEqual(@as(?Error, error.Refused), closed.err);
    }
}

test "#804: what open refuses" {
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = testing.io;
    try testing.expectError(error.InvalidUrl, open(&net, .{ .url = "http://example.org/" }, 0));
    try testing.expectError(error.InvalidUrl, open(&net, .{ .url = "ws://exa mple/" }, 0));
    try testing.expectError(error.InvalidHeader, open(&net, .{ .url = "ws://127.0.0.1:1/", .headers = &.{.{ .name = "Sec-WebSocket-Key", .value = "x" }} }, 0));
    try testing.expectError(error.InvalidHeader, open(&net, .{ .url = "ws://127.0.0.1:1/", .protocols = &.{"a b"} }, 0));
    var none: Net = .init(testing.allocator);
    defer none.deinit();
    try testing.expectError(error.NoIo, open(&none, .{ .url = "ws://127.0.0.1:1/" }, 0));
}

test "#804: review: close codes that mayn't be sent are 1000, a reason not UTF-8 dropped; an open socket keeps Net busy; ids skip 0; User-Agent once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    h.net.next_id = std.math.maxInt(u32);
    const first = try open(&h.net, .{ .url = h.url(&ub, "/"), .headers = &.{.{ .name = "User-Agent", .value = "app/1" }} }, 0);
    const c, const head = try h.accept("");
    defer TestServer.done(c);
    var lower: [1024]u8 = undefined;
    try testing.expectEqual(1, std.mem.count(u8, std.ascii.lowerString(&lower, head[0..@min(head.len, lower.len)]), "user-agent:"));
    try testing.expectEqualStrings("app/1", TestServer.headerOf(head, "user-agent").?);
    _ = try h.waitFor(.open, 0);
    try testing.expect(Net.busy(&h.net));
    close(&h.net, first, 1005, "\xff", 0);
    var fb: [200]u8 = undefined;
    const b0, const body = try readClientFrame(c, &fb);
    try testing.expectEqual(0x88, b0);
    try testing.expectEqualSlices(u8, "\x03\xe8", body);
    c.close();
    _ = try h.waitFor(.closed, 0);
    try testing.expect(!Net.busy(&h.net));
    // The id after the largest isn't 0.
    const second = try open(&h.net, .{ .url = h.url(&ub, "/"), .connect_ms = null }, 0);
    try testing.expect(second != 0);
    const c2 = try h.server.accept();
    defer TestServer.done(c2);
    _ = try c2.readRequest();
    // Closed while connecting: the app's doing, no error.
    close(&h.net, second, 1000, "", 0);
    const gone = try h.waitFor(.closed, 0);
    try testing.expectEqual(@as(?Error, null), gone.err);
}

test "#804: review: released while connecting to a server that never answers, it ends" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    var ub: [64]u8 = undefined;
    _ = try open(&h.net, .{ .url = h.url(&ub, "/"), .connect_ms = null }, 0);
    const c = try h.server.accept();
    _ = try c.readRequest();
    h.net.release();
    TestServer.done(c);
    h.deinit();
}

test "#804: review: a flood of empty messages pauses reading too" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    _ = try open(&h.net, .{ .url = h.url(&ub, "/"), .max_message = 16, .max_unread = 16 }, 0);
    const c, _ = try h.accept("");
    defer TestServer.done(c);
    _ = try h.waitFor(.open, 0);
    // All in one write, so one read may hold them all.
    var all: [400]u8 = undefined;
    for (0..200) |i| all[i * 2 ..][0..2].* = .{ 0x81, 0 };
    try c.send(&all);
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    h.net.mutex.lockUncancelable(testing.io);
    defer h.net.mutex.unlock(testing.io);
    try testing.expect(h.net.web_sockets.items[0].inbox.items.len <= 1);
}

test "#804: review: a connect timed out is settled: its closed is in before a stepped frame is built" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    _ = try open(&h.net, .{ .url = h.url(&ub, "/"), .connect_ms = 100 }, 0);
    const c = try h.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    _ = poll(&h.net, 101);
    h.net.settle();
    try testing.expect(answered(&h.net));
}

test "#804: review: max_unread 0 with max_message 0 still reads empty messages" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    _ = try open(&h.net, .{ .url = h.url(&ub, "/"), .max_message = 0, .max_unread = 0 }, 0);
    const c, _ = try h.accept("");
    defer TestServer.done(c);
    _ = try h.waitFor(.open, 0);
    try c.send(&.{ 0x81, 0x00 });
    try testing.expectEqualStrings("", (try h.waitFor(.text, 0)).data);
}

test "#804: review: closed while its handshake's answer is being taken: no open event" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    _ = try open(&h.net, .{ .url = h.url(&ub, "/"), .connect_ms = null }, 0);
    const sk = h.net.web_sockets.items[0];
    {
        // The task waits for the mutex past the handshake; `close` runs first.
        h.net.mutex.lockUncancelable(testing.io);
        defer h.net.mutex.unlock(testing.io);
        const c, _ = try h.accept("");
        defer TestServer.done(c);
        try testing.io.sleep(.fromMilliseconds(100), .awake);
        sk.dropped = true;
        sk.stop.set(testing.io);
    }
    const gone = try h.waitFor(.closed, 0);
    try testing.expectEqual(@as(?Error, null), gone.err);
    for (h.events.items) |e| try testing.expect(e.kind != .open);
}

test "#804: review: a protocol failure while the writer is blocked wakes the loop" {
    if (builtin.single_threaded) return error.SkipZigTest;
    // The waker outlives the harness: its cleanup joins the tasks that wake it.
    var waker: Waker = .init();
    defer waker.deinit();
    var h: Harness = try .init();
    defer h.deinit();
    h.net.waker = &waker;
    var ub: [64]u8 = undefined;
    const id = try open(&h.net, .{ .url = h.url(&ub, "/"), .max_message = 1 << 16, .max_unread = 1 << 16 }, 0);
    const c, _ = try h.accept("");
    defer TestServer.done(c);
    _ = try h.waitFor(.open, 0);
    // The server reads nothing: send until the writer blocks.
    const big = try testing.allocator.alloc(u8, 1 << 16);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    var refused: u32 = 0;
    while (refused < 300) {
        if (send(&h.net, id, .binary, big)) |_| {
            refused = 0;
        } else |_| {
            refused += 1;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    _ = waker.take();
    try c.send(&.{ 0x83, 0x00 }); // a reserved opcode
    for (0..5000) |_| {
        h.net.mutex.lockUncancelable(testing.io);
        const state = h.net.web_sockets.items[0].state;
        const woken = waker.requested.load(.acquire);
        h.net.mutex.unlock(testing.io);
        if (state != .open) {
            // Past `.closing` already when this looks late: woken all the same.
            try testing.expect(state == .closing or state == .ended);
            try testing.expect(woken);
            break;
        }
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
}

test "#804: review: an empty ping is answered even when max_unread is max_message" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Harness = try .init();
    defer h.deinit();
    var ub: [64]u8 = undefined;
    _ = try open(&h.net, .{ .url = h.url(&ub, "/"), .max_message = 8, .max_unread = 8 }, 0);
    const c, _ = try h.accept("");
    defer TestServer.done(c);
    _ = try h.waitFor(.open, 0);
    try c.send(&.{ 0x89, 0x00 });
    try c.send(&.{ 0x88, 0x02, 0x03, 0xe8 });
    var fb: [200]u8 = undefined;
    const b0, _ = try readClientFrame(c, &fb);
    try testing.expectEqual(0x8a, b0);
}
