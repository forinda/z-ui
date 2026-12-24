// SPDX-License-Identifier: MIT

//! A client connection to an X server over a Unix socket or TCP (X protocol,
//! § "Connection Setup" and § "Connection Close":
//! https://www.x.org/releases/X11R7.7/doc/xproto/x11protocol.html), as
//! xcb's `xcb_connect` makes one: `$DISPLAY` read (`parseDisplay`), the
//! abstract socket `@/tmp/.X11-unix/X<n>` tried, then the file
//! `/tmp/.X11-unix/X<n>`; the setup request sent with the cookie
//! (`auth.zig`) and its reply read within `setup_timeout_ms`. Then XIDs
//! from the reply's base and mask (`newId`), requests numbered as they
//! go (`send`, with fds as SCM_RIGHTS for MIT-SHM), and what the server
//! sends framed and widened to 64-bit sequence numbers (`next`).
//!
//! The socket is nonblocking from the connect on. Only at startup does
//! zui wait, to a deadline: the connect, the setup and the few replies a
//! window waits for before it shows (atoms, extensions: `awaitReply`).
//! After that requests go into an out buffer (`send`), written as the
//! socket takes them (`flush`, `wantsWrite`: `Window.wait` polls for
//! it), and `receive` never blocks.
//!
//! The abstract socket is anyone's to bind: a server there that isn't
//! root's or ours (SO_PEERCRED) is passed over for the file, whose
//! directory's permissions say who may make it, so the cookie only goes
//! to the user's X server.
//!
//! #928: a display with a host (`127.0.0.1:10`, `[::1]:0`, ssh's
//! `localhost:10.0`) is reached over TCP at port 6000 + n
//! (`connectTcp`: nonblocking, to the same deadline; `localhost`
//! 127.0.0.1, then ::1), the connection's `transport` then `tcp`: no
//! fds cross it, so no MIT-SHM (`Window.open`). Any local user can
//! listen on a loopback port, so a server on this machine is used only
//! when its end of the connection, as `/proc/net/tcp` lists it, is
//! root's or ours (an unknown owner on loopback: not used): the cookie
//! still only goes to the user's X server, or another machine's.
//!
//! Linux only (raw syscalls via std.os.linux).

const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire.zig");
const auth = @import("auth.zig");
const log = std.log.scoped(.x11);

const Connection = @This();

/// How long the setup and startup replies may take before `Timeout`.
pub const setup_timeout_ms = 5000;
/// Where the server's sockets are.
pub const socket_dir = "/tmp/.X11-unix";
/// Server messages read while waiting for a reply, kept for `next`.
pub const max_queued = 64;
/// The most requests with an fd waiting in the out buffer.
const max_fds = 4;
/// How much the out buffer holds before `send` says `Stalled` (a window
/// raises it to hold a frame: `out_limit`).
pub const default_out_limit = 1 << 20;

fd: linux.fd_t,
gpa: std.mem.Allocator,
/// How the socket reaches the server (#928): set by the caller after
/// `open`; over `tcp` no fds go with requests.
transport: Transport = .unix,
/// What the server said at setup.
setup: wire.Setup,
/// The last request's sequence number (0: none yet).
sent: u64 = 0,
/// XIDs handed out so far, in steps of the mask's lowest bit.
ids: u32 = 0,
/// Received bytes not yet taken: in[in_start..in_end].
in: []u8 = &.{},
in_start: usize = 0,
in_end: usize = 0,
/// 32-byte events and errors read while waiting for a reply.
queue: [max_queued][32]u8 = undefined,
queue_start: usize = 0,
queue_len: usize = 0,
/// The one `next` handed out from the queue (valid until the next call).
taken: [32]u8 = undefined,
/// The code of the error `awaitReply` last failed with.
last_error: u8 = 0,
/// Requests not yet written: out[out_sent..out_len].
out: []u8 = &.{},
out_sent: usize = 0,
out_len: usize = 0,
/// The fds going with requests not yet written (duplicates, closed once
/// sent), each at its request's start in `out`.
out_fds: [max_fds]OutFd = undefined,
out_fds_len: usize = 0,
/// The most bytes the out buffer holds (`send`'s `Stalled` past it).
out_limit: usize = default_out_limit,

const OutFd = struct { at: usize, fd: linux.fd_t };

/// What a connection's calls fail with: `Disconnected` (the server hung
/// up), `Malformed` (it sent what no server sends: the connection can't
/// go on), `Timeout` (no answer at startup), `RequestFailed` (an error
/// answered the request waited on; its code in `last_error`), `Stalled`
/// (the server hasn't read `out_limit` bytes of requests).
pub const Error = error{ Disconnected, Malformed, Unexpected, OutOfIds, OutOfMemory, TooLarge, Timeout, RequestFailed, Stalled };

/// Where a display is (#928): this machine's Unix socket, or a TCP
/// address: `localhost` (127.0.0.1, then ::1), an IPv4 or IPv6
/// address (network byte order).
pub const Host = union(enum) { unix, localhost, ip4: [4]u8, ip6: [16]u8 };

/// How a connection reaches its server.
pub const Transport = enum { unix, tcp };

/// Display n's TCP port is `tcp_port` + n.
pub const tcp_port = 6000;
/// The longest host read in `$DISPLAY`.
pub const max_host = 64;

/// A display as `$DISPLAY` names it: `[host]:number[.screen]`.
pub const Display = struct {
    number: u32,
    screen: u32,
    host: Host = .unix,
    /// The number as written (for Xauthority).
    text: [10]u8 = undefined,
    text_len: usize = 0,

    pub fn numberText(d: *const Display) []const u8 {
        return d.text[0..d.text_len];
    }
};

/// Reads `$DISPLAY`: `:0`, `:1.2`, `unix:0` (the Unix socket);
/// `localhost:10.0`, `127.0.0.1:0`, `[::1]:0` (TCP, #928: the number
/// at most 65535 - `tcp_port`). A host named otherwise (`box:0`) is
/// `RemoteDisplay`: zui doesn't look names up; anything else not of
/// that form (a host past `max_host`, brackets around no IPv6 address)
/// `InvalidDisplay`.
// ponytail: no name resolution (DNS, /etc/hosts) and no xcb
// `protocol/host:n` or DECnet `host::n` forms; a resolver if remote
// displays by name are ever wanted.
pub fn parseDisplay(text: []const u8) error{ InvalidDisplay, RemoteDisplay }!Display {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.InvalidDisplay;
    const rest = text[colon + 1 ..];
    const dot = std.mem.indexOfScalar(u8, rest, '.');
    const num = rest[0 .. dot orelse rest.len];
    var d: Display = .{ .number = digits(num) orelse return error.InvalidDisplay, .screen = 0 };
    if (dot) |i| d.screen = digits(rest[i + 1 ..]) orelse return error.InvalidDisplay;
    d.host = try hostOf(text[0..colon]);
    if (d.host != .unix and d.number > std.math.maxInt(u16) - tcp_port) return error.InvalidDisplay;
    @memcpy(d.text[0..num.len], num);
    d.text_len = num.len;
    return d;
}

fn hostOf(h: []const u8) error{ InvalidDisplay, RemoteDisplay }!Host {
    if (h.len == 0 or std.mem.eql(u8, h, "unix")) return .unix;
    if (h.len > max_host) return error.InvalidDisplay;
    if (std.ascii.eqlIgnoreCase(h, "localhost")) return .localhost;
    if (h[0] == '[') {
        if (h.len < 2 or h[h.len - 1] != ']') return error.InvalidDisplay;
        // A scope (`%eth0`) needs an interface lookup: refused.
        const a = std.Io.net.Ip6Address.parse(h[1 .. h.len - 1], 0) catch return error.InvalidDisplay;
        return .{ .ip6 = a.bytes };
    }
    const a = std.Io.net.Ip4Address.parse(h, 0) catch return error.RemoteDisplay;
    return .{ .ip4 = a.bytes };
}

/// 1 to 9 decimal digits.
fn digits(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 9) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// What `connectIn` fails with.
pub const ConnectError = error{ ConnectionRefused, AccessDenied, NameTooLong, Unexpected, Timeout };

/// Connects to display `number`'s socket in `dir` (`socket_dir`), a
/// nonblocking socket: the abstract name `@<dir>/X<n>` first, as xcb on
/// Linux (tried once: full or failing, the file is next), then the file;
/// either only when root or this user listens there (`SO_PEERCRED`), so
/// the cookie never goes to another user's socket.
/// `ConnectionRefused` when neither answers (no server there);
/// `AccessDenied` for a socket the app may not open or another user's; `Timeout` when the
/// server's queue stays full past `deadline` (`now`'s clock).
pub fn connectIn(dir: []const u8, number: u32, deadline: i64) ConnectError!linux.fd_t {
    return connectAs(dir, number, deadline, linux.getuid());
}

/// `connectIn` trusting an abstract socket of root's or `uid`'s.
fn connectAs(dir: []const u8, number: u32, deadline: i64, uid: u32) ConnectError!linux.fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    const name = std.fmt.bufPrint(addr.path[1..], "{s}/X{d}", .{ dir, number }) catch return error.NameTooLong;
    if (name.len + 1 >= addr.path.len) return error.NameTooLong;
    // Abstract: a leading NUL, the address as long as the name.
    const abstract_len: u32 = @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + name.len);
    // Tried once: a full queue or a failure there gives way to the file,
    // never ending the attempt nor spending its deadline.
    const abstract = connectTo(&addr, abstract_len, now()) catch |e| blk: {
        log.info("the abstract X socket @{s}: {s}, trying the file", .{ name, @errorName(e) });
        break :blk null;
    };
    if (abstract) |fd| {
        if (peerIs(fd, uid)) return fd;
        _ = linux.close(fd);
        log.info("the abstract X socket @{s} isn't root's or ours: passed over", .{name});
    }
    std.mem.copyForwards(u8, addr.path[0..name.len], name);
    addr.path[name.len] = 0;
    const fd = try connectTo(&addr, @sizeOf(linux.sockaddr.un), deadline) orelse return error.ConnectionRefused;
    // /tmp/.X11-unix is sticky and open to all: a display nobody serves
    // can be another user's socket, so the file is checked too.
    // ponytail: a server under another uid (a container's) is refused; a
    // trusted-uid list if that's ever wanted.
    if (peerIs(fd, uid)) return fd;
    _ = linux.close(fd);
    log.info("the X socket {s} isn't root's or ours: not used", .{name});
    return error.AccessDenied;
}

/// SO_PEERCRED's answer (`struct ucred`).
const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

/// Whether the peer on `fd` is root or `uid`.
pub fn peerIs(fd: linux.fd_t, uid: u32) bool {
    var cred: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len)) != .SUCCESS) return false;
    return len == @sizeOf(Ucred) and (cred.uid == 0 or cred.uid == uid);
}

/// One connect: the socket, or null when nothing is there. A full
/// queue (EAGAIN, nonblocking) is tried again until `deadline`.
fn connectTo(addr: *const linux.sockaddr.un, len: u32, deadline: i64) ConnectError!?linux.fd_t {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
    const fd: linux.fd_t = @intCast(rc);
    while (true) {
        const c = linux.connect(fd, addr, len);
        switch (linux.errno(c)) {
            .SUCCESS => return fd,
            .INTR => continue,
            .AGAIN => {
                if (now() >= deadline) {
                    _ = linux.close(fd);
                    return error.Timeout;
                }
                _ = linux.poll(&[0]linux.pollfd{}, 0, 10);
                continue;
            },
            .NOENT, .CONNREFUSED, .CONNRESET => {},
            .ACCES, .PERM => {
                _ = linux.close(fd);
                return error.AccessDenied;
            },
            else => |e| {
                _ = linux.close(fd);
                log.info("connecting to the X server: {t}", .{e});
                return error.Unexpected;
            },
        }
        _ = linux.close(fd);
        return null;
    }
}

