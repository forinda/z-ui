// SPDX-License-Identifier: MIT

//! A client connection to an X server over its Unix socket (X protocol,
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
//! Only blocking calls zui makes are at startup: the setup and the few
//! replies a window waits for before it shows (atoms, extensions:
//! `awaitReply`, with the same deadline). After that `Window.wait` polls
//! the socket and `receive` never blocks.
//!
//! Linux only (raw syscalls via std.os.linux).

const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire.zig");
const log = std.log.scoped(.x11);

const Connection = @This();

/// How long the setup and startup replies may take before `Timeout`.
pub const setup_timeout_ms = 5000;
/// Where the server's sockets are.
pub const socket_dir = "/tmp/.X11-unix";
/// Server messages read while waiting for a reply, kept for `next`.
pub const max_queued = 64;
/// The most fds sent with a request.
const max_fds = 4;

fd: linux.fd_t,
gpa: std.mem.Allocator,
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

/// What a connection's calls fail with: `Disconnected` (the server hung
/// up), `Malformed` (it sent what no server sends: the connection can't
/// go on), `Timeout` (no answer at startup), `RequestFailed` (an error
/// answered the request waited on; its code in `Message.bytes[1]`).
pub const Error = error{ Disconnected, Malformed, Unexpected, OutOfIds, OutOfMemory, TooLarge, Timeout, RequestFailed };

/// A display as `$DISPLAY` names it: `[unix]:number[.screen]`.
pub const Display = struct {
    number: u32,
    screen: u32,
    /// The number as written (for Xauthority).
    text: [10]u8 = undefined,
    text_len: usize = 0,

    pub fn numberText(d: *const Display) []const u8 {
        return d.text[0..d.text_len];
    }
};

/// Reads `$DISPLAY`: `:0`, `:1.2`, `unix:0`. A host before the colon
/// (`localhost:10`, `box:0`, ssh's forwarding) is `RemoteDisplay`;
/// anything else not of that form `InvalidDisplay`.
// ponytail: Unix sockets only; TCP displays (#928) and xcb's
// `protocol/host:n` and macOS launchd paths aren't read.
pub fn parseDisplay(text: []const u8) error{ InvalidDisplay, RemoteDisplay }!Display {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.InvalidDisplay;
    const host = text[0..colon];
    const rest = text[colon + 1 ..];
    const dot = std.mem.indexOfScalar(u8, rest, '.');
    const num = rest[0 .. dot orelse rest.len];
    var d: Display = .{ .number = digits(num) orelse return error.InvalidDisplay, .screen = 0 };
    if (dot) |i| d.screen = digits(rest[i + 1 ..]) orelse return error.InvalidDisplay;
    if (host.len > 0 and !std.mem.eql(u8, host, "unix")) return error.RemoteDisplay;
    @memcpy(d.text[0..num.len], num);
    d.text_len = num.len;
    return d;
}

/// 1 to 9 decimal digits.
fn digits(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 9) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// Connects to display `number`'s socket in `dir` (`socket_dir`): the
/// abstract name `@<dir>/X<n>` first, as xcb on Linux, then the file.
/// `ConnectionRefused` when neither answers (no server there);
/// `AccessDenied` for a socket the app may not open.
pub fn connectIn(dir: []const u8, number: u32) error{ ConnectionRefused, AccessDenied, NameTooLong, Unexpected }!linux.fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    const name = std.fmt.bufPrint(addr.path[1..], "{s}/X{d}", .{ dir, number }) catch return error.NameTooLong;
    if (name.len + 1 >= addr.path.len) return error.NameTooLong;
    // Abstract: a leading NUL, the address as long as the name.
    const abstract_len: u32 = @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + name.len);
    if (try connectTo(&addr, abstract_len)) |fd| return fd;
    std.mem.copyForwards(u8, addr.path[0..name.len], name);
    addr.path[name.len] = 0;
    return try connectTo(&addr, @sizeOf(linux.sockaddr.un)) orelse error.ConnectionRefused;
}

