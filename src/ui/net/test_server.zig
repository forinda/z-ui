// SPDX-License-Identifier: MIT

//! Test-only: a fake HTTP server on 127.0.0.1, driven by the test's own
//! thread. The test starts a request (which runs on a worker), accepts
//! the connection here, reads what was asked and writes whatever bytes
//! it likes back: a well-formed answer, a slow one, a malformed head, a
//! body cut short, an upload read slowly (`readHead`, `discard`,
//! `smallReceive`). Nothing leaves the machine.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc9112 (HTTP/1.1 messages).

const std = @import("std");
const Io = std.Io;

const Server = @This();

io: Io,
listener: Io.net.Server,

/// Listens on a free port of 127.0.0.1.
pub fn start(io: Io) !Server {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    return .{ .io = io, .listener = try address.listen(io, .{ .reuse_address = true }) };
}

/// Gives connections accepted from now on a small receive buffer (4 KiB
/// asked, the kernel's least at most), so a client's upload waits on
/// the test's reads, not on the kernel's room. Linux only; elsewhere
/// nothing.
pub fn smallReceive(s: *Server) void {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        const size: i32 = 4096;
        _ = linux.setsockopt(s.listener.socket.handle, linux.SOL.SOCKET, linux.SO.RCVBUF, std.mem.asBytes(&size), @sizeOf(i32));
    }
}

pub fn stop(s: *Server) void {
    s.listener.deinit(s.io);
}

pub fn port(s: *const Server) u16 {
    return s.listener.socket.address.getPort();
}

/// `http://127.0.0.1:<port><path>` in `buf`.
pub fn url(s: *const Server, buf: []u8, path: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}{s}", .{ s.port(), path }) catch unreachable;
}

/// One connection accepted.
pub const Conn = struct {
    io: Io,
    stream: Io.net.Stream,
    in_buf: [16 * 1024]u8 = undefined,
    /// The last request's head, kept apart from its body.
    head_buf: [16 * 1024]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    closed: bool = false,

    /// Reads one request's head (and its body, by Content-Length, of any
    /// size: read in pieces and dropped) and returns the head's text,
    /// valid until the next read.
    pub fn readRequest(c: *Conn) ![]const u8 {
        const r = &c.reader.interface;
        var len: usize = 0;
        while (true) {
            try r.fill(len + 1);
            len += 1;
            const seen = r.buffered()[0..len];
            if (std.mem.endsWith(u8, seen, "\r\n\r\n")) break;
        }
        const head = r.buffered()[0..len];
        var body: usize = 0;
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length"))
                body = try std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10);
        }
        @memcpy(c.head_buf[0..len], r.buffered()[0..len]);
        r.toss(len);
        try r.discardAll(body);
        return c.head_buf[0..len];
    }

    /// Reads one request's head only, its body left unread (an upload
    /// the server is slow to take): the head's text, valid until the
    /// next read.
    pub fn readHead(c: *Conn) ![]const u8 {
        const r = &c.reader.interface;
        var len: usize = 0;
        while (true) {
            try r.fill(len + 1);
            len += 1;
            if (std.mem.endsWith(u8, r.buffered()[0..len], "\r\n\r\n")) break;
        }
        @memcpy(c.head_buf[0..len], r.buffered()[0..len]);
        r.toss(len);
        return c.head_buf[0..len];
    }

    /// Reads and drops `n` bytes (of a body `readHead` left).
    pub fn discard(c: *Conn, n: usize) !void {
        try c.reader.interface.discardAll(n);
    }

    /// Writes `bytes` as they are.
    pub fn send(c: *Conn, bytes: []const u8) !void {
        var buf: [256]u8 = undefined;
        var w = c.stream.writer(c.io, &buf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }

    /// Closes the connection; again, nothing.
    pub fn close(c: *Conn) void {
        if (c.closed) return;
        c.closed = true;
        c.stream.close(c.io);
    }
};

/// Reads a WebSocket handshake on `c` and answers it (`101`, the
/// accept key for its key, `extra` header lines): the request head.
pub fn upgrade(c: *Conn, extra: []const u8) ![]const u8 {
    const head = try c.readRequest();
    const k = headerOf(head, "sec-websocket-key") orelse return error.TestNoKey;
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(k);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var accept_b64: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&accept_b64, &sha.finalResult());
    var buf: [512]u8 = undefined;
    try c.send(try std.fmt.bufPrint(&buf, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n{s}\r\n", .{ &accept_b64, extra }));
    return head;
}

/// Waits for the next connection.
pub fn accept(s: *Server) !*Conn {
    const c = try std.testing.allocator.create(Conn);
    errdefer std.testing.allocator.destroy(c);
    c.* = .{ .io = s.io, .stream = try s.listener.accept(s.io) };
    c.reader = c.stream.reader(s.io, &c.in_buf);
    return c;
}

/// Closes and frees `c`.
pub fn done(c: *Conn) void {
    c.close();
    std.testing.allocator.destroy(c);
}

/// The value of header `name` in a request head, or null.
pub fn headerOf(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next(); // the request line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

test "a request whose body is bigger than the reader's buffer is read whole, its head kept" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const io = std.testing.io;
    var s: Server = try .start(io);
    defer s.stop();
    const body_len = 40 * 1024;
    const Client = struct {
        fn send(port_: u16) !void {
            const address: Io.net.IpAddress = .{ .ip4 = .loopback(port_) };
            var stream = try address.connect(io, .{ .mode = .stream });
            defer stream.close(io);
            var buf: [256]u8 = undefined;
            var w = stream.writer(io, &buf);
            try w.interface.print("PUT /up HTTP/1.1\r\nContent-Length: {d}\r\n\r\n", .{body_len});
            try w.interface.splatByteAll('x', body_len);
            try w.interface.writeAll("GET /next HTTP/1.1\r\n\r\n");
            try w.interface.flush();
        }
    };
    var client = try io.concurrent(Client.send, .{s.port()});
    defer _ = client.cancel(io) catch {};
    const c = try s.accept();
    defer done(c);
    const head = try c.readRequest();
    try std.testing.expect(std.mem.startsWith(u8, head, "PUT /up HTTP/1.1\r\n"));
    try std.testing.expectEqualStrings("40960", headerOf(head, "content-length").?);
    try std.testing.expect(std.mem.startsWith(u8, try c.readRequest(), "GET /next "));
}