/// A TCP connection to a display (`connectTcp`): its socket and the
/// address that answered, as the socket says (`getpeername`: `ip4` or
/// `ip6`; the cookie's, `authAddress`).
pub const Tcp = struct { fd: linux.fd_t, peer: Host };

/// Connects over TCP to display `number` at `host` (not `unix`), port
/// `tcp_port` + `number`: a nonblocking socket, its connect waited on
/// until `deadline` (`Timeout`; a server whose queue stays full never
/// answers), TCP_NODELAY set (requests are small and wait on replies).
/// `localhost` tries 127.0.0.1, then ::1. A server on this machine
/// (always one on loopback) is used only when root or this user owns
/// it (`Owners`): another's is passed over for the next address, and
/// `AccessDenied` when none is left. `ConnectionRefused` when no
/// address answers (refused, unreachable, no IPv6); `AccessDenied` too
/// when the system forbids it.
pub fn connectTcp(host: Host, number: u32, deadline: i64) ConnectError!Tcp {
    return connectTcpWith(host, number, deadline, .{ .uid = linux.getuid() });
}

/// Where the kernel lists this machine's TCP sockets, and who may serve
/// a display on it (root and `uid`): `connectTcp`'s owner check, as
/// `connectIn`'s SO_PEERCRED for sockets (tests give files of their own).
pub const Owners = struct {
    tcp4: [:0]const u8 = "/proc/net/tcp",
    tcp6: [:0]const u8 = "/proc/net/tcp6",
    uid: u32,
};

/// `connectTcp` with the owner check's sources and uid.
pub fn connectTcpWith(host: Host, number: u32, deadline: i64, owners: Owners) ConnectError!Tcp {
    if (number > std.math.maxInt(u16) - tcp_port) return error.ConnectionRefused;
    const port: u16 = @intCast(tcp_port + number);
    const loopback: [2]Host = .{ .{ .ip4 = .{ 127, 0, 0, 1 } }, .{ .ip6 = loopback6 } };
    const one: [1]Host = .{host};
    const tries: []const Host = switch (host) {
        .unix => unreachable,
        .localhost => &loopback,
        .ip4, .ip6 => &one,
    };
    var denied = false;
    for (tries) |h| {
        const fd = tcpTo(h, port, deadline) catch |e| switch (e) {
            error.ConnectionRefused => continue,
            else => |x| return x,
        };
        const peer = endOf(fd, .peer);
        const local = endOf(fd, .local);
        if (peer != null and local != null and serverTrusted(peer.?, local.?, owners)) return .{ .fd = fd, .peer = peer.?.host };
        _ = linux.close(fd);
        log.info("the X server on TCP port {d} isn't root's or ours, or its owner is unknown: not used", .{port});
        denied = true;
    }
    return if (denied) error.AccessDenied else error.ConnectionRefused;
}

/// A TCP socket's end: an `ip4` or `ip6` host and its port.
const End = struct { host: Host, port: u16 };

/// `fd`'s own end or its peer's, null when the socket can't say.
fn endOf(fd: linux.fd_t, which: enum { local, peer }) ?End {
    var sa: linux.sockaddr.in6 = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in6);
    const rc = switch (which) {
        .local => linux.getsockname(fd, @ptrCast(&sa), &len),
        .peer => linux.getpeername(fd, @ptrCast(&sa), &len),
    };
    if (linux.errno(rc) != .SUCCESS) return null;
    const port = std.mem.bigToNative(u16, sa.port);
    if (sa.family == linux.AF.INET and len >= @sizeOf(linux.sockaddr.in)) {
        const v4: *const linux.sockaddr.in = @ptrCast(&sa);
        return .{ .host = .{ .ip4 = @bitCast(v4.addr) }, .port = port };
    }
    if (sa.family == linux.AF.INET6 and len >= @sizeOf(linux.sockaddr.in6)) return .{ .host = .{ .ip6 = sa.addr }, .port = port };
    return null;
}

/// Whether `h` is this machine's loopback: 127.0.0.0/8, ::1, or an
/// IPv4-mapped 127.x.
fn isLoopback(h: Host) bool {
    return switch (h) {
        .ip4 => |a| a[0] == 127,
        .ip6 => |a| std.mem.eql(u8, &a, &loopback6) or (std.mem.eql(u8, a[0..12], &v4_mapped) and a[12] == 127),
        .unix, .localhost => true,
    };
}

/// Whether a server at `peer`, reached from our end `local`, is on this
/// machine: on loopback, or at our own end's address (this machine's
/// own LAN address: the kernel routes it through `lo` and picks it as
/// the source, and any local user may listen there).
fn onThisMachine(peer: Host, local: Host) bool {
    if (isLoopback(peer)) return true;
    return std.meta.eql(peer, local);
}

/// Whether the server at `peer` (our connection's other end, from
/// `local`) may have the cookie: its end of the connection as the
/// kernel lists it (`/proc/net/tcp`, `tcp6`: the server's local address
/// our peer, its remote ours) owned by root or `owners.uid`; a line with
/// no socket file (inode 0: not yet accepted, TIME_WAIT, orphaned, whose
/// uid may read 0) decided instead by every listener on the server's
/// port at its address or a wildcard, each root's or ours. Another
/// owner anywhere: no. None listed or unreadable: no on this machine
/// (`onThisMachine`: fail closed, logged), yes elsewhere (another
/// machine's server, as xcb).
fn serverTrusted(peer: End, local: End, owners: Owners) bool {
    var here = onThisMachine(peer.host, local.host);
    // An IPv4 connection is listed in tcp, or in tcp6 mapped when a
    // dual-stack listener took it.
    var found = false;
    for (0..3) |attempt| {
        if (attempt > 0) _ = linux.poll(&[0]linux.pollfd{}, 0, 5);
        const scan = switch (peer.host) {
            .ip4 => |p| blk: {
                const l = switch (local.host) {
                    .ip4 => |x| x,
                    else => return false,
                };
                const wild4: [4]u8 = @splat(0);
                const a = scanOwners(owners.tcp4, .{ .local = &p, .local_port = peer.port, .remote = &l, .remote_port = local.port, .listen = &.{ &p, &wild4 } }, owners.uid);
                const pm = v4_mapped ++ p;
                const lm = v4_mapped ++ l;
                const wild6: [16]u8 = @splat(0);
                const wildm = v4_mapped ++ wild4;
                const b = scanOwners(owners.tcp6, .{ .local = &pm, .local_port = peer.port, .remote = &lm, .remote_port = local.port, .listen = &.{ &pm, &wild6, &wildm } }, owners.uid);
                break :blk a.with(b);
            },
            .ip6 => |p| blk: {
                const l = switch (local.host) {
                    .ip6 => |x| x,
                    else => return false,
                };
                const wild6: [16]u8 = @splat(0);
                break :blk scanOwners(owners.tcp6, .{ .local = &p, .local_port = peer.port, .remote = &l, .remote_port = local.port, .listen = &.{ &p, &wild6 } }, owners.uid);
            },
            .unix, .localhost => return false,
        };
        // The server's end listed here: it's on this machine.
        if (scan.conn != .none and scan.conn != .unreadable) here = true;
        const seen = scan.decide();
        switch (seen) {
            .foreign => return false,
            .trusted => found = true,
            .none, .unreadable, .orphan => {},
        }
        // Listed a moment later (a handshake's last step still on its way).
        if (found or seen == .unreadable or !here) break;
    }
    if (found) return true;
    if (here) {
        log.info("the X server's owner on this machine isn't known (/proc/net/tcp): not used", .{});
        return false;
    }
    return true;
}

/// What a listing says of the socket asked for: `orphan` a line of it
/// with no socket file (inode 0) and a uid of root or ours, which says
/// nothing of who serves it.
const Seen = enum { none, trusted, foreign, unreadable, orphan };

/// Of two listings, the one that decides: another owner, else ours, else
/// an orphan line, else unreadable, else none.
fn worst(a: Seen, b: Seen) Seen {
    if (a == .foreign or b == .foreign) return .foreign;
    if (a == .trusted or b == .trusted) return .trusted;
    if (a == .orphan or b == .orphan) return .orphan;
    if (a == .unreadable or b == .unreadable) return .unreadable;
    return .none;
}

/// What a listing (or a line of it) says: of the connection's line
/// (`conn`), and of the listeners on the server's port (`listen`).
const Scan = struct {
    conn: Seen = .none,
    listen: Seen = .none,

    const unreadable: Scan = .{ .conn = .unreadable, .listen = .unreadable };

    /// Both, each field the one that decides; listeners must all be
    /// known, so one listing unread leaves them unknown.
    fn with(a: Scan, b: Scan) Scan {
        const listen: Seen = if (a.listen == .foreign or b.listen == .foreign)
            .foreign
        else if (a.listen == .unreadable or b.listen == .unreadable)
            .unreadable
        else
            worst(a.listen, b.listen);
        return .{ .conn = worst(a.conn, b.conn), .listen = listen };
    }

    /// The server's owner: the connection's line, or for an orphan line
    /// the listeners (none: unknown).
    fn decide(s: Scan) Seen {
        if (s.conn != .orphan) return s.conn;
        return switch (s.listen) {
            .trusted, .foreign => s.listen,
            else => .none,
        };
    }
};

/// A socket looked for in a listing: its local and remote address (4 or
/// 16 bytes, network order) and ports; `listen`: the local addresses
/// (as long as `local`) a listener serving it may have, at `local_port`.
const Want = struct { local: []const u8, local_port: u16, remote: []const u8, remote_port: u16, listen: []const []const u8 = &.{} };

/// The longest part of a line held between reads (the kernel's lines are
/// 150 to 180 bytes; whole lines up to the 4 KiB buffer are read).
const max_tcp_line = 512;
/// The most lines read in a listing.
const max_tcp_lines = 1 << 20;

/// Reads the listing at `path` (`/proc/net/tcp` or `tcp6`, untrusted:
/// a header line, then a socket a line) for `want`, each line as
/// `lineOwner` reads it, the lines together by `worst`; `unreadable`
/// when the file can't be read, a line is past `max_tcp_line` or
/// malformed, or past `max_tcp_lines`.
fn scanOwners(path: [*:0]const u8, want: Want, uid: u32) Scan {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return .unreadable;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    var lines: usize = 0;
    var seen: Scan = .{};
    var eof = false;
    while (true) {
        if (!eof and len < buf.len) {
            const n = linux.read(fd, buf[len..].ptr, buf.len - len);
            switch (linux.errno(n)) {
                .SUCCESS => if (n == 0) {
                    eof = true;
                } else {
                    len += n;
                },
                .INTR => continue,
                else => return .unreadable,
            }
        }
        // Whole lines in the buffer (the last one, at the end, too).
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, buf[0..len], start, '\n')) |nl| : (start = nl + 1) {
            if (lines == max_tcp_lines) return .unreadable;
            lines += 1;
            if (lines == 1) continue; // the header
            seen = seen.with(lineOwner(buf[start..nl], want, uid) orelse return .unreadable);
        }
        if (eof and start < len) {
            if (lines == max_tcp_lines) return .unreadable;
            lines += 1;
            if (lines > 1) seen = seen.with(lineOwner(buf[start..len], want, uid) orelse return .unreadable);
            start = len;
        }
        std.mem.copyForwards(u8, buf[0 .. len - start], buf[start..len]);
        len -= start;
        if (eof) return seen;
        if (len > max_tcp_line) return .unreadable;
    }
}

