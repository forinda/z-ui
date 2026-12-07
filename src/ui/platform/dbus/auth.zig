// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The client side of D-Bus authentication: a SASL exchange of ASCII
//! lines ending in `\r\n`, before any message is sent.
//!
//! We speak one mechanism, EXTERNAL: the client says which uid it is and
//! the server checks it against the socket's peer credentials. The whole
//! client script is:
//!
//!     C: \0AUTH EXTERNAL 31303030    (the uid "1000", hex of its digits)
//!     S: OK 0123456789abcdef0123456789abcdef    (the server's guid)
//!     C: NEGOTIATE_UNIX_FD           (optional)
//!     S: AGREE_UNIX_FD               (or ERROR: no fd passing)
//!     C: BEGIN
//!
//! after which both sides speak the binary message protocol; the server's
//! first message may already sit in the same read as its last line.
//! `Auth` is that script as a state machine: fed received bytes, it says
//! what to send, so it is tested without sockets. `handshake` drives it
//! over a socket, by a deadline.
//!
//! Spec: https://dbus.freedesktop.org/doc/dbus-specification.html
//! ("Authentication Protocol", its client state diagram).
//!
//! Linux only (raw syscalls via std.os.linux).

const std = @import("std");
const linux = std.os.linux;

const Auth = @This();

/// The longest line we take from the server, `\r\n` included. The spec
/// sets no limit; dbus-daemon's is 16 KiB, but nothing a server says to
/// a client (a guid, a mechanism list, an error text) comes near this.
pub const max_line = 4096;

/// How authentication fails.
pub const Error = error{
    /// The server refused us (REJECTED, or ERROR to our AUTH).
    Rejected,
    /// A line we didn't expect where we were, DATA included.
    UnexpectedLine,
    /// A line over `max_line`, not ASCII, with a nul or a bare `\n`, or an
    /// OK without a 32-digit hex guid.
    Malformed,
};

/// What a `feed` asks of the caller.
pub const Step = struct {
    /// How many of the fed bytes were taken. Feed the rest again: they
    /// hold the server's next line, or after `done` the message stream.
    consumed: usize,
    /// Bytes to send now, borrowed from the `Auth`. Empty when nothing
    /// more can happen until more bytes come.
    send: []const u8,
    /// Authentication is over once `send` (BEGIN) is sent.
    done: bool = false,
};

state: enum { start, waiting_ok, waiting_agree, done } = .start,
negotiate_fds: bool,
/// "\0AUTH EXTERNAL " and the uid's hex: at most 10 digits, so 20 hex.
hello: [64]u8 = undefined,
hello_len: usize = 0,
/// The server's line so far.
line: [max_line]u8 = undefined,
line_len: usize = 0,
/// The server's guid, from its OK.
guid: [32]u8 = undefined,
/// Whether the server agreed to pass fds (only when we asked).
unix_fds: bool = false,

/// A machine authenticating as `uid`, asking to pass fds when
/// `negotiate_fds` (only on transports that can: Unix sockets).
pub fn init(uid: u32, negotiate_fds: bool) Auth {
    var a: Auth = .{ .negotiate_fds = negotiate_fds };
    var digits: [10]u8 = undefined;
    // A u32 has at most 10 digits, 20 in hex: both buffers fit.
    const decimal = std.fmt.bufPrint(&digits, "{d}", .{uid}) catch unreachable;
    a.hello_len = (std.fmt.bufPrint(&a.hello, "\x00AUTH EXTERNAL {x}\r\n", .{decimal}) catch unreachable).len;
    return a;
}

/// The first bytes to send: the nul byte and the AUTH line. Call once,
/// before `feed`. Borrowed from `a`.
pub fn start(a: *Auth) []const u8 {
    std.debug.assert(a.state == .start);
    a.state = .waiting_ok;
    return a.hello[0..a.hello_len];
}