/// One connect: the socket, or null when nothing is there.
fn connectTo(addr: *const linux.sockaddr.un, len: u32) error{ AccessDenied, Unexpected }!?linux.fd_t {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
    const fd: linux.fd_t = @intCast(rc);
    while (true) {
        const c = linux.connect(fd, addr, len);
        switch (linux.errno(c)) {
            .SUCCESS => return fd,
            .INTR => continue,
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

/// Sets up the connection on `fd` (which it takes: closed on error, or
/// by `close`): the setup request with `cookie` (MIT-MAGIC-COOKIE-1's
/// data, or none), its reply read within `timeout_ms`, for screen
/// `screen`. `Refused` when the server says no (its reason logged at
/// info); `Unsupported` for a visual zui can't draw in.
pub fn open(gpa: std.mem.Allocator, fd: linux.fd_t, cookie: ?[]const u8, screen: u32, timeout_ms: u32) (Error || error{ Refused, Unsupported })!Connection {
    var c: Connection = .{ .fd = fd, .gpa = gpa, .setup = undefined };
    errdefer c.close();
    c.in = try gpa.alloc(u8, 64 << 10);
    var req_buf: [12 + 2 * wire.max_auth]u8 = undefined;
    const req = if (cookie) |d| try wire.setupRequest(&req_buf, @import("auth.zig").name, d) else try wire.setupRequest(&req_buf, "", "");
    try c.write(req, &.{});
    const deadline = now() + timeout_ms;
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

/// Closes the socket and frees the buffers.
pub fn close(c: *Connection) void {
    _ = linux.close(c.fd);
    c.gpa.free(c.in);
    c.* = undefined;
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

/// Sends one encoded request (from `wire.Writer`), with `fds` attached,
/// and returns its sequence number.
pub fn send(c: *Connection, req: []const u8, fds: []const linux.fd_t) Error!u64 {
    std.debug.assert(req.len % 4 == 0 and req.len >= 4);
    try c.write(req, fds);
    c.sent += 1;
    return c.sent;
}

fn write(c: *Connection, bytes: []const u8, fds: []const linux.fd_t) Error!void {
    std.debug.assert(fds.len <= max_fds);
    var control: [cmsgSpace(max_fds)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var done: usize = 0;
    var first = true;
    while (done < bytes.len) {
        var iov = [_]std.posix.iovec_const{.{ .base = bytes[done..].ptr, .len = bytes.len - done }};
        var hdr: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
        if (first and fds.len > 0) {
            const cmsg: *linux.cmsghdr = @ptrCast(&control);
            cmsg.* = .{ .len = cmsgLen(fds.len), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
            const data: [*]align(1) linux.fd_t = @ptrCast(&control[cmsgLen(0)]);
            @memcpy(data[0..fds.len], fds);
            hdr.control = &control;
            hdr.controllen = cmsgSpace(fds.len);
        }
        const rc = linux.sendmsg(c.fd, &hdr, linux.MSG.NOSIGNAL);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .PIPE, .CONNRESET => return error.Disconnected,
            .NOMEM, .NOBUFS => return error.OutOfMemory,
            else => |e| {
                log.info("sending to the X server: {t}", .{e});
                return error.Unexpected;
            },
        }
        done += rc;
        first = false;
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
/// reads them.
fn fill(c: *Connection, deadline: i64) Error!void {
    while (true) {
        const left = deadline - now();
        if (left <= 0) return error.Timeout;
        var p = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
        const rc = linux.poll(&p, 1, @intCast(@min(left, std.math.maxInt(i32))));
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Unexpected,
        }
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

/// `next` from the read buffer alone.
fn nextRead(c: *Connection) Error!?Message {
    const queued = c.queue_len;
    c.queue_len = 0;
    defer c.queue_len += queued;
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
    try testing.expectError(error.RemoteDisplay, parseDisplay("localhost:10.0"));
    try testing.expectError(error.RemoteDisplay, parseDisplay("box:0"));
    try testing.expectError(error.RemoteDisplay, parseDisplay("[::1]:0"));
    for ([_][]const u8{ "", "0", ":", ":x", ":1.", ":1.x", ":-1", ":1234567890", ":0.0.0" }) |bad| {
        try testing.expectError(error.InvalidDisplay, parseDisplay(bad));
    }
}

test "x11: connect tries the abstract socket, then the file; nothing there is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try testing.expectError(error.ConnectionRefused, connectIn(dir, 3));

    // A file socket.
    const file = try listenAt(dir, 3, false);
    defer _ = linux.close(file);
    const a = try connectIn(dir, 3);
    _ = linux.close(a);
    // An abstract one is taken first.
    const abs = try listenAt(dir, 3, true);
    defer _ = linux.close(abs);
    const b = try connectIn(dir, 3);
    defer _ = linux.close(b);
    var pending = [_]linux.pollfd{.{ .fd = abs, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, linux.poll(&pending, 1, 0));

    // A file socket the app may not write to: AccessDenied.
    const denied = try listenAt(dir, 4, false);
    defer _ = linux.close(denied);
    var path_buf: [128]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&path_buf, "{s}/X4", .{dir}, 0);
    _ = linux.chmod(p, 0);
    if (linux.getuid() != 0) try testing.expectError(error.AccessDenied, connectIn(dir, 4));
    const long: [120]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, connectIn(&long, 0));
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