/// One socket's line of a listing (`sl: local remote st tx:rx tr:when
/// retrnsmt uid timeout inode ...`): `conn` for `want`'s own line (root's
/// or `uid`'s: `trusted`, or `orphan` with inode 0, no socket file to
/// own it), `listen` for a listener (state 0A) at one of `want.listen`
/// on `want.local_port` (`trusted` only with a file); null when
/// malformed.
fn lineOwner(line: []const u8, want: Want, uid: u32) ?Scan {
    var it = std.mem.tokenizeAny(u8, line, " \t\r");
    const sl = it.next() orelse return null;
    if (sl.len < 2 or sl[sl.len - 1] != ':') return null;
    const local = it.next() orelse return null;
    const remote = it.next() orelse return null;
    const st_text = it.next() orelse return null;
    if (st_text.len != 2) return null;
    const st = hexOnly(u8, st_text) orelse return null;
    // tx_queue:rx_queue, tr:tm->when, retrnsmt, then uid, timeout, inode.
    for (0..3) |_| _ = it.next() orelse return null;
    const uid_text = it.next() orelse return null;
    for (uid_text) |c| if (!std.ascii.isDigit(c)) return null;
    const owner = std.fmt.parseInt(u32, uid_text, 10) catch return null;
    _ = it.next() orelse return null;
    const inode_text = it.next() orelse return null;
    for (inode_text) |c| if (!std.ascii.isDigit(c)) return null;
    const inode = std.fmt.parseInt(u64, inode_text, 10) catch return null;
    const ours = owner == 0 or owner == uid;
    const l = endIs(local, want.local, want.local_port) orelse return null;
    const r = endIs(remote, want.remote, want.remote_port) orelse return null;
    if (l and r) return .{ .conn = if (!ours) .foreign else if (inode == 0) .orphan else .trusted };
    if (st != 0x0a) return .{};
    for (want.listen) |addr| {
        if (endIs(local, addr, want.local_port) orelse return null)
            return .{ .listen = if (ours and inode != 0) .trusted else .foreign };
    }
    return .{};
}

/// Whether a listing's `ADDR:PORT` (the address as 32-bit words in hex,
/// each the kernel's native-order word; the port in hex) is `addr` at
/// `port`; null when malformed or of another length.
fn endIs(text: []const u8, addr: []const u8, port: u16) ?bool {
    std.debug.assert(addr.len == 4 or addr.len == 16);
    if (text.len != addr.len * 2 + 5 or text[addr.len * 2] != ':') return null;
    var same = true;
    var i: usize = 0;
    while (i < addr.len) : (i += 4) {
        const word = hexOnly(u32, text[i * 2 ..][0..8]) orelse return null;
        if (!std.mem.eql(u8, std.mem.asBytes(&word), addr[i..][0..4])) same = false;
    }
    const p = hexOnly(u16, text[addr.len * 2 + 1 ..]) orelse return null;
    return same and p == port;
}

/// Hex digits alone (no sign, no prefix) as a `T`.
fn hexOnly(comptime T: type, s: []const u8) ?T {
    for (s) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseInt(T, s, 16) catch null;
}

/// ::1, and the prefix of an IPv4-mapped IPv6 address (::ffff:a.b.c.d).
const loopback6: [16]u8 = @as([15]u8, @splat(0)) ++ [1]u8{1};
const v4_mapped: [12]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };

/// One TCP connect to `h` (`ip4` or `ip6`; an IPv4-mapped IPv6 address
/// as IPv4, so it goes where IPv6 is off) at `port`, waited on until
/// `deadline`.
fn tcpTo(h: Host, port: u16, deadline: i64) ConnectError!linux.fd_t {
    if (h == .ip6 and std.mem.eql(u8, h.ip6[0..12], &v4_mapped)) return tcpTo(.{ .ip4 = h.ip6[12..16].* }, port, deadline);
    var v4: linux.sockaddr.in = undefined;
    var v6: linux.sockaddr.in6 = undefined;
    const be = std.mem.nativeToBig(u16, port);
    const addr: *const linux.sockaddr, const len: linux.socklen_t, const family: u32 = switch (h) {
        .ip4 => |a| b: {
            v4 = .{ .port = be, .addr = @bitCast(a) };
            break :b .{ @ptrCast(&v4), @sizeOf(linux.sockaddr.in), linux.AF.INET };
        },
        .ip6 => |a| b: {
            v6 = .{ .port = be, .flowinfo = 0, .addr = a, .scope_id = 0 };
            break :b .{ @ptrCast(&v6), @sizeOf(linux.sockaddr.in6), linux.AF.INET6 };
        },
        .unix, .localhost => unreachable,
    };
    const rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .AFNOSUPPORT => return error.ConnectionRefused, // no IPv6 here
        else => return error.Unexpected,
    }
    const fd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);
    var e = linux.errno(linux.connect(fd, addr, len));
    if (e == .INPROGRESS or e == .INTR) {
        // Connecting on: done when writable, its result in SO_ERROR.
        while (true) {
            const left = deadline - now();
            if (left <= 0) return error.Timeout;
            var pf = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
            const p = linux.poll(&pf, 1, @intCast(@min(left, std.math.maxInt(i32))));
            switch (linux.errno(p)) {
                .SUCCESS => if (p > 0) break,
                .INTR => {},
                else => return error.Unexpected,
            }
        }
        var err: i32 = 0;
        var err_len: linux.socklen_t = @sizeOf(i32);
        if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&err), &err_len)) != .SUCCESS) return error.Unexpected;
        e = @fromBackingInt(@intCast(err));
    }
    switch (e) {
        .SUCCESS => {},
        .CONNREFUSED, .NETUNREACH, .HOSTUNREACH, .ADDRNOTAVAIL, .AFNOSUPPORT, .CONNRESET => return error.ConnectionRefused,
        .TIMEDOUT => return error.Timeout,
        .ACCES, .PERM => return error.AccessDenied,
        else => {
            log.info("connecting to the X server over TCP: {t}", .{e});
            return error.Unexpected;
        },
    }
    // Small requests waiting on replies: not held for Nagle.
    const on: i32 = 1;
    _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&on), @sizeOf(i32));
    return fd;
}

/// The Xauthority address a cookie is filed under for a connection to
/// `peer`, as xcb's `get_authptr`: the Unix socket or a loopback
/// address (127.0.0.1, ::1) this host's name (FamilyLocal); another
/// IPv4 address (an IPv4-mapped IPv6 one too) FamilyInternet, IPv6
/// FamilyInternet6.
pub fn authAddress(peer: Host, hostname: []const u8) auth.Address {
    return switch (peer) {
        .unix, .localhost => .{ .local = hostname },
        .ip4 => |a| if (std.mem.eql(u8, &a, &.{ 127, 0, 0, 1 })) .{ .local = hostname } else .{ .internet = a },
        .ip6 => |a| if (std.mem.eql(u8, &a, &loopback6))
            .{ .local = hostname }
        else if (std.mem.eql(u8, a[0..12], &v4_mapped))
            authAddress(.{ .ip4 = a[12..16].* }, hostname)
        else
            .{ .internet6 = a },
    };
}

/// Sets up the connection on `fd` (which it takes: closed on error, or
/// by `close`): the setup request with `cookie` (MIT-MAGIC-COOKIE-1's
/// data, or none), its reply read within `timeout_ms`, for screen
/// `screen`. `Refused` when the server says no (its reason logged at
/// info); `Unsupported` for a visual zui can't draw in.
pub fn open(gpa: std.mem.Allocator, fd: linux.fd_t, cookie: ?[]const u8, screen: u32, timeout_ms: u32) (Error || error{ Refused, Unsupported })!Connection {
    var c: Connection = .{ .fd = fd, .gpa = gpa, .setup = undefined };
    errdefer c.close();
    c.in = try gpa.alloc(u8, 64 << 10);
    const deadline = now() + timeout_ms;
    {
        // The cookie is copied here alone, zeroed on every path.
        var req_buf: [12 + 2 * wire.max_auth]u8 = undefined;
        defer std.crypto.secureZero(u8, &req_buf);
        const req = if (cookie) |d| try wire.setupRequest(&req_buf, auth.name, d) else try wire.setupRequest(&req_buf, "", "");
        try c.writeAll(req, deadline);
    }
    // The header, then what its length says (at most 256 KiB: a CARD16
    // of 4-byte units).
    while (c.in_end < 8) try c.fill(deadline);
    const total = wire.setupLength(c.in[0..8]);
    if (total > c.in.len) try c.grow(total);
    while (c.in_end < total) try c.fill(deadline);
    const reply = wire.parseSetup(c.in[0..total], screen) catch |e| {
        if (e == error.Unsupported) log.info("the X server's visual isn't one zui draws in (TrueColor 24 or 32 bits)", .{});
        return e;
    };
    switch (reply) {
        .refused => |why| {
            var shown: [256]u8 = undefined;
            const n = @min(why.len, shown.len);
            for (shown[0..n], why[0..n]) |*d, s| d.* = if (std.ascii.isPrint(s)) s else ' ';
            log.info("the X server refused the connection: {s}", .{std.mem.trimEnd(u8, shown[0..n], " ")});
            return error.Refused;
        },
        .ok => |s| c.setup = s,
    }
    c.in_start = total;
    return c;
}

/// Writes what the socket takes now of what is queued, closes it and
/// frees the buffers.
pub fn close(c: *Connection) void {
    c.flush() catch {};
    _ = linux.close(c.fd);
    for (c.out_fds[0..c.out_fds_len]) |o| _ = linux.close(o.fd);
    c.gpa.free(c.in);
    c.gpa.free(c.out);
    c.* = undefined;
}

/// Whether `xid` is in this client's own resource range (one of our
/// windows, GCs, pixmaps...): a peer naming one where it should name its
/// own is refused.
pub fn owns(c: *const Connection, xid: u32) bool {
    return xid & ~c.setup.resource_id_mask == c.setup.resource_id_base;
}

/// A new XID: the setup's base with the next value under its mask.
/// `OutOfIds` once they're used up.
// ponytail: XIDs aren't reused (no XC-MISC): a window's few resources
// and one per resize last ~2^21 resizes.
pub fn newId(c: *Connection) error{OutOfIds}!u32 {
    const mask = c.setup.resource_id_mask;
    const step = mask & (~mask +% 1);
    const id = c.ids +% step;
    if (id == 0 or id & ~mask != 0) return error.OutOfIds;
    c.ids = id;
    return c.setup.resource_id_base | id;
}

/// The largest request the server takes, in bytes.
pub fn maxRequest(c: *const Connection) usize {
    return @as(usize, c.setup.maximum_request_length) * 4;
}