/// Takes received `bytes` up to the end of the first complete line (or
/// all of them) and says what to send. Never call again after `done`.
/// After an error the machine is spent: drop the connection.
pub fn feed(a: *Auth, bytes: []const u8) Error!Step {
    std.debug.assert(a.state == .waiting_ok or a.state == .waiting_agree);
    for (bytes, 0..) |byte, i| {
        if (byte == '\n') {
            if (a.line_len == 0 or a.line[a.line_len - 1] != '\r') return error.Malformed;
            const line = a.line[0 .. a.line_len - 1];
            a.line_len = 0;
            var step = try a.reply(line);
            step.consumed = i + 1;
            return step;
        }
        // ASCII only, no nul past the client's first byte; `\r` only
        // before `\n`. Checked as bytes come, not when the line ends.
        if (byte == 0 or byte >= 0x80) return error.Malformed;
        if (a.line_len > 0 and a.line[a.line_len - 1] == '\r') return error.Malformed;
        // One byte stays for the `\n`.
        if (a.line_len == max_line - 1) return error.Malformed;
        a.line[a.line_len] = byte;
        a.line_len += 1;
    }
    return .{ .consumed = bytes.len, .send = "" };
}

/// What `handshake` gives back.
pub const Result = struct {
    /// The server's guid, 32 hex digits.
    guid: [32]u8,
    /// Whether fds may be passed on this connection.
    unix_fds: bool,
    /// Bytes received after the last line: the start of the message
    /// stream, in the caller's buffer.
    rest: []u8,
};

/// Authenticates over `fd`, a connected socket (blocking or not), as
/// this process's effective uid: the bus checks it against the socket's
/// peer credentials, which the kernel fills from the euid. Reads go into
/// `buf`; whatever followed the server's last line comes back as `rest`,
/// at the start of `buf`. A closed socket is `Disconnected`; a server
/// still not done at `deadline_ms` (`nowMs`) is `Timeout`.
pub fn handshake(fd: linux.fd_t, negotiate_fds: bool, buf: []u8, deadline_ms: i64) (Error || IoError)!Result {
    std.debug.assert(buf.len > 0);
    var a: Auth = .init(linux.geteuid(), negotiate_fds);
    try writeAll(fd, a.start(), deadline_ms);
    while (true) {
        const n = try readSome(fd, buf, deadline_ms);
        var used: usize = 0;
        while (used < n) {
            const step = try a.feed(buf[used..n]);
            used += step.consumed;
            try writeAll(fd, step.send, deadline_ms);
            if (step.done) {
                std.mem.copyForwards(u8, buf, buf[used..n]);
                return .{ .guid = a.guid, .unix_fds = a.unix_fds, .rest = buf[0 .. n - used] };
            }
        }
    }
}

/// What `handshake`'s reads and writes fail with: `Disconnected` when
/// the server hangs up, `Timeout` when it's too slow.
pub const IoError = error{ Disconnected, Timeout, Unexpected };

/// Monotonic milliseconds: the clock `handshake`'s deadline is on.
pub fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

/// Waits until `fd` is ready for `events` or `deadline_ms` passes
/// (`Timeout`). A hang-up or error counts as ready: the read or write
/// that follows says which.
fn waitFor(fd: linux.fd_t, events: i16, deadline_ms: i64) IoError!void {
    while (true) {
        const left = deadline_ms - nowMs();
        if (left <= 0) return error.Timeout;
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const rc = linux.poll(&fds, 1, @intCast(@min(left, std.math.maxInt(i32))));
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc > 0) return,
            .INTR => {},
            else => return error.Unexpected,
        }
    }
}

/// Answers one complete server line (without its `\r\n`).
fn reply(a: *Auth, line: []const u8) Error!Step {
    const space = std.mem.indexOfScalar(u8, line, ' ');
    const command = line[0 .. space orelse line.len];
    const args = if (space) |s| line[s + 1 ..] else "";
    switch (a.state) {
        .waiting_ok => {
            if (std.mem.eql(u8, command, "OK")) {
                if (args.len != a.guid.len) return error.Malformed;
                for (args) |c| if (!std.ascii.isHex(c)) return error.Malformed;
                @memcpy(&a.guid, args);
                if (!a.negotiate_fds) return a.finish();
                a.state = .waiting_agree;
                return .{ .consumed = 0, .send = "NEGOTIATE_UNIX_FD\r\n" };
            }
            // The spec's client answers ERROR with CANCEL and tries the
            // next mechanism; we have no other, so both end it here.
            if (std.mem.eql(u8, command, "REJECTED") or std.mem.eql(u8, command, "ERROR")) return error.Rejected;
            // DATA too: EXTERNAL got its initial response with AUTH and
            // has nothing to answer a challenge with. sd-bus sends an
            // empty DATA back; the spec's client cancels, which fails.
            return error.UnexpectedLine;
        },
        .waiting_agree => {
            if (std.mem.eql(u8, command, "AGREE_UNIX_FD")) {
                a.unix_fds = true;
                return a.finish();
            }
            // ERROR: no fd passing, but we're authenticated all the same.
            if (std.mem.eql(u8, command, "ERROR")) return a.finish();
            return error.UnexpectedLine;
        },
        .start, .done => unreachable, // feed asserts the state
    }
}

