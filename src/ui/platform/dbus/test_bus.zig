// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Test-only: the bus's side of a connection, for tests that play the
//! bus (or a peer on it) over a socket pair or a listening socket. The
//! server half of SASL EXTERNAL, then Hello answered with `:1.42`; what
//! is left is a `Connection` on the bus's end (blocking, no handshake of
//! its own) that a test drives with the calls an app makes.
//!
//! Spec: https://dbus.freedesktop.org/doc/dbus-specification.html
//! ("Authentication Protocol", "Message Bus Specification": Hello).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");

/// The guid the fake bus says in the handshake.
pub const guid = "0123456789abcdef0123456789abcdef";

/// Plays the bus on `fd`, a blocking stream socket a client is opening a
/// connection on: SASL (fds agreed if `agree_fds`), then Hello answered
/// with `:1.42` (any other first call is `TestNotHello`). The result owns
/// `fd` (`deinit` closes it); on failure `fd` is closed.
pub fn serve(gpa: std.mem.Allocator, fd: linux.fd_t, agree_fds: bool) !Connection {
    sasl(fd, agree_fds) catch |e| {
        _ = linux.close(fd);
        return e;
    };
    var bus: Connection = .{ .gpa = gpa, .fd = fd, .unix_fds = agree_fds, .guid = guid.* };
    errdefer bus.deinit();
    var hello = try waitMessage(&bus);
    defer hello.deinit(gpa);
    if (!isHello(hello.message)) return error.TestNotHello;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var w: wire.Writer = .init(gpa, &body);
    try w.string(":1.42");
    try bus.reply(hello.message, .{ .signature = "s", .bytes = body.items });
    return bus;
}

fn isHello(m: wire.Message) bool {
    const f = m.header.fields;
    return m.header.kind == .method_call and
        std.mem.eql(u8, f.destination orelse "", "org.freedesktop.DBus") and
        std.mem.eql(u8, f.path orelse "", "/org/freedesktop/DBus") and
        std.mem.eql(u8, f.interface orelse "", "org.freedesktop.DBus") and
        std.mem.eql(u8, f.member orelse "", "Hello") and
        f.signature.len == 0;
}

/// The next message on a blocking connection (the fake bus's end).
pub fn waitMessage(c: *Connection) !Connection.Received {
    while (true) {
        if (try c.next()) |m| return m;
        try c.receive();
    }
}

/// A listening Unix socket at the abstract name `name` (no file to clean
/// up); its address is `unix:abstract=<name>`. Caller closes it.
pub fn listenAbstract(name: []const u8) !linux.fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (name.len + 1 > addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[1..][0..name.len], name);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.TestSocket;
    const fd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + name.len);
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), len)) != .SUCCESS) return error.TestSocket;
    if (linux.errno(linux.listen(fd, 4)) != .SUCCESS) return error.TestSocket;
    return fd;
}

/// Accepts one client on `listener`, waiting at most 2 s: a worker whose
/// client never comes ends (`TestTimeout`). The caller closes the result.
pub fn accept(listener: linux.fd_t) !linux.fd_t {
    var fds = [_]linux.pollfd{.{ .fd = listener, .events = linux.POLL.IN, .revents = 0 }};
    const ready = linux.poll(&fds, 1, 2000);
    if (linux.errno(ready) != .SUCCESS) return error.TestSocket;
    if (ready == 0) return error.TestTimeout;
    const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.TestSocket;
    return @intCast(rc);
}

/// Reads one byte; `TestHungUp` at the end or on an error.
pub fn readByte(fd: linux.fd_t) !u8 {
    var b: [1]u8 = undefined;
    const rc = linux.read(fd, &b, 1);
    if (linux.errno(rc) != .SUCCESS or rc == 0) return error.TestHungUp;
    return b[0];
}

/// Writes all of `bytes`, blocking.
pub fn writeAll(fd: linux.fd_t, bytes: []const u8) !void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.write(fd, bytes[sent..].ptr, bytes.len - sent);
        if (linux.errno(rc) != .SUCCESS) return error.TestHungUp;
        sent += rc;
    }
}

/// The server's side of SASL EXTERNAL, a byte at a time so nothing past
/// BEGIN is read.
fn sasl(fd: linux.fd_t, agree_fds: bool) !void {
    if (try readByte(fd) != 0) return error.TestBadAuth;
    var line: [256]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const byte = try readByte(fd);
        if (byte != '\n') {
            if (len == line.len) return error.TestBadAuth;
            line[len] = byte;
            len += 1;
            continue;
        }
        const text = std.mem.trimEnd(u8, line[0..len], "\r");
        len = 0;
        if (std.mem.startsWith(u8, text, "AUTH EXTERNAL ")) {
            try writeAll(fd, "OK " ++ guid ++ "\r\n");
        } else if (std.mem.eql(u8, text, "NEGOTIATE_UNIX_FD")) {
            try writeAll(fd, if (agree_fds) "AGREE_UNIX_FD\r\n" else "ERROR\r\n");
        } else if (std.mem.eql(u8, text, "BEGIN")) {
            return;
        } else return error.TestBadAuth;
    }
}