/// Queues one encoded request (from `wire.Writer`), with at most one
/// fd attached (duplicated: the caller keeps its own), writes what the
/// socket takes now (`flush`), and returns its sequence number.
/// `Stalled` when the server hasn't read `out_limit` bytes; `Unexpected`
/// for an fd over TCP (no SCM_RIGHTS there), nothing queued.
pub fn send(c: *Connection, req: []const u8, fds: []const linux.fd_t) Error!u64 {
    std.debug.assert(req.len % 4 == 0 and req.len >= 4 and fds.len <= 1);
    if (fds.len > 0 and c.transport == .tcp) return error.Unexpected;
    if (!c.fits(req.len) or (fds.len > 0 and c.out_fds_len == max_fds)) return error.Stalled;
    try c.reserve(req.len);
    if (fds.len > 0) {
        const rc = linux.fcntl(fds[0], linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
        c.out_fds[c.out_fds_len] = .{ .at = c.out_len, .fd = @intCast(rc) };
        c.out_fds_len += 1;
    }
    @memcpy(c.out[c.out_len..][0..req.len], req);
    c.out_len += req.len;
    c.sent += 1;
    try c.flush();
    return c.sent;
}

/// Bytes queued and not yet written.
pub fn queued(c: *const Connection) usize {
    return c.out_len - c.out_sent;
}

/// Whether `n` more bytes fit the out buffer's limit.
pub fn fits(c: *const Connection, n: usize) bool {
    return c.queued() + n <= c.out_limit;
}

/// Whether requests wait to be written (poll the socket for POLLOUT,
/// then `flush`).
pub fn wantsWrite(c: *const Connection) bool {
    return c.out_sent < c.out_len;
}

/// Writes what the socket takes of the queued requests, without
/// blocking.
pub fn flush(c: *Connection) Error!void {
    while (c.out_sent < c.out_len) {
        var end = c.out_len;
        var fd: ?linux.fd_t = null;
        if (c.out_fds_len > 0) {
            const first = c.out_fds[0];
            if (first.at == c.out_sent) {
                fd = first.fd;
                if (c.out_fds_len > 1) end = c.out_fds[1].at;
            } else end = first.at;
        }
        const n = c.sendSome(c.out[c.out_sent..end], fd) catch |e| switch (e) {
            error.WouldBlock => return,
            else => |x| return x,
        };
        if (fd) |f| {
            // Sent with the request's first bytes.
            _ = linux.close(f);
            std.mem.copyForwards(OutFd, c.out_fds[0 .. c.out_fds_len - 1], c.out_fds[1..c.out_fds_len]);
            c.out_fds_len -= 1;
        }
        c.out_sent += n;
    }
    c.out_sent = 0;
    c.out_len = 0;
}

/// Room for `n` more bytes in the out buffer.
/// Room in the out buffer's memory for `n` more bytes, so the sends
/// that fill them (each `fits`) can't fail for memory.
pub fn reserve(c: *Connection, n: usize) Error!void {
    if (c.out_len + n <= c.out.len) return;
    if (c.out_sent > 0) {
        std.mem.copyForwards(u8, c.out[0 .. c.out_len - c.out_sent], c.out[c.out_sent..c.out_len]);
        for (c.out_fds[0..c.out_fds_len]) |*o| o.at -= c.out_sent;
        c.out_len -= c.out_sent;
        c.out_sent = 0;
    }
    if (c.out_len + n <= c.out.len) return;
    c.out = try c.gpa.realloc(c.out, @max(c.out_len + n, @min(c.out.len * 2, c.out_limit), 64 << 10));
}

/// Writes `bytes` (the setup request) before `deadline`.
fn writeAll(c: *Connection, bytes: []const u8, deadline: i64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        done += c.sendSome(bytes[done..], null) catch |e| switch (e) {
            error.WouldBlock => {
                try c.pollUntil(linux.POLL.OUT, deadline);
                continue;
            },
            else => |x| return x,
        };
    }
}

/// Waits for `events` on the socket until `deadline`.
fn pollUntil(c: *Connection, events: i16, deadline: i64) Error!void {
    while (true) {
        const left = deadline - now();
        if (left <= 0) return error.Timeout;
        var pf = [_]linux.pollfd{.{ .fd = c.fd, .events = events, .revents = 0 }};
        const rc = linux.poll(&pf, 1, @intCast(@min(left, std.math.maxInt(i32))));
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc > 0) return,
            .INTR => {},
            else => return error.Unexpected,
        }
    }
}

/// One nonblocking sendmsg of `bytes`, with `fd` as SCM_RIGHTS; the
/// bytes written.
fn sendSome(c: *Connection, bytes: []const u8, fd: ?linux.fd_t) (Error || error{WouldBlock})!usize {
    var control: [cmsgSpace(1)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    var hdr: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
    if (fd) |f| {
        const cmsg: *linux.cmsghdr = @ptrCast(&control);
        cmsg.* = .{ .len = cmsgLen(1), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
        const data: *align(1) linux.fd_t = @ptrCast(&control[cmsgLen(0)]);
        data.* = f;
        hdr.control = &control;
        hdr.controllen = cmsgSpace(1);
    }
    while (true) {
        const rc = linux.sendmsg(c.fd, &hdr, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .PIPE, .CONNRESET => return error.Disconnected,
            .NOMEM, .NOBUFS => return error.OutOfMemory,
            else => |e| {
                log.info("sending to the X server: {t}", .{e});
                return error.Unexpected;
            },
        }
    }
}

fn cmsgLen(n: usize) usize {
    return std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align) + n * @sizeOf(linux.fd_t);
}

fn cmsgSpace(n: usize) usize {
    return std.mem.alignForward(usize, cmsgLen(n), linux.cmsg_align);
}

/// Reads what the socket has, without blocking; false when nothing was
/// there. `Disconnected` when the server hung up.
pub fn receive(c: *Connection) Error!bool {
    c.compact();
    if (c.in_end == c.in.len) try c.grow(c.in.len * 2);
    // Without a control buffer, any fds the server sends are closed by
    // the kernel: it sends none zui asked for.
    const rc = linux.recvfrom(c.fd, c.in[c.in_end..].ptr, c.in.len - c.in_end, linux.MSG.DONTWAIT, null, null);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .AGAIN, .INTR => return false,
        .CONNRESET, .PIPE => return error.Disconnected,
        else => |e| {
            log.info("reading from the X server: {t}", .{e});
            return error.Unexpected;
        },
    }
    if (rc == 0) return error.Disconnected;
    c.in_end += rc;
    return true;
}

/// Waits for bytes until `deadline` (the monotonic clock in ms), then
/// reads them, writing queued requests as the socket takes them.
fn fill(c: *Connection, deadline: i64) Error!void {
    while (true) {
        try c.pollUntil(if (c.wantsWrite()) linux.POLL.IN | linux.POLL.OUT else linux.POLL.IN, deadline);
        try c.flush();
        if (try c.receive()) return;
    }
}

fn compact(c: *Connection) void {
    if (c.in_start == 0) return;
    std.mem.copyForwards(u8, c.in[0 .. c.in_end - c.in_start], c.in[c.in_start..c.in_end]);
    c.in_end -= c.in_start;
    c.in_start = 0;
}

/// Room for a message of `n` bytes (at most `wire.max_message`).
fn grow(c: *Connection, n: usize) Error!void {
    c.compact();
    const size = @max(n, @min(c.in.len * 2, wire.max_message));
    if (size <= c.in.len) return;
    c.in = try c.gpa.realloc(c.in, size);
}

/// A message from the server: bytes borrowed until the next `next`,
/// `receive` or `awaitReply`.
pub const Message = struct {
    kind: wire.Kind,
    /// The request it answers, or the last one the server had read.
    seq: u64,
    bytes: []const u8,
};

/// The next whole message: first those queued while waiting for a
/// reply, then the read buffer's. Null when more bytes are needed
/// (`receive`). `Malformed` past `wire.max_message`.
pub fn next(c: *Connection) Error!?Message {
    if (c.queue_len > 0) {
        c.taken = c.queue[c.queue_start];
        c.queue_start = (c.queue_start + 1) % max_queued;
        c.queue_len -= 1;
        return c.messageOf(&c.taken);
    }
    const have = c.in[c.in_start..c.in_end];
    if (have.len < 32) return null;
    const n = try wire.messageLength(have[0..32]);
    if (have.len < n) return null; // `receive` makes room
    c.in_start += n;
    return c.messageOf(have[0..n]);
}

/// Whether `next` has a message (or an error) without reading more.
pub fn ready(c: *const Connection) bool {
    if (c.queue_len > 0) return true;
    const have = c.in[c.in_start..c.in_end];
    if (have.len < 32) return false;
    const n = wire.messageLength(have[0..32]) catch return true;
    return have.len >= n;
}

fn messageOf(c: *const Connection, bytes: []const u8) Message {
    return .{ .kind = wire.kindOf(bytes[0]), .seq = wire.widen(c.sent, std.mem.readInt(u16, bytes[2..4], .little)), .bytes = bytes };
}

/// Waits (at startup only) for the reply to request `seq`, keeping
/// events and other errors that come first for `next` (past
/// `max_queued`, the oldest dropped). `RequestFailed` when an error
/// answers it (its code in `last_error`); `Malformed` when a later
/// request's reply comes first (the server skipped it).
pub fn awaitReply(c: *Connection, seq: u64, deadline: i64) Error![]const u8 {
    while (true) {
        const m = (try c.nextRead()) orelse {
            try c.fill(deadline);
            continue;
        };
        switch (m.kind) {
            .reply => {
                if (m.seq == seq) return m.bytes;
                if (m.seq > seq) return error.Malformed;
                // An earlier request's reply nobody waits for: dropped.
            },
            .err => {
                if (m.seq == seq) {
                    c.last_error = m.bytes[1];
                    return error.RequestFailed;
                }
                c.keep(m.bytes);
            },
            .event => if (m.bytes.len == 32) c.keep(m.bytes),
        }
    }
}

/// An extension as QueryExtension answered: its major opcode, first
/// event and first error.
pub const Extension = struct { major: u8, first_event: u8, first_error: u8 };

/// Asks (at startup only) whether the server has each of `names`: every
/// QueryExtension sent, then the answers read, one round trip for all.
/// Null for one it lacks, answers with an error, or gives a major opcode
/// no extension has (they're 128..255).
pub fn queryExtensions(c: *Connection, comptime names: []const []const u8, deadline: i64) Error![names.len]?Extension {
    var seqs: [names.len]u64 = undefined;
    for (names, &seqs) |name, *s| {
        var buf: [32]u8 = undefined;
        var w = wire.Writer.begin(&buf, 98, 0); // QueryExtension
        w.card16(@intCast(name.len));
        w.skip(2);
        w.bytes(name);
        s.* = try c.send(try w.finish(c.setup.maximum_request_length), &.{});
    }
    var out: [names.len]?Extension = @splat(null);
    for (names, seqs, &out) |name, s, *o| {
        const r = c.awaitReply(s, deadline) catch |e| switch (e) {
            error.RequestFailed => {
                log.info("the X server answered QueryExtension {s} with error {d}", .{ name, c.last_error });
                continue;
            },
            else => |x| return x,
        };
        if (r[8] == 0) continue;
        if (r[9] < 128) {
            log.info("the X server's {s} has opcode {d}, no extension's: not used", .{ name, r[9] });
            continue;
        }
        o.* = .{ .major = r[9], .first_event = r[10], .first_error = r[11] };
    }
    return out;
}

/// `next` from the read buffer alone.
fn nextRead(c: *Connection) Error!?Message {
    const kept = c.queue_len;
    c.queue_len = 0;
    defer c.queue_len += kept;
    return c.next();
}

fn keep(c: *Connection, bytes: []const u8) void {
    if (c.queue_len == max_queued) {
        log.debug("dropped an X event read while waiting", .{});
        c.queue_start = (c.queue_start + 1) % max_queued;
        c.queue_len -= 1;
    }
    c.queue[(c.queue_start + c.queue_len) % max_queued] = bytes[0..32].*;
    c.queue_len += 1;
}

/// The monotonic clock in ms.
pub fn now() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

const testing = std.testing;
const Fake = @import("test_server.zig").Fake;