fn finish(a: *Auth) Step {
    a.state = .done;
    return .{ .consumed = 0, .send = "BEGIN\r\n", .done = true };
}

fn readSome(fd: linux.fd_t, buf: []u8, deadline_ms: i64) IoError!usize {
    while (true) {
        try waitFor(fd, linux.POLL.IN, deadline_ms);
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return if (rc == 0) error.Disconnected else rc,
            .INTR, .AGAIN => continue,
            .CONNRESET => return error.Disconnected,
            else => return error.Unexpected,
        }
    }
}

fn writeAll(fd: linux.fd_t, bytes: []const u8, deadline_ms: i64) IoError!void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        try waitFor(fd, linux.POLL.OUT, deadline_ms);
        const rc = linux.sendto(fd, bytes[sent..].ptr, bytes.len - sent, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => sent += rc,
            .INTR, .AGAIN => continue,
            .PIPE, .CONNRESET => return error.Disconnected,
            else => return error.Unexpected,
        }
    }
}

const testing = std.testing;

const test_guid = "0123456789abcdef0123456789ABCDEF";

/// Runs a fresh machine over `script` (the server's bytes) in pieces of
/// `piece` bytes, collecting what it sends into `sent` and, once done,
/// the bytes left over into `rest`.
const Run = struct {
    auth: Auth,
    sent: [256]u8 = undefined,
    sent_len: usize = 0,
    done: bool = false,
    rest: [64]u8 = undefined,
    rest_len: usize = 0,

    fn go(r: *Run, script: []const u8, piece: usize) !void {
        r.put(r.auth.start());
        var i: usize = 0;
        while (i < script.len) {
            var chunk = script[i..@min(script.len, i + piece)];
            i += chunk.len;
            while (chunk.len > 0) {
                if (r.done) {
                    @memcpy(r.rest[r.rest_len..][0..chunk.len], chunk);
                    r.rest_len += chunk.len;
                    break;
                }
                const step = try r.auth.feed(chunk);
                try testing.expect(step.consumed <= chunk.len);
                try testing.expect(step.consumed > 0);
                chunk = chunk[step.consumed..];
                r.put(step.send);
                r.done = step.done;
            }
        }
    }

    fn put(r: *Run, bytes: []const u8) void {
        @memcpy(r.sent[r.sent_len..][0..bytes.len], bytes);
        r.sent_len += bytes.len;
    }
};

fn run(uid: u32, fds: bool, script: []const u8, piece: usize) !Run {
    var r: Run = .{ .auth = .init(uid, fds) };
    try r.go(script, piece);
    return r;
}

test "the first bytes are a nul and AUTH EXTERNAL with the uid's digits in hex" {
    var a: Auth = .init(1000, false);
    try testing.expectEqualStrings("\x00AUTH EXTERNAL 31303030\r\n", a.start());
    a = .init(0, false);
    try testing.expectEqualStrings("\x00AUTH EXTERNAL 30\r\n", a.start());
    a = .init(std.math.maxInt(u32), false);
    try testing.expectEqualStrings("\x00AUTH EXTERNAL 34323934393637323935\r\n", a.start());
}

test "OK then BEGIN, byte for byte, without fd negotiation" {
    const r = try run(1000, false, "OK " ++ test_guid ++ "\r\n", 1000);
    try testing.expect(r.done);
    try testing.expectEqualStrings("\x00AUTH EXTERNAL 31303030\r\nBEGIN\r\n", r.sent[0..r.sent_len]);
    try testing.expectEqualStrings(test_guid, &r.auth.guid);
    try testing.expect(!r.auth.unix_fds);
}