test "x11: $DISPLAY: a local display and screen; a host is remote" {
    const d = try parseDisplay(":1.2");
    try testing.expectEqual(1, d.number);
    try testing.expectEqual(2, d.screen);
    try testing.expectEqualStrings("1", d.numberText());
    try testing.expectEqual(0, (try parseDisplay(":0")).screen);
    try testing.expectEqualStrings("12", (try parseDisplay("unix:12")).numberText());
    try testing.expectEqual(Host.unix, (try parseDisplay("unix:3")).host);
    try testing.expectError(error.RemoteDisplay, parseDisplay("box:0"));
    for ([_][]const u8{ "", "0", ":", ":x", ":1.", ":1.x", ":-1", ":1234567890", ":0.0.0" }) |bad| {
        try testing.expectError(error.InvalidDisplay, parseDisplay(bad));
    }
}

test "x11: $DISPLAY over TCP (#928): localhost, IPv4, [IPv6]; names stay remote" {
    const ssh = try parseDisplay("localhost:10.0");
    try testing.expectEqual(Host.localhost, ssh.host);
    try testing.expectEqual(10, ssh.number);
    try testing.expectEqualStrings("10", ssh.numberText());
    try testing.expectEqual(Host.localhost, (try parseDisplay("LocalHost:1")).host);
    try testing.expectEqual(Host{ .ip4 = .{ 192, 168, 1, 20 } }, (try parseDisplay("192.168.1.20:2.1")).host);
    var v6: [16]u8 = @splat(0);
    v6[15] = 1;
    try testing.expectEqual(Host{ .ip6 = v6 }, (try parseDisplay("[::1]:0")).host);
    const mapped = (try parseDisplay("[::ffff:10.0.0.1]:3")).host;
    try testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 10, 0, 0, 1 }, mapped.ip6[10..]);
    // The highest number with a port.
    try testing.expectEqual(65535 - tcp_port, (try parseDisplay("127.0.0.1:59535")).number);
    try testing.expectError(error.InvalidDisplay, parseDisplay("127.0.0.1:59536"));
    try testing.expectEqual(59536, (try parseDisplay(":59536")).number); // a socket has no port
    // Names, xcb's protocol prefix, DECnet, unbracketed IPv6: remote.
    for ([_][]const u8{ "box:0", "box.example.org:10", "tcp/localhost:0", "1.2.3:0", "256.0.0.1:0", "01.2.3.4:0", "::1:0", "host::0" }) |remote| {
        try testing.expectError(error.RemoteDisplay, parseDisplay(remote));
    }
    const long: [max_host + 1]u8 = @splat('a');
    var buf: [max_host + 8]u8 = undefined;
    for ([_][]const u8{ "[]:0", "[::1:0", "[1.2.3.4]:0", "[fe80::1%eth0]:0", "[::g]:0", try std.fmt.bufPrint(&buf, "{s}:0", .{&long}) }) |bad| {
        try testing.expectError(error.InvalidDisplay, parseDisplay(bad));
    }
}

test "x11: the cookie's address for a TCP peer: loopback is this host, others by family" {
    var v6: [16]u8 = @splat(0);
    v6[15] = 1;
    try testing.expectEqualStrings("box", authAddress(.{ .ip4 = .{ 127, 0, 0, 1 } }, "box").local);
    try testing.expectEqualStrings("box", authAddress(.{ .ip6 = v6 }, "box").local);
    try testing.expectEqualStrings("box", authAddress(.unix, "box").local);
    try testing.expectEqual([4]u8{ 127, 0, 0, 2 }, authAddress(.{ .ip4 = .{ 127, 0, 0, 2 } }, "box").internet);
    var mapped: [16]u8 = @splat(0);
    mapped[10] = 0xff;
    mapped[11] = 0xff;
    mapped[12] = 10;
    mapped[15] = 1;
    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, authAddress(.{ .ip6 = mapped }, "box").internet);
    mapped[12] = 127;
    try testing.expectEqualStrings("box", authAddress(.{ .ip6 = mapped }, "box").local);
    v6[0] = 0xfd;
    try testing.expectEqual(v6, authAddress(.{ .ip6 = v6 }, "box").internet6);
}

test "x11: TCP: a port nobody listens on is refused, a full queue a timeout, a listener connects" {
    const tests = @import("test_server.zig");
    const lo: Host = .{ .ip4 = .{ 127, 0, 0, 1 } };
    // Bound, not listening: nothing else takes the port, connects are reset.
    const closed = try tests.tcpListener(lo, 0, false);
    defer _ = linux.close(closed);
    const cport = try tests.localPort(closed);
    if (cport < tcp_port) return error.SkipZigTest;
    try testing.expectError(error.ConnectionRefused, connectTcp(lo, cport - tcp_port, now() + 1000));
    // A listener: connected, the peer the address asked, TCP_NODELAY on.
    const l = try tests.tcpListener(lo, 0, false);
    defer _ = linux.close(l);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(l, 0)));
    const port = try tests.localPort(l);
    if (port < tcp_port) return error.SkipZigTest;
    const t = try connectTcp(lo, port - tcp_port, now() + 1000);
    defer _ = linux.close(t.fd);
    try testing.expectEqual(lo, t.peer);
    var nodelay: i32 = 0;
    var len: linux.socklen_t = @sizeOf(i32);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.getsockopt(t.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&nodelay), &len)));
    try testing.expect(nodelay != 0);
    const fl: linux.O = @bitCast(@as(u32, @truncate(linux.fcntl(t.fd, linux.F.GETFL, 0))));
    try testing.expect(fl.NONBLOCK);
    // Nobody accepts: the queue fills, and a connect waits to its deadline.
    var held: [8]linux.fd_t = undefined;
    var n: usize = 0;
    defer for (held[0..n]) |h| {
        _ = linux.close(h);
    };
    const timed_out = while (n < held.len) {
        const start = now();
        if (connectTcp(lo, port - tcp_port, now() + 100)) |c| {
            held[n] = c.fd;
            n += 1;
        } else |e| {
            try testing.expectEqual(error.Timeout, e);
            try testing.expect(now() - start < 1000);
            break true;
        }
    } else false;
    try testing.expect(timed_out);
}

test "x11: TCP: the peer is the socket's (0.0.0.0 is loopback); a mapped IPv6 address goes as IPv4" {
    const tests = @import("test_server.zig");
    const lo: Host = .{ .ip4 = .{ 127, 0, 0, 1 } };
    const l = try tests.tcpListener(lo, 0, false);
    defer _ = linux.close(l);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(l, 16))); // nobody accepts
    const port = try tests.localPort(l);
    if (port < tcp_port) return error.SkipZigTest;
    const any = try connectTcp(.{ .ip4 = .{ 0, 0, 0, 0 } }, port - tcp_port, now() + 1000);
    defer _ = linux.close(any.fd);
    try testing.expectEqual(lo, any.peer);
    const mapped = try connectTcp(.{ .ip6 = v4_mapped ++ [4]u8{ 127, 0, 0, 1 } }, port - tcp_port, now() + 1000);
    defer _ = linux.close(mapped.fd);
    try testing.expectEqual(lo, mapped.peer);
}

test "x11: TCP on loopback: a server that isn't root's or ours, or whose owner is unknown, never gets the cookie" {
    const tests = @import("test_server.zig");
    const uid = linux.getuid();
    if (uid == 0) return error.SkipZigTest; // root trusts every server
    const lo: Host = .{ .ip4 = .{ 127, 0, 0, 1 } };
    const l = try tests.tcpListener(lo, 0, false);
    defer _ = linux.close(l);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(l, 16))); // nobody accepts
    const port = try tests.localPort(l);
    if (port < tcp_port) return error.SkipZigTest;
    // Ours: used.
    const t = try connectTcpWith(lo, port - tcp_port, now() + 1000, .{ .uid = uid });
    _ = linux.close(t.fd);
    // Another user's (as this one sees it): refused.
    try testing.expectError(error.AccessDenied, connectTcpWith(lo, port - tcp_port, now() + 1000, .{ .uid = uid +% 1 }));
    // No listing to read: refused, not trusted.
    try testing.expectError(error.AccessDenied, connectTcpWith(lo, port - tcp_port, now() + 1000, .{ .uid = uid, .tcp4 = "/nonexistent/tcp", .tcp6 = "/nonexistent/tcp6" }));
    // A dual-stack server (on ::) taking an IPv4 connection: ours, used.
    if (tests.tcpListener(.{ .ip6 = @splat(0) }, 0, false)) |dual| {
        defer _ = linux.close(dual);
        try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(dual, 16)));
        const dport = try tests.localPort(dual);
        if (dport >= tcp_port) {
            const d = try connectTcpWith(lo, dport - tcp_port, now() + 1000, .{ .uid = uid });
            _ = linux.close(d.fd);
            try testing.expectError(error.AccessDenied, connectTcpWith(lo, dport - tcp_port, now() + 1000, .{ .uid = uid +% 1 }));
        }
    } else |_| {}
    // localhost: 127.0.0.1's server refused, ::1 next (none there): still refused.
    try testing.expectError(error.AccessDenied, connectTcpWith(.localhost, port - tcp_port, now() + 1000, .{ .uid = uid +% 1 }));
}

test "x11: a /proc/net/tcp line: the server's end found by its 4-tuple, its uid read; malformed lines are null" {
    const p = [4]u8{ 127, 0, 0, 1 };
    const want: Want = .{ .local = &p, .local_port = 6010, .remote = &p, .remote_port = 0xb4c2 };
    var lines: [4][160]u8 = undefined;
    // The kernel's words in native order: 127.0.0.1 as 0100007F on x86.
    const word = std.mem.readInt(u32, &p, @import("builtin").cpu.arch.endian());
    const fmt = "   3: {X:0>8}:177A {X:0>8}:B4C2 01 00000000:00000000 00:00000000 00000000  {d}        0 4242 1 0000000000000000 20 4 30 10 -1";
    const ours = try std.fmt.bufPrint(&lines[0], fmt, .{ word, word, @as(u32, 1000) });
    const roots = try std.fmt.bufPrint(&lines[1], fmt, .{ word, word, @as(u32, 0) });
    const theirs = try std.fmt.bufPrint(&lines[2], fmt, .{ word, word, @as(u32, 1001) });
    try testing.expectEqual(Seen.trusted, lineOwner(ours, want, 1000).?.conn);
    try testing.expectEqual(Seen.trusted, lineOwner(roots, want, 1000).?.conn);
    try testing.expectEqual(Seen.foreign, lineOwner(theirs, want, 1000).?.conn);
    // Our own end (local and remote the other way round), another port: not it.
    var mine = want;
    mine.local_port = 0xb4c2;
    mine.remote_port = 6010;
    try testing.expectEqual(Seen.none, lineOwner(ours, mine, 1000).?.conn);
    var from_elsewhere = want;
    from_elsewhere.remote_port = 1;
    try testing.expectEqual(Seen.none, lineOwner(ours, from_elsewhere, 1000).?.conn);
    const other = [4]u8{ 127, 0, 0, 2 };
    var elsewhere = want;
    elsewhere.local = &other;
    try testing.expectEqual(Seen.none, lineOwner(ours, elsewhere, 1000).?.conn);
    // IPv6: four words.
    const p6 = v4_mapped ++ p;
    const want6: Want = .{ .local = &p6, .local_port = 6010, .remote = &p6, .remote_port = 0xb4c2 };
    var w6: [4]u32 = undefined;
    for (&w6, 0..) |*w, i| w.* = std.mem.readInt(u32, p6[i * 4 ..][0..4], @import("builtin").cpu.arch.endian());
    const six = try std.fmt.bufPrint(&lines[3], "   0: {X:0>8}{X:0>8}{X:0>8}{X:0>8}:177A {X:0>8}{X:0>8}{X:0>8}{X:0>8}:B4C2 01 00000000:00000000 00:00000000 00000000  1001        0 7 1", .{ w6[0], w6[1], w6[2], w6[3], w6[0], w6[1], w6[2], w6[3] });
    try testing.expectEqual(Seen.foreign, lineOwner(six, want6, 1000).?.conn);
    // A v4 line read as v6 (or the other way) is malformed.
    try testing.expectEqual(null, lineOwner(ours, want6, 1000));
    try testing.expectEqual(null, lineOwner(six, want, 1000));
    // Malformed: every prefix short of the inode, bad hex, signs, a uid past u32.
    const inode_at = std.mem.indexOf(u8, ours, " 4242").? + 1;
    for (0..inode_at) |n| try testing.expectEqual(null, lineOwner(ours[0..n], want, 1000));
    for ([_][]const u8{
        "   3: 0100007G:177A 0100007F:B4C2 01 0:0 0:0 0 1000",
        "   3: +100007F:177A 0100007F:B4C2 01 0:0 0:0 0 1000",
        "   3: 0100007F:177A 0100007F:+4C2 01 0:0 0:0 0 1000",
        "   3: 0100007F-177A 0100007F:B4C2 01 0:0 0:0 0 1000",
        "   3: 0100007F:177A 0100007F:B4C2 01 0:0 0:0 0 4294967296",
        "   3: 0100007F:177A 0100007F:B4C2 01 0:0 0:0 0 -1",
        "   3: 0100007F:177A 0100007F:B4C2 01 0:0 0:0 0 +0",
        "   3 0100007F:177A 0100007F:B4C2 01 0:0 0:0 0 1000",
    }) |bad| try testing.expectEqual(null, lineOwner(bad, want, 1000));
    // Byte flips: never a panic.
    var flip: [160]u8 = undefined;
    for (0..ours.len) |i| {
        @memcpy(flip[0..ours.len], ours);
        flip[i] ^= 0x5a;
        _ = lineOwner(flip[0..ours.len], want, 1000);
    }
}