test "fd negotiation agreed" {
    const r = try run(1000, true, "OK " ++ test_guid ++ "\r\nAGREE_UNIX_FD\r\n", 1000);
    try testing.expect(r.done);
    try testing.expectEqualStrings("\x00AUTH EXTERNAL 31303030\r\nNEGOTIATE_UNIX_FD\r\nBEGIN\r\n", r.sent[0..r.sent_len]);
    try testing.expect(r.auth.unix_fds);
}

test "fd negotiation refused with ERROR still begins, without fds" {
    const r = try run(1000, true, "OK " ++ test_guid ++ "\r\nERROR Not supported on this OS\r\n", 1000);
    try testing.expect(r.done);
    try testing.expectEqualStrings("\x00AUTH EXTERNAL 31303030\r\nNEGOTIATE_UNIX_FD\r\nBEGIN\r\n", r.sent[0..r.sent_len]);
    try testing.expect(!r.auth.unix_fds);
}

test "bytes after the last line are the message stream, given back" {
    const r = try run(1000, false, "OK " ++ test_guid ++ "\r\nl\x01\x00\x01", 1000);
    try testing.expect(r.done);
    try testing.expectEqualStrings("l\x01\x00\x01", r.rest[0..r.rest_len]);
    const f = try run(1000, true, "OK " ++ test_guid ++ "\r\nAGREE_UNIX_FD\r\n\r\nBEGIN", 1000);
    try testing.expectEqualStrings("\r\nBEGIN", f.rest[0..f.rest_len]);
}

test "lines split across reads anywhere give the same result" {
    const script = "OK " ++ test_guid ++ "\r\nAGREE_UNIX_FD\r\nmsg";
    for (1..script.len + 1) |piece| {
        const r = try run(7, true, script, piece);
        try testing.expect(r.done);
        try testing.expectEqualStrings("\x00AUTH EXTERNAL 37\r\nNEGOTIATE_UNIX_FD\r\nBEGIN\r\n", r.sent[0..r.sent_len]);
        try testing.expectEqualStrings("msg", r.rest[0..r.rest_len]);
        try testing.expectEqualStrings(test_guid, &r.auth.guid);
    }
}

test "every truncated prefix of the server's script needs more and never fails" {
    const scripts = [_]struct { []const u8, bool }{
        .{ "OK " ++ test_guid ++ "\r\n", false },
        .{ "OK " ++ test_guid ++ "\r\nAGREE_UNIX_FD\r\n", true },
        .{ "OK " ++ test_guid ++ "\r\nERROR no\r\n", true },
    };
    for (scripts) |s| {
        const script, const fds = s;
        for (0..script.len) |n| {
            const r = try run(1000, fds, script[0..n], 1000);
            try testing.expect(!r.done);
            try testing.expectEqual(0, r.rest_len);
        }
    }
}

test "REJECTED and ERROR to AUTH fail as Rejected" {
    try testing.expectError(error.Rejected, run(1000, false, "REJECTED EXTERNAL DBUS_COOKIE_SHA1\r\n", 1000));
    try testing.expectError(error.Rejected, run(1000, false, "REJECTED\r\n", 1000));
    try testing.expectError(error.Rejected, run(1000, true, "ERROR\r\n", 1000));
    try testing.expectError(error.Rejected, run(1000, true, "ERROR no such mechanism\r\n", 1000));
}

test "DATA and other lines out of place are UnexpectedLine" {
    // We always send an initial response, so EXTERNAL has nothing to
    // answer a challenge with; the spec's client then cancels and fails.
    try testing.expectError(error.UnexpectedLine, run(1000, false, "DATA\r\n", 1000));
    try testing.expectError(error.UnexpectedLine, run(1000, false, "DATA 00\r\n", 1000));
    try testing.expectError(error.UnexpectedLine, run(1000, false, "AGREE_UNIX_FD\r\n", 1000));
    try testing.expectError(error.UnexpectedLine, run(1000, false, "OKAY " ++ test_guid ++ "\r\n", 1000));
    try testing.expectError(error.UnexpectedLine, run(1000, false, "\r\n", 1000));
    try testing.expectError(error.UnexpectedLine, run(1000, true, "OK " ++ test_guid ++ "\r\nOK " ++ test_guid ++ "\r\n", 1000));
    try testing.expectError(error.UnexpectedLine, run(1000, true, "OK " ++ test_guid ++ "\r\nREJECTED\r\n", 1000));
}