test "x11: a /proc/net/tcp listing read in pieces: the header skipped, long or malformed lines unreadable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache/tmp/{s}/tcp", .{tmp.sub_path}, 0);
    const p = [4]u8{ 127, 0, 0, 1 };
    const want: Want = .{ .local = &p, .local_port = 6010, .remote = &p, .remote_port = 0xb4c2 };
    const word = std.mem.readInt(u32, &p, @import("builtin").cpu.arch.endian());
    const header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n";
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    // Many other sockets first, so the one asked for is past the first read.
    try text.appendSlice(testing.allocator, header);
    for (0..100) |i| try text.print(testing.allocator, "  {d}: {X:0>8}:{X:0>4} 00000000:0000 0A 00000000:00000000 00:00000000 00000000  0        0 1 1\n", .{ i, word, i });
    const write = struct {
        fn at(dir: std.testing.TmpDir, bytes: []const u8) !void {
            try dir.dir.writeFile(std.testing.io, .{ .sub_path = "tcp", .data = bytes });
        }
    }.at;
    try write(tmp, text.items);
    try testing.expectEqual(Seen.none, scanOwners(path, want, 1000).conn);
    const base = text.items.len;
    try text.print(testing.allocator, "  100: {X:0>8}:177A {X:0>8}:B4C2 01 00000000:00000000 00:00000000 00000000  1001        0 9 1", .{ word, word });
    try write(tmp, text.items); // the last line with no newline
    try testing.expectEqual(Seen.foreign, scanOwners(path, want, 1000).conn);
    try testing.expectEqual(Seen.trusted, scanOwners(path, want, 1001).conn);
    // The header alone isn't a socket; nothing there is none.
    try write(tmp, header);
    try testing.expectEqual(Seen.none, scanOwners(path, want, 1000).conn);
    try write(tmp, "");
    try testing.expectEqual(Seen.none, scanOwners(path, want, 1000).conn);
    // A malformed line anywhere, or one past max_tcp_line: unreadable.
    text.shrinkRetainingCapacity(base);
    try text.appendSlice(testing.allocator, "  100: nonsense\n");
    try write(tmp, text.items);
    try testing.expectEqual(Seen.unreadable, scanOwners(path, want, 1000).conn);
    text.shrinkRetainingCapacity(base);
    try text.appendNTimes(testing.allocator, 'x', 5000);
    try text.appendSlice(testing.allocator, "\n");
    try write(tmp, text.items);
    try testing.expectEqual(Seen.unreadable, scanOwners(path, want, 1000).conn);
    try testing.expectEqual(Seen.unreadable, scanOwners("/nonexistent/tcp", want, 1000).conn);
}

test "x11: another machine's server is taken as it is, unless this machine lists it as another's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache/tmp/{s}/tcp", .{tmp.sub_path}, 0);
    const server: End = .{ .host = .{ .ip4 = .{ 10, 0, 0, 1 } }, .port = 6010 };
    const us: End = .{ .host = .{ .ip4 = .{ 10, 0, 0, 2 } }, .port = 0xb4c2 };
    const owners: Owners = .{ .tcp4 = path, .tcp6 = "/nonexistent/tcp6", .uid = 1000 };
    const e = @import("builtin").cpu.arch.endian();
    const s = std.mem.readInt(u32, &server.host.ip4, e);
    const u = std.mem.readInt(u32, &us.host.ip4, e);
    var line: [256]u8 = undefined;
    const fmt = "sl local rem\n   0: {X:0>8}:177A {X:0>8}:B4C2 01 00000000:00000000 00:00000000 00000000  {d}        0 1 1\n";
    // Not listed (another machine's), or unreadable: taken.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tcp", .data = "sl local rem\n" });
    try testing.expect(serverTrusted(server, us, owners));
    try testing.expect(serverTrusted(server, us, .{ .tcp4 = "/nonexistent/tcp", .tcp6 = "/nonexistent/tcp6", .uid = 1000 }));
    // Listed (this machine's own address): its owner decides.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tcp", .data = try std.fmt.bufPrint(&line, fmt, .{ s, u, @as(u32, 1001) }) });
    try testing.expect(!serverTrusted(server, us, owners));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tcp", .data = try std.fmt.bufPrint(&line, fmt, .{ s, u, @as(u32, 1000) }) });
    try testing.expect(serverTrusted(server, us, owners));
    // On loopback, the same listing missing: not used.
    const lo_server: End = .{ .host = .{ .ip4 = .{ 127, 0, 0, 1 } }, .port = 6010 };
    const lo_us: End = .{ .host = .{ .ip4 = .{ 127, 0, 0, 1 } }, .port = 0xb4c2 };
    try testing.expect(!serverTrusted(lo_server, lo_us, owners));
    // All of 127/8 is loopback.
    const lo_other: End = .{ .host = .{ .ip4 = .{ 127, 1, 2, 3 } }, .port = 6010 };
    try testing.expect(!serverTrusted(lo_other, lo_us, owners));
}

test "x11: a /proc/net/tcp line with no socket file (inode 0) is an orphan; a listener on the server's port read apart" {
    const p = [4]u8{ 127, 0, 0, 1 };
    const wild: [4]u8 = @splat(0);
    const want: Want = .{ .local = &p, .local_port = 6010, .remote = &p, .remote_port = 0xb4c2, .listen = &.{ &p, &wild } };
    const word = std.mem.readInt(u32, &p, @import("builtin").cpu.arch.endian());
    var b: [200]u8 = undefined;
    const conn = "   3: {X:0>8}:177A {X:0>8}:B4C2 {s} 00000000:00000000 00:00000000 00000000  {d}        0 {s} 1";
    // TIME_WAIT (06) and not yet accepted (01): root's or ours, no file.
    try testing.expectEqual(Seen.orphan, lineOwner(try std.fmt.bufPrint(&b, conn, .{ word, word, "06", @as(u32, 0), "0" }), want, 1000).?.conn);
    try testing.expectEqual(Seen.orphan, lineOwner(try std.fmt.bufPrint(&b, conn, .{ word, word, "01", @as(u32, 1000), "0" }), want, 1000).?.conn);
    try testing.expectEqual(Seen.foreign, lineOwner(try std.fmt.bufPrint(&b, conn, .{ word, word, "01", @as(u32, 1001), "0" }), want, 1000).?.conn);
    try testing.expectEqual(Seen.trusted, lineOwner(try std.fmt.bufPrint(&b, conn, .{ word, word, "01", @as(u32, 0), "77" }), want, 1000).?.conn);
    // Listeners (0A) at the server's address or the wildcard, on its port.
    const lst = "   4: {X:0>8}:{X:0>4} 00000000:0000 {s} 00000000:00000000 00:00000000 00000000  {d}        0 {s} 1";
    try testing.expectEqual(Seen.trusted, lineOwner(try std.fmt.bufPrint(&b, lst, .{ word, 6010, "0A", @as(u32, 1000), "9" }), want, 1000).?.listen);
    try testing.expectEqual(Seen.trusted, lineOwner(try std.fmt.bufPrint(&b, lst, .{ 0, 6010, "0A", @as(u32, 0), "9" }), want, 1000).?.listen);
    try testing.expectEqual(Seen.foreign, lineOwner(try std.fmt.bufPrint(&b, lst, .{ 0, 6010, "0A", @as(u32, 1001), "9" }), want, 1000).?.listen);
    // A listener with no file is no one's we know.
    try testing.expectEqual(Seen.foreign, lineOwner(try std.fmt.bufPrint(&b, lst, .{ word, 6010, "0A", @as(u32, 0), "0" }), want, 1000).?.listen);
    // Another port, another address, another state: not a listener of it.
    try testing.expectEqual(Seen.none, lineOwner(try std.fmt.bufPrint(&b, lst, .{ word, 6011, "0A", @as(u32, 1001), "9" }), want, 1000).?.listen);
    try testing.expectEqual(Seen.none, lineOwner(try std.fmt.bufPrint(&b, lst, .{ word + 1, 6010, "0A", @as(u32, 1001), "9" }), want, 1000).?.listen);
    try testing.expectEqual(Seen.none, lineOwner(try std.fmt.bufPrint(&b, lst, .{ word, 6010, "07", @as(u32, 1001), "9" }), want, 1000).?.listen);
    // A malformed inode or state, or none: the line is malformed.
    for ([_][]const u8{ "x", "-1", "+0", "1a", "18446744073709551616" }) |bad|
        try testing.expectEqual(null, lineOwner(try std.fmt.bufPrint(&b, conn, .{ word, word, "01", @as(u32, 0), bad }), want, 1000));
    for ([_][]const u8{ "0G", "00A", "A", "+A" }) |bad|
        try testing.expectEqual(null, lineOwner(try std.fmt.bufPrint(&b, conn, .{ word, word, bad, @as(u32, 0), "9" }), want, 1000));
    const no_inode = try std.fmt.bufPrint(&b, conn, .{ word, word, "01", @as(u32, 0), "9" });
    try testing.expectEqual(null, lineOwner(no_inode[0 .. std.mem.lastIndexOf(u8, no_inode, " 9 1").? + 1], want, 1000));
}

test "x11: a connection listed with no socket file is decided by every listener on the server's port, root's or ours, none refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b4: [96]u8 = undefined;
    var b6: [96]u8 = undefined;
    const tcp4 = try std.fmt.bufPrintSentinel(&b4, ".zig-cache/tmp/{s}/tcp", .{tmp.sub_path}, 0);
    const tcp6 = try std.fmt.bufPrintSentinel(&b6, ".zig-cache/tmp/{s}/tcp6", .{tmp.sub_path}, 0);
    const owners: Owners = .{ .tcp4 = tcp4, .tcp6 = tcp6, .uid = 1000 };
    const server: End = .{ .host = .{ .ip4 = .{ 127, 0, 0, 1 } }, .port = 6010 };
    const us: End = .{ .host = .{ .ip4 = .{ 127, 0, 0, 1 } }, .port = 0xb4c2 };
    const e = @import("builtin").cpu.arch.endian();
    const w = std.mem.readInt(u32, &server.host.ip4, e);
    const header = "sl local rem\n";
    // The server closed first: its end in TIME_WAIT, uid 0, inode 0.
    const tw = "   0: {X:0>8}:177A {X:0>8}:B4C2 06 00000000:00000000 03:00000000 00000000     0        0 0 3\n";
    const lst = "   1: {X:0>8}:177A 00000000:0000 0A 00000000:00000000 00:00000000 00000000  {d}        0 4242 1\n";
    const lst6 = "   1: 00000000000000000000000000000000:177A 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  {d}        0 4243 1\n";
    var text: [600]u8 = undefined;
    var text6: [600]u8 = undefined;
    const put = struct {
        fn at(dir: std.testing.TmpDir, name: []const u8, bytes: []const u8) !void {
            try dir.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
        }
    }.at;
    try put(tmp, "tcp6", header);
    // Beside another user's listener: refused.
    try put(tmp, "tcp", try std.fmt.bufPrint(&text, header ++ tw ++ lst, .{ w, w, w, @as(u32, 1001) }));
    try testing.expect(!serverTrusted(server, us, owners));
    // Beside ours (on 127.0.0.1 or 0.0.0.0) or root's: used.
    try put(tmp, "tcp", try std.fmt.bufPrint(&text, header ++ tw ++ lst, .{ w, w, w, @as(u32, 1000) }));
    try testing.expect(serverTrusted(server, us, owners));
    try put(tmp, "tcp", try std.fmt.bufPrint(&text, header ++ tw ++ lst, .{ w, w, @as(u32, 0), @as(u32, 0) }));
    try testing.expect(serverTrusted(server, us, owners));
    // Ours on 127.0.0.1, another's on :: (tcp6): refused.
    try put(tmp, "tcp", try std.fmt.bufPrint(&text, header ++ tw ++ lst, .{ w, w, w, @as(u32, 1000) }));
    try put(tmp, "tcp6", try std.fmt.bufPrint(&text6, header ++ lst6, .{@as(u32, 1001)}));
    try testing.expect(!serverTrusted(server, us, owners));
    // tcp6 unreadable: the listeners aren't all known, refused.
    try testing.expect(!serverTrusted(server, us, .{ .tcp4 = tcp4, .tcp6 = "/nonexistent/tcp6", .uid = 1000 }));
    // No listener at all: refused.
    try put(tmp, "tcp6", header);
    try put(tmp, "tcp", try std.fmt.bufPrint(&text, header ++ tw, .{ w, w }));
    try testing.expect(!serverTrusted(server, us, owners));
    // On ::1, the listener on ::.
    const server6: End = .{ .host = .{ .ip6 = loopback6 }, .port = 6010 };
    const us6: End = .{ .host = .{ .ip6 = loopback6 }, .port = 0xb4c2 };
    const tw6 = "   0: 00000000000000000000000001000000:177A 00000000000000000000000001000000:B4C2 06 00000000:00000000 03:00000000 00000000     0        0 0 3\n";
    if (e == .little) {
        try put(tmp, "tcp6", try std.fmt.bufPrint(&text6, header ++ tw6 ++ lst6, .{@as(u32, 1001)}));
        try testing.expect(!serverTrusted(server6, us6, owners));
        try put(tmp, "tcp6", try std.fmt.bufPrint(&text6, header ++ tw6 ++ lst6, .{@as(u32, 1000)}));
        try testing.expect(serverTrusted(server6, us6, owners));
        try put(tmp, "tcp6", header ++ tw6);
        try testing.expect(!serverTrusted(server6, us6, owners));
    }
    // The server's end listed here proves it's on this machine, whatever
    // the addresses say: an orphan with no listener known refused.
    const lan: End = .{ .host = .{ .ip4 = .{ 10, 0, 0, 5 } }, .port = 6010 };
    const lan_us: End = .{ .host = .{ .ip4 = .{ 10, 0, 0, 6 } }, .port = 0xb4c2 };
    try put(tmp, "tcp6", header);
    try put(tmp, "tcp", try std.fmt.bufPrint(&text, header ++ tw, .{ std.mem.readInt(u32, &lan.host.ip4, e), std.mem.readInt(u32, &lan_us.host.ip4, e) }));
    try testing.expect(!serverTrusted(lan, lan_us, owners));
}

test "x11: a server at our own end's address is on this machine: checked and failing closed as loopback" {
    const lan: Host = .{ .ip4 = .{ 10, 0, 0, 5 } };
    try testing.expect(onThisMachine(lan, lan));
    try testing.expect(!onThisMachine(lan, .{ .ip4 = .{ 10, 0, 0, 6 } }));
    try testing.expect(onThisMachine(.{ .ip4 = .{ 127, 0, 0, 2 } }, .{ .ip4 = .{ 127, 0, 0, 1 } }));
    const six: Host = .{ .ip6 = .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5 } };
    try testing.expect(onThisMachine(six, six));
    try testing.expect(!onThisMachine(six, .{ .ip6 = loopback6 }));
    try testing.expect(onThisMachine(.{ .ip6 = loopback6 }, .{ .ip6 = loopback6 }));
    // DISPLAY=10.0.0.5:10 on 10.0.0.5 itself, no listing to read: refused,
    // where another machine's would be taken.
    const none: Owners = .{ .tcp4 = "/nonexistent/tcp", .tcp6 = "/nonexistent/tcp6", .uid = 1000 };
    try testing.expect(!serverTrusted(.{ .host = lan, .port = 6010 }, .{ .host = lan, .port = 0xb4c2 }, none));
    try testing.expect(serverTrusted(.{ .host = lan, .port = 6010 }, .{ .host = .{ .ip4 = .{ 10, 0, 0, 6 } }, .port = 0xb4c2 }, none));
    // A real one on a local non-loopback address, when this machine has one.
    const tests = @import("test_server.zig");
    const uid = linux.getuid();
    if (uid == 0) return;
    const probe = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(probe) != .SUCCESS) return;
    const pfd: linux.fd_t = @intCast(probe);
    var to: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, 9), .addr = @bitCast([4]u8{ 192, 0, 2, 1 }) };
    const routed = linux.errno(linux.connect(pfd, @ptrCast(&to), @sizeOf(linux.sockaddr.in))) == .SUCCESS;
    const mine = if (routed) endOf(pfd, .local) else null;
    _ = linux.close(pfd);
    const addr = (mine orelse return).host;
    if (isLoopback(addr)) return;
    const l = tests.tcpListener(addr, 0, false) catch return;
    defer _ = linux.close(l);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(l, 16)));
    const port = try tests.localPort(l);
    if (port < tcp_port) return;
    const t = try connectTcpWith(addr, port - tcp_port, now() + 1000, .{ .uid = uid });
    _ = linux.close(t.fd);
    try testing.expectError(error.AccessDenied, connectTcpWith(addr, port - tcp_port, now() + 1000, .{ .uid = uid +% 1 }));
    try testing.expectError(error.AccessDenied, connectTcpWith(addr, port - tcp_port, now() + 1000, .{ .uid = uid, .tcp4 = "/nonexistent/tcp", .tcp6 = "/nonexistent/tcp6" }));
}

test "x11: no fds over TCP: a request with one is refused, nothing queued" {
    const f = try Fake.start(.{});
    defer f.stop();
    var c = try open(testing.allocator, f.takeClient(), null, 0, 1000);
    defer c.close();
    try f.waitSetup();
    c.transport = .tcp;
    const m = try @import("present.zig").Memory.make(4096);
    var mem = m;
    defer mem.free();
    const before = c.sent;
    try testing.expectError(error.Unexpected, c.send(&.{ 127, 0, 1, 0 }, &.{mem.fd}));
    try testing.expectEqual(before, c.sent);
    try testing.expectEqual(0, c.out_fds_len);
    try testing.expectEqual(before + 1, try c.send(&.{ 127, 0, 1, 0 }, &.{}));
}

test "x11: setup over TCP: the cookie goes, a silent server times out, a hang-up is a disconnect" {
    const lo: Host = .{ .ip4 = .{ 127, 0, 0, 1 } };
    {
        const f = try Fake.startTcp(.{}, lo);
        defer f.stop();
        const t = try connectTcp(lo, f.port - tcp_port, now() + 1000);
        var c = try open(testing.allocator, t.fd, "0123456789abcdef", 0, 1000);
        defer c.close();
        try f.waitSetup();
        try testing.expectEqualStrings("0123456789abcdef", f.cookie());
    }
    {
        const f = try Fake.startTcp(.{ .setup = .silent }, lo);
        defer f.stop();
        const t = try connectTcp(lo, f.port - tcp_port, now() + 1000);
        try testing.expectError(error.Timeout, open(testing.allocator, t.fd, null, 0, 50));
    }
    {
        const f = try Fake.startTcp(.{ .setup = .hang_up }, lo);
        defer f.stop();
        const t = try connectTcp(lo, f.port - tcp_port, now() + 1000);
        try testing.expectError(error.Disconnected, open(testing.allocator, t.fd, null, 0, 1000));
    }
}

test "x11: connect tries the abstract socket, then the file; nothing there is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try testing.expectError(error.ConnectionRefused, connectIn(dir, 3, now() + 1000));

    // A file socket.
    const file = try listenAt(dir, 3, false);
    defer _ = linux.close(file);
    const a = try connectIn(dir, 3, now() + 1000);
    _ = linux.close(a);
    // An abstract one is taken first.
    const abs = try listenAt(dir, 3, true);
    defer _ = linux.close(abs);
    const b = try connectIn(dir, 3, now() + 1000);
    defer _ = linux.close(b);
    var pending = [_]linux.pollfd{.{ .fd = abs, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, linux.poll(&pending, 1, 0));

    // A file socket the app may not write to: AccessDenied.
    const denied = try listenAt(dir, 4, false);
    defer _ = linux.close(denied);
    var path_buf: [128]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&path_buf, "{s}/X4", .{dir}, 0);
    _ = linux.chmod(p, 0);
    if (linux.getuid() != 0) try testing.expectError(error.AccessDenied, connectIn(dir, 4, now() + 1000));
    const long: [120]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, connectIn(&long, 0, now() + 1000));
}

test "x11: a socket that isn't root's or ours is never used, abstract or file" {
    // A squatter: here our own sockets, taken as another user's by
    // trusting someone else.
    if (linux.getuid() == 0) return error.SkipZigTest; // root's peers are trusted
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const abs = try listenAt(dir, 5, true);
    defer _ = linux.close(abs);
    const file = try listenAt(dir, 5, false);
    defer _ = linux.close(file);
    try testing.expectError(error.AccessDenied, connectAs(dir, 5, now() + 1000, linux.getuid() +% 1));
    // Trusted, the abstract one is taken.
    const fd = try connectAs(dir, 5, now() + 1000, linux.getuid());
    defer _ = linux.close(fd);
    var at_abs = [_]linux.pollfd{.{ .fd = abs, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, linux.poll(&at_abs, 1, 0));
}

test "x11: an abstract socket that fails or is full gives way to the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const abs = try listenAt(dir, 7, true);
    defer _ = linux.close(abs);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(abs, 0)));
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    const name = try std.fmt.bufPrint(addr.path[1..], "{s}/X7", .{dir});
    const len: u32 = @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + name.len);
    var held: [8]linux.fd_t = undefined;
    var n: usize = 0;
    defer for (held[0..n]) |h| {
        _ = linux.close(h);
    };
    while (n < held.len) {
        const h: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK, 0));
        held[n] = h;
        n += 1;
        if (linux.errno(linux.connect(h, &addr, len)) == .AGAIN) break;
    }
    const file = try listenAt(dir, 7, false);
    defer _ = linux.close(file);
    const t = now();
    const fd = try connectIn(dir, 7, now() + 1000);
    defer _ = linux.close(fd);
    try testing.expect(now() - t < 500); // the full abstract queue not waited on
    var at_file = [_]linux.pollfd{.{ .fd = file, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, linux.poll(&at_file, 1, 0));
}