test "an OK without a 32-digit hex guid is malformed" {
    try testing.expectError(error.Malformed, run(1000, false, "OK\r\n", 1000));
    try testing.expectError(error.Malformed, run(1000, false, "OK 1234deadbeef\r\n", 1000));
    try testing.expectError(error.Malformed, run(1000, false, "OK " ++ test_guid ++ "0\r\n", 1000));
    try testing.expectError(error.Malformed, run(1000, false, "OK 0123456789abcdef0123456789abcdeg\r\n", 1000));
    try testing.expectError(error.Malformed, run(1000, false, "OK  " ++ test_guid ++ "\r\n", 1000));
}

test "an overlong line is malformed, one at the limit is not" {
    var long: [max_line + 1]u8 = undefined;
    @memcpy(long[0..9], "REJECTED ");
    @memset(long[9..], 'A');
    long[max_line - 2] = '\r';
    long[max_line - 1] = '\n';
    try testing.expectError(error.Rejected, run(1000, false, long[0..max_line], 1));
    long[max_line - 2] = 'A';
    long[max_line - 1] = 'A';
    long[max_line] = '\r';
    try testing.expectError(error.Malformed, run(1000, false, &long, 1));
    try testing.expectError(error.Malformed, run(1000, false, &long, 5000));
}

test "non-ASCII, nul and bare line feeds are malformed" {
    try testing.expectError(error.Malformed, run(1000, false, "REJECTED caf\xc3\xa9\r\n", 1000));
    try testing.expectError(error.Malformed, run(1000, false, "REJECTED \x00\r\n", 1000));
    try testing.expectError(error.Malformed, run(1000, false, "OK " ++ test_guid ++ "\n", 1000));
    try testing.expectError(error.Malformed, run(1000, false, "OK \r" ++ test_guid ++ "\r\n", 1000));
    // Caught as it arrives, before the line ends.
    try testing.expectError(error.Malformed, run(1000, false, "OK \xff", 1000));
}

test "handshake over a socket gives back the guid, fds and the rest" {
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    defer _ = linux.close(sp[1]);
    // The server's whole side fits in the socket buffer, so it can be
    // written before the client runs: one read takes it all.
    const server = "OK " ++ test_guid ++ "\r\nAGREE_UNIX_FD\r\nl\x01\x00\x01";
    try testing.expectEqual(server.len, linux.sendto(sp[1], server, server.len, 0, null, 0));
    var buf: [256]u8 = undefined;
    const result = try handshake(sp[0], true, &buf, nowMs() + 2000);
    try testing.expectEqualStrings(test_guid, &result.guid);
    try testing.expect(result.unix_fds);
    try testing.expectEqualStrings("l\x01\x00\x01", result.rest);
    _ = linux.close(sp[0]);

    var digits: [10]u8 = undefined;
    const uid = std.fmt.bufPrint(&digits, "{d}", .{linux.geteuid()}) catch unreachable; // u32: 10 digits
    const expected = try std.fmt.bufPrint(&buf, "\x00AUTH EXTERNAL {x}\r\nNEGOTIATE_UNIX_FD\r\nBEGIN\r\n", .{uid});
    var got: [256]u8 = undefined;
    var got_len: usize = 0;
    while (true) {
        const n = linux.read(sp[1], got[got_len..].ptr, got.len - got_len);
        if (n == 0 or linux.errno(n) != .SUCCESS) break;
        got_len += n;
    }
    try testing.expectEqualStrings(expected, got[0..got_len]);
}

test "handshake fails when the server hangs up or rejects" {
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    _ = linux.close(sp[1]);
    var buf: [64]u8 = undefined;
    try testing.expectError(error.Disconnected, handshake(sp[0], false, &buf, nowMs() + 2000));
    _ = linux.close(sp[0]);

    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    defer _ = linux.close(sp[0]);
    defer _ = linux.close(sp[1]);
    const server = "OK " ++ test_guid; // and then nothing
    try testing.expectEqual(server.len, linux.sendto(sp[1], server, server.len, 0, null, 0));
    try testing.expectEqual(0, linux.shutdown(sp[1], linux.SHUT.WR));
    try testing.expectError(error.Disconnected, handshake(sp[0], false, &buf, nowMs() + 2000));
}