test "x11: a server whose queue stays full is a timeout, not a hang" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const l = try listenAt(dir, 6, false);
    defer _ = linux.close(l);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(l, 0)));
    // Fill its queue (nobody accepts).
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    _ = try std.fmt.bufPrint(&addr.path, "{s}/X6", .{dir});
    var held: [8]linux.fd_t = undefined;
    var n: usize = 0;
    defer for (held[0..n]) |fd| {
        _ = linux.close(fd);
    };
    while (n < held.len) {
        const fd: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK, 0));
        held[n] = fd;
        n += 1;
        if (linux.errno(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un))) == .AGAIN) break;
    }
    const t = now();
    try testing.expectError(error.Timeout, connectIn(dir, 6, now() + 50));
    try testing.expect(now() - t < 1000);
}

test "x11: requests the server doesn't read wait in the out buffer, fds with them, up to its limit" {
    const f = try Fake.start(.{});
    defer f.stop();
    var c = try open(testing.allocator, f.takeClient(), null, 0, 1000);
    defer c.close();
    try f.waitSetup();
    f.pause(true);
    var buf: [128 << 10]u8 = undefined;
    var w = wire.Writer.begin(&buf, 127, 0); // NoOperation, as long as a strip
    w.skip(buf.len - 4);
    const big = try w.finish(1 << 20);
    var sent: u64 = 0;
    // Until the fake's reader has stopped, what's queued may still drain:
    // fill, flush, until it holds and bytes wait.
    for (0..5000) |_| {
        while (!c.wantsWrite()) sent = try c.send(big, &.{});
        if (f.isHeld()) {
            c.flush() catch {};
            if (c.wantsWrite()) break;
        }
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    } else return error.Timeout;
    // One with an fd behind it: it goes when its bytes do.
    const m = try @import("present.zig").Memory.make(4096);
    var mem = m;
    defer mem.free();
    sent = try c.send(&.{ 127, 0, 1, 0 }, &.{mem.fd});
    try testing.expect(c.queued() > 0);
    // Past the limit: Stalled, nothing queued.
    c.out_limit = c.queued();
    const before = c.queued();
    try testing.expectError(error.Stalled, c.send(&.{ 127, 0, 1, 0 }, &.{}));
    try testing.expectEqual(before, c.queued());
    f.pause(false);
    while (c.wantsWrite()) {
        var pf = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.OUT, .revents = 0 }};
        _ = linux.poll(&pf, 1, 1000);
        try c.flush();
    }
    try f.waitSeq(sent);
    try testing.expectEqual(sent, f.count(127, null));
    try testing.expectEqual(1, f.fdsReceived());
}

/// A listening socket at `dir`/X`n` (test-only), abstract or a file.
fn listenAt(dir: []const u8, n: u32, abstract: bool) !linux.fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    const at: usize = if (abstract) 1 else 0;
    const name = try std.fmt.bufPrint(addr.path[at..], "{s}/X{d}", .{ dir, n });
    const len: u32 = if (abstract) @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + name.len) else @sizeOf(linux.sockaddr.un);
    const fd: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    try testing.expectEqual(.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&addr), len)));
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(fd, 4)));
    return fd;
}

test "x11: setup over the fake server: accepted, refused, or never answered" {
    {
        const f = try Fake.start(.{});
        defer f.stop();
        var c = try open(testing.allocator, f.takeClient(), "0123456789abcdef", 0, 1000);
        defer c.close();
        try testing.expectEqual(0x100, c.setup.screen.root);
        try f.waitSetup();
        try testing.expectEqualStrings("0123456789abcdef", f.cookie());
        // XIDs: the base with values under the mask.
        try testing.expectEqual(0x0400001, try c.newId());
        try testing.expectEqual(0x0400002, try c.newId());
    }
    {
        const f = try Fake.start(.{ .setup = .refuse });
        defer f.stop();
        try testing.expectError(error.Refused, open(testing.allocator, f.takeClient(), null, 0, 1000));
    }
    {
        const f = try Fake.start(.{ .setup = .silent });
        defer f.stop();
        try testing.expectError(error.Timeout, open(testing.allocator, f.takeClient(), null, 0, 50));
    }
    {
        const f = try Fake.start(.{ .setup = .hang_up });
        defer f.stop();
        try testing.expectError(error.Disconnected, open(testing.allocator, f.takeClient(), null, 0, 1000));
    }
    {
        const f = try Fake.start(.{ .test_setup = .{ .class = 3 } });
        defer f.stop();
        try testing.expectError(error.Unsupported, open(testing.allocator, f.takeClient(), null, 0, 1000));
    }
    {
        const f = try Fake.start(.{});
        defer f.stop();
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(error.OutOfMemory, open(failing.allocator(), f.takeClient(), null, 0, 1000));
    }
}

test "x11: XIDs run out at the end of the mask" {
    var c: Connection = .{ .fd = -1, .gpa = testing.allocator, .setup = undefined };
    c.setup.resource_id_base = 0x200;
    c.setup.resource_id_mask = 0x0c;
    try testing.expectEqual(0x204, try c.newId());
    try testing.expectEqual(0x208, try c.newId());
    try testing.expectEqual(0x20c, try c.newId());
    try testing.expectError(error.OutOfIds, c.newId());
}

test "x11: framing over the wire: events queued while waiting, stray replies dropped, errors, huge lengths" {
    const f = try Fake.start(.{});
    defer f.stop();
    var c = try open(testing.allocator, f.takeClient(), null, 0, 1000);
    defer c.close();
    try f.waitSetup();
    // Three requests; the server answers the third after an event, an
    // error for the first and a stray reply for the second.
    var buf: [8]u8 = undefined;
    var w = wire.Writer.begin(&buf, 127, 0); // NoOperation
    const nop = try w.finish(100);
    _ = try c.send(nop, &.{});
    _ = try c.send(nop, &.{});
    const third = try c.send(nop, &.{});
    var msgs: [4 * 32]u8 = @splat(0);
    msgs[0] = 12; // Expose
    std.mem.writeInt(u16, msgs[2..4], 1, .little);
    msgs[32] = 0; // an error for request 1
    msgs[33] = 3;
    std.mem.writeInt(u16, msgs[34..36], 1, .little);
    msgs[64] = 1; // a reply to 2 nobody waits for
    std.mem.writeInt(u16, msgs[66..68], 2, .little);
    msgs[96] = 1; // the reply
    std.mem.writeInt(u16, msgs[98..100], 3, .little);
    msgs[104] = 42;
    f.send(&msgs);
    const reply = try c.awaitReply(third, now() + 1000);
    try testing.expectEqual(42, reply[8]);
    const e1 = (try c.next()).?;
    try testing.expectEqual(wire.Kind.event, e1.kind);
    try testing.expectEqual(1, e1.seq);
    const e2 = (try c.next()).?;
    try testing.expectEqual(wire.Kind.err, e2.kind);
    try testing.expectEqual(3, e2.bytes[1]);
    try testing.expectEqual(null, try c.next());

    // An error answering the request waited on.
    const fourth = try c.send(nop, &.{});
    var err: [32]u8 = @splat(0);
    err[1] = 10;
    std.mem.writeInt(u16, err[2..4], @truncate(fourth), .little);
    f.send(&err);
    try testing.expectError(error.RequestFailed, c.awaitReply(fourth, now() + 1000));
    try testing.expectEqual(10, c.last_error);

    // A later request's reply before the one waited on.
    const fifth = try c.send(nop, &.{});
    _ = try c.send(nop, &.{});
    var later: [32]u8 = @splat(0);
    later[0] = 1;
    std.mem.writeInt(u16, later[2..4], @truncate(fifth + 1), .little);
    f.send(&later);
    try testing.expectError(error.Malformed, c.awaitReply(fifth, now() + 1000));

    // A reply longer than any zui takes.
    var huge: [32]u8 = @splat(0);
    huge[0] = 1;
    std.mem.writeInt(u32, huge[4..8], 0x4000_0000, .little);
    f.send(&huge);
    while (!try c.receive()) {}
    try testing.expectError(error.Malformed, c.next());
}

test "x11: past max_queued events while waiting the oldest go; a GenericEvent is passed over" {
    const f = try Fake.start(.{});
    defer f.stop();
    var c = try open(testing.allocator, f.takeClient(), null, 0, 1000);
    defer c.close();
    try f.waitSetup();
    const seq = try c.send(&.{ 127, 0, 1, 0 }, &.{});
    var msgs: [(max_queued + 6) * 32 + 64 + 32]u8 = @splat(0);
    for (0..max_queued + 6) |i| {
        msgs[i * 32] = 12; // Expose, numbered by its x
        std.mem.writeInt(u16, msgs[i * 32 + 8 ..][0..2], @intCast(i), .little);
    }
    const g = (max_queued + 6) * 32;
    msgs[g] = wire.generic_event; // 32 bytes and 32 more
    std.mem.writeInt(u32, msgs[g + 4 ..][0..4], 8, .little);
    msgs[g + 64] = 1; // the reply
    std.mem.writeInt(u16, msgs[g + 66 ..][0..2], @truncate(seq), .little);
    f.send(&msgs);
    _ = try c.awaitReply(seq, now() + 1000);
    for (6..max_queued + 6) |i| {
        const m = (try c.next()).?;
        try testing.expectEqual(i, std.mem.readInt(u16, m.bytes[8..10], .little));
    }
    try testing.expectEqual(null, try c.next());
}

test "x11: a long reply in pieces grows the buffer; numbers widen past 65536 requests" {
    const f = try Fake.start(.{});
    defer f.stop();
    var c = try open(testing.allocator, f.takeClient(), null, 0, 1000);
    defer c.close();
    try f.waitSetup();
    c.sent = 70_000; // as if that many went before
    var buf: [8]u8 = undefined;
    var w = wire.Writer.begin(&buf, 127, 0);
    const seq = try c.send(try w.finish(100), &.{});
    const big = try testing.allocator.alloc(u8, 200_032);
    defer testing.allocator.free(big);
    @memset(big, 7);
    big[0] = 1;
    std.mem.writeInt(u16, big[2..4], @truncate(seq), .little);
    std.mem.writeInt(u32, big[4..8], 200_000 / 4, .little);
    f.send(big);
    const reply = try c.awaitReply(seq, now() + 2000);
    try testing.expectEqual(200_032, reply.len);
    try testing.expectEqual(7, reply[200_031]);
    try testing.expectEqual(70_001, seq);
}

test "x11: close writes what's queued that the socket takes now" {
    const f = try Fake.start(.{});
    defer f.stop();
    var c = try open(testing.allocator, f.takeClient(), null, 0, 1000);
    try f.waitSetup();
    // A request left queued (the socket was full when it was sent) that
    // the socket has room for by now.
    try c.reserve(4);
    @memcpy(c.out[c.out_len..][0..4], &[_]u8{ 127, 0, 1, 0 }); // NoOperation
    c.out_len += 4;
    c.sent += 1;
    const sent = c.sent;
    c.close();
    try f.waitSeq(sent);
}
