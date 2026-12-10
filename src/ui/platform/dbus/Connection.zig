// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! One connection to a D-Bus message bus: method calls and their
//! replies, signals, calls into our own objects, and fds passed along.
//!
//! Opening runs the whole client startup: resolve the bus address,
//! connect, authenticate (SASL EXTERNAL, asking to pass fds), make the
//! socket nonblocking, then call `org.freedesktop.DBus.Hello`, whose
//! reply is our unique name (`:1.42`). After that the socket carries
//! messages both ways, matched only by serial: every message we send has
//! a serial (counting up from 1, never 0), and a reply names the call it
//! answers by `reply_serial`.
//!
//! The connection is meant to sit in a frame loop: poll `fd` for reading
//! (then `receive` and `next` until null) and, while `wantsWrite`, for
//! writing (then `flush`). Writes never block: what the socket won't take
//! yet waits in an out buffer. `callWait` is the blocking shortcut for
//! startup and simple uses.
//!
//! Fds travel as SCM_RIGHTS ancillary data with the first byte of the
//! message that carries them, which counts them in its `unix_fds` header
//! field. A read doesn't tell us which bytes they came with: Linux stops
//! a read after the first write that carried fds, but glues the writes
//! before it on, so one read can return the end of a message without fds,
//! the next message, and that one's fds. So fds go in a queue, oldest
//! first, and each message takes as many as it counts, as libdbus does;
//! only fewer than that, by the end of its bytes, is a fault. The cost: a
//! peer can send fds early, with a message that counts none, and a later
//! message takes them (on a bus the daemon checks the counts; the queue
//! holds at most `max_queued_fds`). Anything else (bytes that aren't a
//! message, a message over the cap, fds that didn't come) means the
//! stream can't be trusted any more: we hang up, as GDBus and sd-bus do,
//! and say `Disconnected`.
//!
//! Exported objects are plain code: the app reads method calls from
//! `next`, answers with `reply` or `replyError`, and hands whatever it
//! doesn't handle to `replyDefault` (the standard `Peer` interface, else
//! `UnknownMethod`).
//!
//! Spec: https://dbus.freedesktop.org/doc/dbus-specification.html
//! ("Message Protocol", "Message Bus Specification": Hello, AddMatch and
//! match rules, RequestName; "Standard Interfaces": Peer).
//!
//! Linux only (raw syscalls via std.os.linux).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const wire = @import("wire.zig");
const address = @import("address.zig");
const auth = @import("auth.zig");
const log = std.log.scoped(.dbus);

const Connection = @This();

gpa: std.mem.Allocator,
/// The socket, nonblocking. Poll it for reading, and for writing while
/// `wantsWrite`. Closed by `deinit`.
fd: linux.fd_t,
/// Whether fds may be passed: the bus agreed in the handshake.
unix_fds: bool,
/// The bus's guid, 32 hex digits, from the handshake.
guid: [32]u8,
name_buf: [255]u8 = undefined,
name_len: u8 = 0,
next_serial: u32 = 1,
/// The bus hung up, or we did on a stream we couldn't trust.
hung_up: bool = false,
/// Tests only: how long reading what came in takes (a slow read).
test_read_delay_ms: i64 = 0,

/// Received bytes; `in.items[in_start..]` not yet taken by `next`.
in: std.ArrayList(u8) = .empty,
in_start: usize = 0,
/// Where in the stream `in.items[0]` came: bytes dropped before it.
in_base: u64 = 0,
/// Received fds not yet taken by a message, oldest first, each with where
/// in the stream the read that brought it began.
fds_in: std.ArrayList(InFd) = .empty,
/// Encoded messages not yet sent.
out: std.ArrayList(u8) = .empty,
/// Fds for messages in `out`, in order: duplicates we close once sent.
fds_out: std.ArrayList(OutFds) = .empty,
/// Messages `callWait` read past, for `next` to give first.
pending: std.ArrayList(Received) = .empty,
pending_bytes: usize = 0,
pending_fds: usize = 0,

error_name_buf: [255]u8 = undefined,
error_name_len: u8 = 0,
error_text_buf: [256]u8 = undefined,
error_text_len: u16 = 0,

/// Most fds one message may carry: Linux's SCM_MAX_FD.
pub const max_fds = 253;
/// How long opening waits for the bus to answer Hello, GDBus's default
/// call timeout; also a fair `callWait` timeout.
pub const default_timeout_ms = 25_000;

/// Fds received and not yet claimed by a message, at most.
const max_queued_fds = 1024;
/// Bytes asked of each read, at least.
const read_chunk = 64 << 10;
/// Bytes waiting to be sent, at most, unless a single message is bigger.
const max_out = wire.default_max_message_len;
/// What `callWait` keeps for `next`, at most.
const max_pending_bytes = wire.default_max_message_len;
const max_pending_fds = 256;

const InFd = struct { fd: linux.fd_t, at: u64 };
const OutFds = struct { at: usize, fds: []linux.fd_t };

/// What sending and receiving fail with.
pub const Error = error{
    /// The bus hung up, or sent bytes that can't be trusted and we hung
    /// up (logged). Every call after fails the same way; `deinit`.
    Disconnected,
    OutOfMemory,
    /// A syscall failed in a way we don't expect (logged).
    Unexpected,
    /// `callWait`'s reply didn't come in time.
    Timeout,
    /// `callWait` got an error reply: see `errorName`, `errorMessage`.
    CallFailed,
    /// A reply that isn't what the method returns.
    UnexpectedReply,
    /// Over 32 MiB wait to be sent, or too many fds sent and not yet
    /// read (`flush`): the bus isn't reading.
    OutputFull,
    /// A name, path or signature the spec forbids, a body that doesn't
    /// match its signature, or more than `max_fds` fds.
    Invalid,
    /// Fds given to send, but the bus didn't agree to fd passing.
    NoFdPassing,
};

/// What opening fails with: no usable address, nobody listening, the
/// handshake refused, or no unique name from Hello.
pub const OpenError = Error || address.Error || address.ConnectError || auth.Error || auth.IoError;

/// Where a method call goes. Strings are borrowed for the call.
pub const Method = struct {
    /// The bus name of the peer (`org.freedesktop.portal.Desktop`, or a
    /// unique name); null on a peer-to-peer connection.
    destination: ?[]const u8 = null,
    path: []const u8,
    interface: ?[]const u8 = null,
    member: []const u8,
    flags: wire.Header.Flags = .{},
};

/// A message body: its signature, its values marshalled with a
/// `wire.Writer` started at the list's beginning (a body is 8-aligned in
/// its message, so it aligns alike), and the fds its `h` values index.
/// Borrowed while sending; the fds are duplicated, the caller keeps its own.
pub const Body = struct {
    signature: []const u8 = "",
    bytes: []const u8 = "",
    fds: []const linux.fd_t = &.{},
};

/// A message received, owned by the caller: `deinit` frees it and closes
/// the fds not taken.
pub const Received = struct {
    /// The message; its strings and body borrow `bytes`.
    message: wire.Message,
    bytes: []u8,
    /// The fds that came with it, in order (`h` values index them); -1
    /// once taken.
    fds: []linux.fd_t,

    /// Takes fd `index` (a `h` value of the body): the caller closes it.
    /// Null if there's no such fd or it was taken.
    pub fn takeFd(r: *Received, index: u32) ?linux.fd_t {
        if (index >= r.fds.len or r.fds[index] < 0) return null;
        defer r.fds[index] = -1;
        return r.fds[index];
    }

    /// Frees the message and closes its fds not taken.
    pub fn deinit(r: *Received, gpa: std.mem.Allocator) void {
        for (r.fds) |fd| if (fd >= 0) closeFd(fd);
        gpa.free(r.fds);
        // It may have carried a secret (the keyring's answer).
        std.crypto.secureZero(u8, r.bytes);
        gpa.free(r.bytes);
        r.* = undefined;
    }
};

/// Flags for `requestName`.
pub const NameFlags = packed struct(u32) {
    /// Let another connection asking with `replace_existing` take it.
    allow_replacement: bool = false,
    /// Take it from its owner if that one allowed replacement.
    replace_existing: bool = false,
    /// Fail rather than wait in the queue for it.
    do_not_queue: bool = false,
    unused: u29 = 0,
};

/// What `requestName` got, the spec's codes.
pub const RequestNameReply = enum(u32) { primary_owner = 1, in_queue = 2, exists = 3, already_owner = 4, _ };

/// Connects to the session bus named by `env` (`DBUS_SESSION_BUS_ADDRESS`,
/// each entry tried in turn, else `$XDG_RUNTIME_DIR/bus`), authenticates
/// and says Hello, all within `timeout_ms` (`default_timeout_ms` if you
/// have no other; a bus that doesn't answer is `Timeout`). Caller
/// `deinit`s.
pub fn openSession(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, timeout_ms: u32) OpenError!Connection {
    const deadline = nowMs() + timeout_ms;
    const fd = try address.connectSession(env.get("DBUS_SESSION_BUS_ADDRESS"), env.get("XDG_RUNTIME_DIR"), timeout_ms);
    return openFd(gpa, fd, deadline);
}

/// Connects to the system bus (`env`'s `DBUS_SYSTEM_BUS_ADDRESS`, else
/// `address.system_default`), authenticates and says Hello, all within
/// `timeout_ms`. Caller `deinit`s.
pub fn openSystem(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, timeout_ms: u32) OpenError!Connection {
    return openAddress(gpa, address.system(env.get("DBUS_SYSTEM_BUS_ADDRESS")), timeout_ms);
}

/// Connects to the bus at `bus_address` (a D-Bus address, each entry tried
/// in turn: `unix:path=/run/user/1000/at-spi/bus,guid=...`),
/// authenticates and says Hello, all within `timeout_ms` (a bus that
/// doesn't answer is `Timeout`). For buses other than the session's:
/// the accessibility bus. Caller `deinit`s.
pub fn openAddress(gpa: std.mem.Allocator, bus_address: []const u8, timeout_ms: u32) OpenError!Connection {
    const deadline = nowMs() + timeout_ms;
    return openFd(gpa, try address.connectAddress(bus_address, timeout_ms), deadline);
}

/// Takes `fd`, a stream socket connected to a bus: makes it nonblocking,
/// authenticates (asking to pass fds) and says Hello, all within
/// `timeout_ms` (else `Timeout`). Closes `fd` on failure.
pub fn fromFd(gpa: std.mem.Allocator, fd: linux.fd_t, timeout_ms: u32) OpenError!Connection {
    return openFd(gpa, fd, nowMs() + timeout_ms);
}

/// `fromFd`, done by `deadline` (`nowMs`): what is left of the open's
/// time after connecting.
fn openFd(gpa: std.mem.Allocator, fd: linux.fd_t, deadline: i64) OpenError!Connection {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    if (linux.errno(flags) != .SUCCESS or linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | nonblock)) != .SUCCESS) {
        closeFd(fd);
        return error.Unexpected;
    }
    var buf: [4096]u8 = undefined;
    const result = auth.handshake(fd, true, &buf, deadline) catch |e| {
        closeFd(fd);
        return e;
    };
    var c: Connection = .{ .gpa = gpa, .fd = fd, .unix_fds = result.unix_fds, .guid = result.guid };
    errdefer c.deinit();
    try c.in.appendSlice(gpa, result.rest);

    if (nowMs() >= deadline) return error.Timeout;
    var reply_msg = try c.callUntil(busMethod("Hello"), .{}, deadline);
    defer reply_msg.deinit(gpa);
    var r = reply_msg.message.reader();
    const name = r.string() catch return error.UnexpectedReply;
    if (name.len == 0 or name[0] != ':' or !wire.validBusName(name)) return error.UnexpectedReply;
    @memcpy(c.name_buf[0..name.len], name);
    c.name_len = @intCast(name.len); // a bus name is at most 255 bytes
    log.debug("connected as {s}", .{name});
    return c;
}

/// Closes the socket and every fd held, and frees the buffers and the
/// messages kept for `next`.
pub fn deinit(c: *Connection) void {
    for (c.pending.items) |*r| r.deinit(c.gpa);
    c.pending.deinit(c.gpa);
    c.dropBuffers();
    std.crypto.secureZero(u8, c.in.allocatedSlice());
    std.crypto.secureZero(u8, c.out.allocatedSlice());
    c.in.deinit(c.gpa);
    c.out.deinit(c.gpa);
    c.fds_in.deinit(c.gpa);
    c.fds_out.deinit(c.gpa);
    closeFd(c.fd);
    c.* = undefined;
}

/// Our unique name on the bus, from Hello (`:1.42`).
pub fn uniqueName(c: *const Connection) []const u8 {
    return c.name_buf[0..c.name_len];
}

/// The name of the error the last failed `callWait` got (`CallFailed`):
/// `org.freedesktop.DBus.Error.ServiceUnknown` and the like.
pub fn errorName(c: *const Connection) []const u8 {
    return c.error_name_buf[0..c.error_name_len];
}

/// That error's message, if it had one, cut to 256 bytes.
pub fn errorMessage(c: *const Connection) []const u8 {
    return c.error_text_buf[0..c.error_text_len];
}

// Sending

/// Sends a method call; returns its serial, which its reply will name
/// (`reply_serial`). `NoFdPassing` if `body` has fds the bus didn't agree
/// to; `OutputFull` if the bus has stopped reading.
pub fn call(c: *Connection, method: Method, body: Body) Error!u32 {
    const serial = c.takeSerial();
    try c.send(.{
        .kind = .method_call,
        .flags = method.flags,
        .serial = serial,
        .fields = .{ .destination = method.destination, .path = method.path, .interface = method.interface, .member = method.member },
    }, body);
    return serial;
}

/// Answers the method call `to` with `body`; nothing if the call said no
/// reply is expected.
pub fn reply(c: *Connection, to: wire.Message, body: Body) Error!void {
    std.debug.assert(to.header.kind == .method_call);
    if (to.header.flags.no_reply_expected) return;
    try c.send(.{
        .kind = .method_return,
        .serial = c.takeSerial(),
        .fields = .{ .reply_serial = to.header.serial, .destination = to.header.fields.sender },
    }, body);
}

/// Answers the method call `to` with the error `name` (an interface-like
/// name, `org.freedesktop.DBus.Error.Failed`) and a message for people;
/// nothing if the call said no reply is expected.
pub fn replyError(c: *Connection, to: wire.Message, name: []const u8, text: []const u8) Error!void {
    std.debug.assert(to.header.kind == .method_call);
    if (to.header.flags.no_reply_expected) return;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    var w: wire.Writer = .init(c.gpa, &body);
    try w.string(text);
    try c.send(.{
        .kind = .@"error",
        .serial = c.takeSerial(),
        .fields = .{ .error_name = name, .reply_serial = to.header.serial, .destination = to.header.fields.sender },
    }, .{ .signature = "s", .bytes = body.items });
}

/// Emits signal `member` of `interface` from the object at `path`, to
/// whoever's match rules take it.
pub fn signal(c: *Connection, path: []const u8, interface: []const u8, member: []const u8, body: Body) Error!void {
    try c.send(.{
        .kind = .signal,
        .serial = c.takeSerial(),
        .fields = .{ .path = path, .interface = interface, .member = member },
    }, body);
}

/// True while messages wait to be sent: poll `fd` for writing too, then
/// `flush`.
pub fn wantsWrite(c: *const Connection) bool {
    return c.out.items.len > 0;
}

/// Sends what the socket takes of the messages waiting, without blocking.
pub fn flush(c: *Connection) Error!void {
    if (c.hung_up) return error.Disconnected;
    var sent: usize = 0;
    // What went out leaves the buffer however this returns: an error after
    // some was sent mustn't send it again. A hang-up has emptied it.
    defer if (!c.hung_up) {
        const rest = c.out.items[sent..];
        std.mem.copyForwards(u8, c.out.items, rest);
        // No copy of what went (a secret) stays behind.
        @memset(c.out.items[rest.len..], 0);
        c.out.shrinkRetainingCapacity(rest.len);
        for (c.fds_out.items) |*f| f.at -= sent;
    };
    while (sent < c.out.items.len) {
        // Send up to the next message with fds, or from it with its fds
        // up to the one after: fds go with the first byte of theirs.
        var fds: []const linux.fd_t = &.{};
        var end = c.out.items.len;
        if (c.fds_out.items.len > 0) {
            const first = c.fds_out.items[0];
            if (first.at == sent) {
                fds = first.fds;
                if (c.fds_out.items.len > 1) end = c.fds_out.items[1].at;
            } else end = first.at;
        }
        const n = sendSome(c.fd, c.out.items[sent..end], fds) catch |e| {
            if (e == error.Disconnected) c.hangUp();
            return e;
        };
        if (n == 0) break; // the socket is full
        if (fds.len > 0) {
            const done = c.fds_out.orderedRemove(0);
            for (done.fds) |fd| closeFd(fd);
            c.gpa.free(done.fds);
        }
        sent += n;
    }
}

// Receiving

/// Reads what the socket has, without blocking; then take messages with
/// `next` until it gives null. `Disconnected` once the bus has hung up
/// (messages already read still come from `next`).
pub fn receive(c: *Connection) Error!void {
    if (c.hung_up) return error.Disconnected;
    if (c.in_start > 0) {
        const rest = c.in.items[c.in_start..];
        std.mem.copyForwards(u8, c.in.items, rest);
        @memset(c.in.items[rest.len..], 0);
        c.in.shrinkRetainingCapacity(rest.len);
        c.in_base += c.in_start;
        c.in_start = 0;
    }
    // A whole message, or a length over the cap, is already here.
    if (c.in.items.len >= wire.default_max_message_len) return;
    try c.in.ensureUnusedCapacity(c.gpa, read_chunk);
    const space = c.in.unusedCapacitySlice();

    var control: [cmsgSpace(max_fds)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var iov = [_]std.posix.iovec{.{ .base = space.ptr, .len = space.len }};
    var hdr: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const rc = linux.recvmsg(c.fd, &hdr, linux.MSG.CMSG_CLOEXEC);
    const n = switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .AGAIN, .INTR => return,
        .CONNRESET => return c.hangUpWith(),
        else => |e| return unexpected(e),
    };
    const at = c.in_base + c.in.items.len;
    var bad = (hdr.flags & linux.MSG.CTRUNC) != 0;
    var off: usize = 0;
    while (off + @sizeOf(linux.cmsghdr) <= hdr.controllen) {
        const cmsg: *const linux.cmsghdr = @ptrCast(@alignCast(&control[off]));
        if (cmsg.len < cmsgLen(0) or off + cmsg.len > hdr.controllen) break;
        if (cmsg.level == linux.SOL.SOCKET and cmsg.type == linux.SCM.RIGHTS) {
            const count = (cmsg.len - cmsgLen(0)) / @sizeOf(linux.fd_t);
            const data: [*]align(1) const linux.fd_t = @ptrCast(&control[off + cmsgLen(0)]);
            for (data[0..count]) |fd| {
                if (bad or c.fds_in.items.len == max_queued_fds) {
                    bad = true;
                    closeFd(fd);
                } else c.fds_in.append(c.gpa, .{ .fd = fd, .at = at }) catch {
                    closeFd(fd);
                    bad = true;
                };
            }
        }
        off += std.mem.alignForward(usize, cmsg.len, linux.cmsg_align);
    }
    if (bad) return c.broken("fds cut short or too many");
    if (n == 0) return c.hangUpWith();
    c.in.items.len += n;
}

/// The next whole message, owned by the caller (`deinit`), or null until
/// more is received. Messages `callWait` read past come first, in order.
/// Messages of unknown types are dropped, as the spec says. A stream we
/// can't trust any more is `Disconnected` (logged).
pub fn next(c: *Connection) Error!?Received {
    if (c.pending.items.len > 0) {
        const r = c.pending.orderedRemove(0);
        c.pending_bytes -= r.bytes.len;
        c.pending_fds -= r.fds.len;
        return r;
    }
    return c.nextFromStream();
}

/// Calls `method` and waits up to `timeout_ms` for its reply, which the
/// caller owns (`deinit`). An error reply is `CallFailed`, its name and
/// message kept for `errorName` and `errorMessage`. Messages that come
/// meanwhile are kept, in order, for `next` (up to 32 MiB and 256 fds;
/// past that they're dropped, logged).
// ponytail: blocks the thread, for startup and tests; the frame loop
// uses `call` and `next`. Pending messages past the caps are dropped;
// stop reading instead if a flood during startup ever matters.
pub fn callWait(c: *Connection, method: Method, body: Body, timeout_ms: u32) Error!Received {
    return c.callUntil(method, body, nowMs() + timeout_ms);
}

/// `callWait` with a deadline (`nowMs`) in place of a timeout.
fn callUntil(c: *Connection, method: Method, body: Body, deadline: i64) Error!Received {
    std.debug.assert(!method.flags.no_reply_expected);
    const serial = try c.call(method, body);
    while (true) {
        while (try c.nextFromStream()) |m| {
            var r = m;
            const h = r.message.header;
            const answers = (h.kind == .method_return or h.kind == .@"error") and h.fields.reply_serial == serial;
            if (!answers) {
                c.keep(r);
                continue;
            }
            // Checked as the answer is taken: one read, or got to, past the
            // deadline came too late (it stays for `next`).
            if (nowMs() >= deadline) {
                c.keep(r);
                return error.Timeout;
            }
            if (h.kind == .method_return) return r;
            c.keepError(r.message);
            r.deinit(c.gpa);
            return error.CallFailed;
        }
        const left = deadline - nowMs();
        if (left <= 0) return error.Timeout;
        try c.pollOnce(@intCast(@min(left, std.math.maxInt(i32))));
    }
}

// The bus

/// Asks the bus to route us the messages `rule` matches (signals, most
/// often: `type='signal',interface='org.a11y.atspi.Event.Object'`), waiting up to
/// `timeout_ms`. A bad rule is `CallFailed` (`MatchRuleInvalid`).
pub fn addMatch(c: *Connection, rule: []const u8, timeout_ms: u32) Error!void {
    try c.busStringCall("AddMatch", rule, timeout_ms);
}

/// Takes back a rule given to `addMatch`, the same string.
pub fn removeMatch(c: *Connection, rule: []const u8, timeout_ms: u32) Error!void {
    try c.busStringCall("RemoveMatch", rule, timeout_ms);
}

/// Asks the bus for the well-known `name` (`org.example.App`), waiting up
/// to `timeout_ms`; says whether we own it now, wait for it, or can't.
pub fn requestName(c: *Connection, name: []const u8, flags: NameFlags, timeout_ms: u32) Error!RequestNameReply {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    var w: wire.Writer = .init(c.gpa, &body);
    try w.string(name);
    try w.uint32(@bitCast(flags));
    var r = try c.callWait(busMethod("RequestName"), .{ .signature = "su", .bytes = body.items }, timeout_ms);
    defer r.deinit(c.gpa);
    var reader = r.message.reader();
    return @fromBackingInt(@intCast(reader.uint32() catch return error.UnexpectedReply));
}

// Exported objects

/// Answers a method call the app didn't handle: the standard
/// `org.freedesktop.DBus.Peer` (Ping; GetMachineId from /etc/machine-id),
/// else `org.freedesktop.DBus.Error.UnknownMethod`. Messages other than
/// calls are ignored, and so are calls that expect no reply.
pub fn replyDefault(c: *Connection, m: wire.Message) Error!void {
    if (m.header.kind != .method_call) return;
    const f = m.header.fields;
    const member = f.member orelse return; // a call has one (decode checks)
    const peer = f.interface == null or std.mem.eql(u8, f.interface.?, "org.freedesktop.DBus.Peer");
    const no_args = f.signature.len == 0;
    if (peer and no_args and std.mem.eql(u8, member, "Ping")) return c.reply(m, .{});
    if (peer and no_args and std.mem.eql(u8, member, "GetMachineId")) {
        var id: [32]u8 = undefined;
        if (!machineId(&id)) return c.replyError(m, "org.freedesktop.DBus.Error.Failed", "no machine id");
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(c.gpa);
        var w: wire.Writer = .init(c.gpa, &body);
        try w.string(&id);
        return c.reply(m, .{ .signature = "s", .bytes = body.items });
    }
    var text: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&text, "No method {s} on {s} with signature \"{s}\"", .{
        member, f.interface orelse "any interface", f.signature,
    }) catch "No such method"; // names are at most 255 bytes each, but be sure
    return c.replyError(m, "org.freedesktop.DBus.Error.UnknownMethod", message);
}

// Private helpers

fn takeSerial(c: *Connection) u32 {
    const serial = c.next_serial;
    c.next_serial +%= 1;
    if (c.next_serial == 0) c.next_serial = 1;
    return serial;
}

/// Encodes `header` with `body` onto the out buffer (fds duplicated) and
/// sends what the socket takes. Once queued, the message goes out: a
/// sending error other than a hang-up (logged) is left for the next
/// `flush` to meet again, not returned for a message that will still be
/// sent.
fn send(c: *Connection, header: wire.Header, body: Body) Error!void {
    if (c.hung_up) return error.Disconnected;
    try c.queue(header, body);
    c.flush() catch |e| if (e == error.Disconnected) return e;
}

fn queue(c: *Connection, header: wire.Header, body: Body) Error!void {
    var h = header;
    h.fields.signature = body.signature;
    if (body.fds.len > 0) {
        if (!c.unix_fds) return error.NoFdPassing;
        if (body.fds.len > max_fds) return error.Invalid;
        h.fields.unix_fds = @intCast(body.fds.len);
    }
    const start = c.out.items.len;
    try wire.encode(c.gpa, &c.out, .{ .header = h, .body = body.bytes });
    errdefer c.out.shrinkRetainingCapacity(start);
    if (start > 0 and c.out.items.len > max_out) return error.OutputFull;
    if (body.fds.len > 0) {
        const dups = try c.gpa.alloc(linux.fd_t, body.fds.len);
        var made: usize = 0;
        errdefer {
            for (dups[0..made]) |fd| closeFd(fd);
            c.gpa.free(dups);
        }
        for (body.fds) |fd| {
            const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
            if (linux.errno(rc) != .SUCCESS) return unexpected(linux.errno(rc));
            dups[made] = @intCast(rc);
            made += 1;
        }
        try c.fds_out.append(c.gpa, .{ .at = start, .fds = dups });
    }
    log.debug("-> {t} {d} {s}", .{ h.kind, h.serial, h.fields.member orelse h.fields.error_name orelse "" });
}

/// The next whole message from the received bytes, skipping `pending`.
fn nextFromStream(c: *Connection) Error!?Received {
    while (true) {
        const avail = c.in.items[c.in_start..];
        const len = (wire.messageLength(avail, wire.default_max_message_len) catch
            return c.broken("a message header we can't read, or over 32 MiB")) orelse return c.noneYet();
        if (avail.len < len) return c.noneYet();
        const bytes = try c.gpa.dupe(u8, avail[0..len]);
        errdefer {
            std.crypto.secureZero(u8, bytes);
            c.gpa.free(bytes);
        }
        const message = wire.decode(bytes) catch return c.broken("a malformed message");

        // The oldest fds queued, as many as it counts, came by its end.
        const end = c.in_base + c.in_start + len;
        const count: usize = message.header.fields.unix_fds orelse 0;
        if (count > c.fds_in.items.len or (count > 0 and c.fds_in.items[count - 1].at >= end))
            return c.broken("a message whose fds didn't come with it");
        const fds = try c.gpa.alloc(linux.fd_t, count);
        for (fds, c.fds_in.items[0..count]) |*fd, in| fd.* = in.fd;
        const rest = c.fds_in.items[count..];
        std.mem.copyForwards(InFd, c.fds_in.items, rest);
        c.fds_in.shrinkRetainingCapacity(rest.len);
        // Taken: no copy of it (a secret) stays in the buffer.
        // ponytail: copies left behind when `in` or `out` grows into
        // new memory aren't zeroed, nor are pages kept from swap
        // (mlock); an allocator zeroing on free if that matters.
        @memset(avail[0..len], 0);
        c.in_start += len;

        var r: Received = .{ .message = message, .bytes = bytes, .fds = fds };
        switch (message.header.kind) {
            .method_call, .method_return, .@"error", .signal => {},
            _ => {
                r.deinit(c.gpa);
                continue;
            },
        }
        const f = message.header.fields;
        log.debug("<- {t} {d} {s}", .{ message.header.kind, message.header.serial, f.member orelse f.error_name orelse "" });
        return r;
    }
}

fn noneYet(c: *Connection) Error!?Received {
    return if (c.hung_up) error.Disconnected else null;
}

/// Keeps a message `callWait` read past, for `next`; drops it past the caps.
fn keep(c: *Connection, r: Received) void {
    var m = r;
    if (c.pending_bytes + m.bytes.len > max_pending_bytes or c.pending_fds + m.fds.len > max_pending_fds) {
        log.warn("dropped a message that came while waiting for a reply: too many waiting", .{});
        return m.deinit(c.gpa);
    }
    c.pending.append(c.gpa, m) catch {
        log.warn("dropped a message that came while waiting for a reply: out of memory", .{});
        return m.deinit(c.gpa);
    };
    c.pending_bytes += m.bytes.len;
    c.pending_fds += m.fds.len;
}

fn keepError(c: *Connection, m: wire.Message) void {
    const name = m.header.fields.error_name.?; // decode checks an error has one
    @memcpy(c.error_name_buf[0..name.len], name); // at most 255 bytes, checked by decode
    c.error_name_len = @intCast(name.len);
    var r = m.reader();
    const text = if (r.peek() == 's') r.string() catch "" else "";
    const n = @min(text.len, c.error_text_buf.len);
    @memcpy(c.error_text_buf[0..n], text[0..n]);
    c.error_text_len = @intCast(n);
}

/// Waits up to `timeout_ms` for the socket, then reads and writes what it
/// can. A hang-up shows in `nextFromStream` once what came before it is
/// taken.
fn pollOnce(c: *Connection, timeout_ms: i32) Error!void {
    if (c.hung_up) return error.Disconnected;
    var fds = [_]linux.pollfd{.{
        .fd = c.fd,
        .events = linux.POLL.IN | @as(i16, if (c.wantsWrite()) linux.POLL.OUT else 0),
        .revents = 0,
    }};
    const rc = linux.poll(&fds, 1, timeout_ms);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => return,
        else => |e| return unexpected(e),
    }
    // Read first: a bus that answered and hung up fails the write, and
    // what it sent before must still be read. A hang-up isn't returned
    // here: messages already read come first, then `next` says it.
    if (fds[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0) {
        c.receive() catch |e| if (e != error.Disconnected) return e;
        if (builtin.is_test and c.test_read_delay_ms > 0) {
            const until = nowMs() + c.test_read_delay_ms;
            while (nowMs() < until) std.Thread.yield() catch {};
        }
    }
    if (fds[0].revents & linux.POLL.OUT != 0 and !c.hung_up)
        c.flush() catch |e| if (e != error.Disconnected) return e;
}

fn busStringCall(c: *Connection, member: []const u8, arg: []const u8, timeout_ms: u32) Error!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    var w: wire.Writer = .init(c.gpa, &body);
    try w.string(arg);
    var r = try c.callWait(busMethod(member), .{ .signature = "s", .bytes = body.items }, timeout_ms);
    r.deinit(c.gpa);
}

fn busMethod(member: []const u8) Method {
    return .{
        .destination = "org.freedesktop.DBus",
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = member,
    };
}

/// The stream can't be trusted: hang up, drop everything received not
/// yet taken, and say so.
fn broken(c: *Connection, why: []const u8) error{Disconnected} {
    log.warn("hanging up on the bus: {s}", .{why});
    _ = linux.shutdown(c.fd, linux.SHUT.RDWR);
    c.dropBuffers();
    c.hangUp();
    return error.Disconnected;
}

fn hangUpWith(c: *Connection) error{Disconnected} {
    c.hangUp();
    return error.Disconnected;
}

/// Marks the connection gone and drops what was waiting to be sent.
/// Whole messages already received still come from `next`.
fn hangUp(c: *Connection) void {
    c.hung_up = true;
    for (c.fds_out.items) |o| {
        for (o.fds) |fd| closeFd(fd);
        c.gpa.free(o.fds);
    }
    c.fds_out.clearRetainingCapacity();
    c.out.clearRetainingCapacity();
}

fn dropBuffers(c: *Connection) void {
    for (c.fds_in.items) |in| closeFd(in.fd);
    c.fds_in.clearRetainingCapacity();
    for (c.fds_out.items) |o| {
        for (o.fds) |fd| closeFd(fd);
        c.gpa.free(o.fds);
    }
    c.fds_out.clearRetainingCapacity();
    c.in.clearRetainingCapacity();
    c.in_start = 0;
    c.out.clearRetainingCapacity();
}

/// One sendmsg of `bytes`, with `fds` on its first byte; 0 when the
/// socket is full.
fn sendSome(fd: linux.fd_t, bytes: []const u8, fds: []const linux.fd_t) Error!usize {
    var control: [cmsgSpace(max_fds)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    var hdr: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    if (fds.len > 0) {
        const cmsg: *linux.cmsghdr = @ptrCast(&control);
        cmsg.* = .{ .len = cmsgLen(fds.len), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
        const data: [*]align(1) linux.fd_t = @ptrCast(&control[cmsgLen(0)]);
        @memcpy(data[0..fds.len], fds);
        hdr.control = &control;
        hdr.controllen = cmsgSpace(fds.len);
    }
    while (true) {
        const rc = linux.sendmsg(fd, &hdr, linux.MSG.NOSIGNAL);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            .AGAIN => return 0,
            .PIPE, .CONNRESET => return error.Disconnected,
            // Over RLIMIT_NOFILE fds sent and not yet read: wait for the
            // bus to read them, as for a full socket.
            .TOOMANYREFS => {
                log.warn("too many fds in flight: the bus isn't reading them", .{});
                return error.OutputFull;
            },
            else => |e| return unexpected(e),
        }
    }
}

/// Reads the machine's id (32 hex digits) from /etc/machine-id, else
/// /var/lib/dbus/machine-id; false if neither holds one.
fn machineId(out: *[32]u8) bool {
    for ([_][*:0]const u8{ "/etc/machine-id", "/var/lib/dbus/machine-id" }) |path| {
        const rc = linux.open(path, .{ .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) continue;
        const fd: linux.fd_t = @intCast(rc);
        var raw: [64]u8 = undefined;
        const n = linux.read(fd, &raw, raw.len);
        closeFd(fd);
        if (linux.errno(n) != .SUCCESS) continue;
        const id = std.mem.trimEnd(u8, raw[0..n], "\n");
        if (id.len != 32) continue;
        for (id) |byte| {
            if (!std.ascii.isHex(byte)) break;
        } else {
            @memcpy(out, id);
            return true;
        }
    }
    return false;
}

fn unexpected(e: linux.E) error{Unexpected} {
    log.err("syscall failed: {t}", .{e});
    return error.Unexpected;
}

fn closeFd(fd: linux.fd_t) void {
    _ = linux.close(fd);
}

/// Monotonic milliseconds, for timeouts.
const nowMs = auth.nowMs;

fn cmsgLen(n_fds: usize) usize {
    return std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align) + n_fds * @sizeOf(linux.fd_t);
}

fn cmsgSpace(n_fds: usize) usize {
    return std.mem.alignForward(usize, cmsgLen(n_fds), linux.cmsg_align);
}

const testing = std.testing;

const test_bus = @import("test_bus.zig");
const waitMessage = test_bus.waitMessage;
const writeAll = test_bus.writeAll;

/// A bus on the other end of a socket pair, on its own thread: the
/// server side of SASL, Hello answered with `:1.42` (`test_bus.serve`),
/// then `script`. Its end is a `Connection` too (blocking, no handshake),
/// so a script reads with `waitMessage` and writes with the same calls an
/// app makes. A script checks nothing itself: it tells the client what it
/// saw, in messages, and the test checks those. When the script returns,
/// the bus hangs up.
const Fake = struct {
    agree_fds: bool = true,
    script: *const fn (*Fake, *Connection) anyerror!void = waitForHangUp,
    /// Set by a test to let a script go on (`waitForGo`).
    go: std.atomic.Value(bool) = .init(false),
    /// Set by a script once it has sent what the test waits for (`waitForDone`).
    done: std.atomic.Value(bool) = .init(false),
    client_fd: linux.fd_t = -1,
    server_fd: linux.fd_t = -1,
    thread: std.Thread = undefined,

    const guid = test_bus.guid;

    fn start(f: *Fake) !void {
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
        f.client_fd = sp[0];
        f.server_fd = sp[1];
        f.thread = try std.Thread.spawn(.{}, serve, .{f});
    }

    /// The client end, opened: handshake and Hello done.
    fn open(f: *Fake) !Connection {
        return fromFd(testing.allocator, f.client_fd, 2000);
    }

    /// Waits for the bus to finish; it does once the client hangs up, so
    /// `deinit` the client first (defers run last first).
    fn join(f: *Fake) void {
        f.thread.join();
    }

    fn serve(f: *Fake) void {
        var bus = test_bus.serve(testing.allocator, f.server_fd, f.agree_fds) catch return;
        defer bus.deinit();
        f.script(f, &bus) catch {};
    }

    fn waitForGo(f: *Fake) void {
        while (!f.go.load(.acquire)) std.Thread.yield() catch {};
    }

    fn waitForDone(f: *Fake) void {
        while (!f.done.load(.acquire)) std.Thread.yield() catch {};
    }
};

/// The next message on the client's end, polling up to 2 s.
fn nextWait(c: *Connection) !Received {
    const deadline = nowMs() + 2000;
    while (true) {
        if (try c.next()) |m| return m;
        if (nowMs() > deadline) return error.TestTimeout;
        try c.pollOnce(100);
    }
}

/// A body of one string, in `out`.
fn stringBody(out: *std.ArrayList(u8), s: []const u8) !Body {
    var w: wire.Writer = .init(testing.allocator, out);
    try w.string(s);
    return .{ .signature = "s", .bytes = out.items };
}

fn firstString(m: wire.Message) ![]const u8 {
    var r = m.reader();
    return r.string();
}

fn waitForHangUp(_: *Fake, bus: *Connection) !void {
    while (true) {
        var m = try waitMessage(bus);
        m.deinit(bus.gpa);
    }
}

fn hangUpAtOnce(_: *Fake, _: *Connection) !void {}

test "opening runs the handshake and Hello and keeps the unique name" {
    for ([_]bool{ true, false }) |agree| {
        var f: Fake = .{ .agree_fds = agree };
        try f.start();
        defer f.join();
        var c = try f.open();
        defer c.deinit();
        try testing.expectEqualStrings(":1.42", c.uniqueName());
        try testing.expectEqual(agree, c.unix_fds);
        try testing.expectEqualStrings(Fake.guid, &c.guid);
        try testing.expect(!c.wantsWrite());
        // Hello took serial 1.
        try testing.expectEqual(2, c.next_serial);
    }
}

test "opening the session bus needs an address or a runtime dir with a bus" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.NoSessionBus, openSession(testing.allocator, &env, default_timeout_ms));
    try env.put("XDG_RUNTIME_DIR", "/nonexistent-zui-test");
    try testing.expectError(error.Disconnected, openSession(testing.allocator, &env, default_timeout_ms));
    try env.put("DBUS_SESSION_BUS_ADDRESS", "tcp:host=localhost,port=1");
    try testing.expectError(error.NoUsableAddress, openSession(testing.allocator, &env, default_timeout_ms));
}

/// Accepts one client on `listener` and plays the bus for it until it
/// hangs up.
fn serveListener(listener: linux.fd_t) void {
    const fd = test_bus.accept(listener) catch return;
    var bus = test_bus.serve(testing.allocator, fd, true) catch return;
    defer bus.deinit();
    waitForHangUp(undefined, &bus) catch {};
}

test "opening an address connects to its first usable entry and says Hello" {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "zui-dbus-test-{d}", .{linux.getpid()});
    const listener = try test_bus.listenAbstract(name);
    defer closeFd(listener);
    const thread = try std.Thread.spawn(.{}, serveListener, .{listener});
    defer thread.join();
    var addr_buf: [128]u8 = undefined;
    const addr = try std.fmt.bufPrint(&addr_buf, "tcp:host=localhost,port=1;unix:abstract={s},guid=" ++ Fake.guid, .{name});
    var c = try openAddress(testing.allocator, addr, default_timeout_ms);
    defer c.deinit();
    try testing.expectEqualStrings(":1.42", c.uniqueName());
    try testing.expectError(error.Malformed, openAddress(testing.allocator, "unix:path", default_timeout_ms));
    try testing.expectError(error.NoUsableAddress, openAddress(testing.allocator, "tcp:host=localhost,port=1", default_timeout_ms));
}

/// Opens `addr` with a 200 ms timeout on a thread, so a test sees a hang
/// as a failure rather than hanging itself.
const SilentOpen = struct {
    addr: []const u8,
    result: ?OpenError!void = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(o: *SilentOpen) void {
        if (openTimed(o.addr)) |c| {
            var conn = c;
            conn.deinit();
            o.result = {};
        } else |e| o.result = e;
        o.done.store(true, .release);
    }

    fn openTimed(addr: []const u8) OpenError!Connection {
        return openAddress(testing.allocator, addr, 200);
    }

    /// Whether the open ended within 2 s.
    fn ended(o: *SilentOpen) bool {
        const deadline = nowMs() + 2000;
        while (!o.done.load(.acquire) and nowMs() < deadline) std.Thread.yield() catch {};
        return o.done.load(.acquire);
    }
};

/// Accepts one client and holds it, silent, until `release` is set.
const Mute = struct {
    listener: linux.fd_t,
    release: std.atomic.Value(bool) = .init(false),

    fn run(m: *Mute) void {
        const fd = test_bus.accept(m.listener) catch return;
        defer closeFd(fd);
        while (!m.release.load(.acquire)) std.Thread.yield() catch {};
    }
};

test "review of #480: a bus that never answers the handshake times out" {
    for ([_]bool{ false, true }) |accepts| {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "zui-dbus-silent-{d}-{}", .{ linux.getpid(), accepts });
        const listener = try test_bus.listenAbstract(name);
        var addr_buf: [96]u8 = undefined;
        var mute: Mute = .{ .listener = listener };
        const mute_thread = if (accepts) try std.Thread.spawn(.{}, Mute.run, .{&mute}) else null;
        var o: SilentOpen = .{ .addr = try std.fmt.bufPrint(&addr_buf, "unix:abstract={s}", .{name}) };
        const thread = try std.Thread.spawn(.{}, SilentOpen.run, .{&o});
        const ended = o.ended();
        // Free a hung open: hang up on it.
        mute.release.store(true, .release);
        if (mute_thread) |t| t.join();
        closeFd(listener);
        thread.join();
        try testing.expect(ended);
        try testing.expectError(error.Timeout, o.result.?);
    }
}

test "review of #480: connecting to a bus whose backlog is full times out" {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "zui-dbus-backlog-{d}", .{linux.getpid()});
    const listener = try test_bus.listenAbstract(name);
    // Fill its backlog: nobody accepts.
    var queued: [16]linux.fd_t = undefined;
    var n: usize = 0;
    defer for (queued[0..n]) |fd| closeFd(fd);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[1..][0..name.len], name);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + name.len);
    while (n < queued.len) {
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        try testing.expectEqual(.SUCCESS, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        if (linux.errno(linux.connect(fd, &addr, len)) != .SUCCESS) {
            closeFd(fd);
            break;
        }
        queued[n] = fd;
        n += 1;
    }
    try testing.expect(n < queued.len); // full
    var addr_buf: [96]u8 = undefined;
    var o: SilentOpen = .{ .addr = try std.fmt.bufPrint(&addr_buf, "unix:abstract={s}", .{name}) };
    const thread = try std.Thread.spawn(.{}, SilentOpen.run, .{&o});
    const ended = o.ended();
    closeFd(listener); // frees a connect that hangs
    thread.join();
    try testing.expect(ended);
    try testing.expectError(error.Timeout, o.result.?);
}

test "review of #480: a backlogged entry falls through to the next one" {
    var name_buf: [64]u8 = undefined;
    const full = try std.fmt.bufPrint(&name_buf, "zui-dbus-full-{d}", .{linux.getpid()});
    const listener = try test_bus.listenAbstract(full);
    defer closeFd(listener);
    var queued: [16]linux.fd_t = undefined;
    var n: usize = 0;
    defer for (queued[0..n]) |fd| closeFd(fd);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[1..][0..full.len], full);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + full.len);
    while (n < queued.len) {
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        try testing.expectEqual(.SUCCESS, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        if (linux.errno(linux.connect(fd, &addr, len)) != .SUCCESS) {
            closeFd(fd);
            break;
        }
        queued[n] = fd;
        n += 1;
    }
    try testing.expect(n < queued.len); // full
    var ok_buf: [64]u8 = undefined;
    const ok = try std.fmt.bufPrint(&ok_buf, "zui-dbus-ok-{d}", .{linux.getpid()});
    const healthy = try test_bus.listenAbstract(ok);
    defer closeFd(healthy);
    var addr_buf: [160]u8 = undefined;
    const both = try std.fmt.bufPrint(&addr_buf, "unix:abstract={s};unix:abstract={s}", .{ full, ok });
    const fd = try address.connectAddress(both, 100);
    closeFd(fd);
}

test "review of #480: several backlogged entries share one deadline" {
    var names: [2][64]u8 = undefined;
    var listeners: [2]linux.fd_t = undefined;
    var queued: [2][16]linux.fd_t = undefined;
    var counts: [2]usize = .{ 0, 0 };
    // Listeners opened so far: only those are closed.
    var opened: usize = 0;
    defer for (listeners[0..opened], counts[0..opened], queued[0..opened]) |l, n, q| {
        for (q[0..n]) |fd| closeFd(fd);
        closeFd(l);
    };
    var addr_buf: [192]u8 = undefined;
    var spelled: []const u8 = "";
    for (0..2) |i| {
        const name = try std.fmt.bufPrint(&names[i], "zui-dbus-shared-{d}-{d}", .{ linux.getpid(), i });
        listeners[i] = try test_bus.listenAbstract(name);
        opened += 1;
        counts[i] = try fillBacklog(name, &queued[i]);
        spelled = if (i == 0)
            try std.fmt.bufPrint(&addr_buf, "unix:abstract={s}", .{name})
        else
            try std.fmt.bufPrint(addr_buf[spelled.len..], "{s};unix:abstract={s}", .{ addr_buf[0..spelled.len], name });
    }
    const before = nowMs();
    try testing.expectError(error.Timeout, address.connectAddress(spelled, 300));
    // One deadline for both, not 300 ms each.
    try testing.expect(nowMs() - before < 450);
}

/// Connects to the abstract socket `name` without anyone accepting until
/// its backlog is full; the sockets are in `queued[0..count]`.
fn fillBacklog(name: []const u8, queued: *[16]linux.fd_t) !usize {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[1..][0..name.len], name);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + name.len);
    var n: usize = 0;
    // Until they're returned, the sockets are ours to close.
    errdefer for (queued[0..n]) |fd| closeFd(fd);
    while (n < queued.len) {
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        try testing.expectEqual(.SUCCESS, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        if (linux.errno(linux.connect(fd, &addr, len)) != .SUCCESS) {
            closeFd(fd);
            break;
        }
        queued[n] = fd;
        n += 1;
    }
    try testing.expect(n < queued.len); // full
    return n;
}

test "review of #480: a listener worker whose client never comes ends" {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "zui-dbus-nobody-{d}", .{linux.getpid()});
    const listener = try test_bus.listenAbstract(name);
    defer closeFd(listener);
    try testing.expectError(error.TestTimeout, test_bus.accept(listener));
}

test "serials count up from 1 and skip 0 when they wrap" {
    var c: Connection = .{ .gpa = testing.allocator, .fd = -1, .unix_fds = false, .guid = undefined };
    try testing.expectEqual(1, c.takeSerial());
    try testing.expectEqual(2, c.takeSerial());
    c.next_serial = std.math.maxInt(u32);
    try testing.expectEqual(std.math.maxInt(u32), c.takeSerial());
    try testing.expectEqual(1, c.takeSerial());
}

fn echoScript(_: *Fake, bus: *Connection) !void {
    var m = try waitMessage(bus);
    defer m.deinit(bus.gpa);
    const gpa = bus.gpa;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // A reply to some other call first: not the one being waited for.
    try bus.send(.{ .kind = .method_return, .serial = bus.takeSerial(), .fields = .{ .reply_serial = m.message.header.serial + 1000 } }, .{});
    try bus.reply(m.message, try stringBody(&out, try firstString(m.message)));
    try waitForHangUp(undefined, bus);
}

test "a method call's reply is matched by its serial" {
    var f: Fake = .{ .script = echoScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var r = try c.callWait(.{ .path = "/echo", .interface = "org.example.Echo", .member = "Echo" }, try stringBody(&out, "zuì"), 2000);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(.method_return, r.message.header.kind);
    try testing.expectEqual(2, r.message.header.fields.reply_serial.?);
    try testing.expectEqualStrings("zuì", try firstString(r.message));
    // The other reply waits in `next`.
    var other = (try c.next()).?;
    defer other.deinit(testing.allocator);
    try testing.expectEqual(1002, other.message.header.fields.reply_serial.?);
}

fn errorScript(_: *Fake, bus: *Connection) !void {
    var m = try waitMessage(bus);
    defer m.deinit(bus.gpa);
    try bus.replyError(m.message, "org.example.Error.Nope", "no way");
    try waitForHangUp(undefined, bus);
}

test "an error reply is CallFailed, with its name and message kept" {
    var f: Fake = .{ .script = errorScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    try testing.expectError(error.CallFailed, c.callWait(.{ .path = "/a", .member = "Do" }, .{}, 2000));
    try testing.expectEqualStrings("org.example.Error.Nope", c.errorName());
    try testing.expectEqualStrings("no way", c.errorMessage());
}

fn signalScript(_: *Fake, bus: *Connection) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(bus.gpa);
    var w: wire.Writer = .init(bus.gpa, &out);
    try w.string("hi");
    try w.uint32(7);
    try bus.signal("/org/example/Thing", "org.example.Thing", "Changed", .{ .signature = "su", .bytes = out.items });
    try waitForHangUp(undefined, bus);
}

test "signals arrive through next" {
    var f: Fake = .{ .script = signalScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    var m = try nextWait(&c);
    defer m.deinit(testing.allocator);
    const h = m.message.header;
    try testing.expectEqual(.signal, h.kind);
    try testing.expectEqualStrings("/org/example/Thing", h.fields.path.?);
    try testing.expectEqualStrings("org.example.Thing", h.fields.interface.?);
    try testing.expectEqualStrings("Changed", h.fields.member.?);
    var r = m.message.reader();
    try testing.expectEqualStrings("hi", try r.string());
    try testing.expectEqual(7, try r.uint32());
    try testing.expectEqual(null, try c.next());
}

fn busySignal(bus: *Connection, member: []const u8) !void {
    try bus.signal("/s", "org.example.S", member, .{});
}

fn busyScript(_: *Fake, bus: *Connection) !void {
    var m = try waitMessage(bus);
    defer m.deinit(bus.gpa);
    try busySignal(bus, "A");
    _ = try bus.call(.{ .path = "/c", .interface = "org.example.C", .member = "Ask" }, .{});
    try busySignal(bus, "B");
    try bus.reply(m.message, .{});
    try busySignal(bus, "C");
    try waitForHangUp(undefined, bus);
}

test "messages that come during callWait come out of next in order" {
    var f: Fake = .{ .script = busyScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    var r = try c.callWait(.{ .path = "/a", .member = "Slow" }, .{}, 2000);
    r.deinit(testing.allocator);
    for ([_][]const u8{ "A", "Ask", "B", "C" }) |member| {
        var m = try nextWait(&c);
        defer m.deinit(testing.allocator);
        try testing.expectEqualStrings(member, m.message.header.fields.member.?);
    }
    try testing.expectEqual(0, c.pending.items.len);
}

/// Answers two calls at once, then waits for the client to go.
fn answerTwiceScript(_: *Fake, bus: *Connection) !void {
    for (0..2) |_| {
        var m = try waitMessage(bus);
        defer m.deinit(bus.gpa);
        try bus.reply(m.message, .{});
    }
    try waitForHangUp(undefined, bus);
}

test "review of #480: a reply read in time is taken, one read past the deadline is not" {
    var f: Fake = .{ .script = answerTwiceScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    const ask: Method = .{ .path = "/a", .member = "Ask" };
    // In budget: taken.
    var r = try c.callWait(ask, .{}, 2000);
    r.deinit(testing.allocator);
    // The reply comes at once, but reading it ends past the deadline.
    c.test_read_delay_ms = 100;
    try testing.expectError(error.Timeout, c.callWait(ask, .{}, 50));
}

test "callWait gives up after its timeout" {
    var f: Fake = .{};
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    const before = nowMs();
    try testing.expectError(error.Timeout, c.callWait(.{ .path = "/a", .member = "Never" }, .{}, 50));
    try testing.expect(nowMs() - before >= 50);
}

/// Calls the client's objects, then tells it what came back: a signal
/// `Report` with "index:what," per reply, by the call's place.
fn peerScript(_: *Fake, bus: *Connection) !void {
    const peer = "org.freedesktop.DBus.Peer";
    const serials = [_]u32{
        try bus.call(.{ .path = "/", .interface = peer, .member = "Ping" }, .{}),
        try bus.call(.{ .path = "/x", .interface = "org.example.Thing", .member = "Frob" }, .{}),
        try bus.call(.{ .path = "/", .interface = peer, .member = "Ping", .flags = .{ .no_reply_expected = true } }, .{}),
        try bus.call(.{ .path = "/", .interface = peer, .member = "GetMachineId" }, .{}),
        try bus.call(.{ .path = "/", .member = "Ping" }, .{}), // no interface: Peer's is the only Ping
    };
    var report: [512]u8 = undefined;
    var len: usize = 0;
    for (0..4) |_| {
        var m = try waitMessage(bus);
        defer m.deinit(bus.gpa);
        const h = m.message.header;
        const index = std.mem.findScalar(u32, &serials, h.fields.reply_serial orelse 0) orelse 99;
        const what = switch (h.kind) {
            .@"error" => h.fields.error_name.?,
            .method_return => if (index == 3) blk: {
                const id = try firstString(m.message);
                for (id) |byte| if (!std.ascii.isHex(byte)) break :blk "bad id";
                break :blk if (id.len == 32) "id" else "bad id";
            } else "return",
            else => "?",
        };
        len += (try std.fmt.bufPrint(report[len..], "{d}:{s},", .{ index, what })).len;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(bus.gpa);
    try bus.signal("/r", "org.example.Fake", "Report", try stringBody(&out, report[0..len]));
    try waitForHangUp(undefined, bus);
}

test "calls into the client: Peer answered, others refused, no reply when none is expected" {
    var f: Fake = .{ .script = peerScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    while (true) {
        var m = try nextWait(&c);
        defer m.deinit(testing.allocator);
        if (m.message.header.kind == .method_call) {
            try c.replyDefault(m.message);
            continue;
        }
        try testing.expectEqualStrings("Report", m.message.header.fields.member.?);
        var id: [32]u8 = undefined;
        const want = if (machineId(&id))
            "0:return,1:org.freedesktop.DBus.Error.UnknownMethod,3:id,4:return,"
        else
            "0:return,1:org.freedesktop.DBus.Error.UnknownMethod,3:org.freedesktop.DBus.Error.Failed,4:return,";
        try testing.expectEqualStrings(want, try firstString(m.message));
        break;
    }
}

/// Writes "ping" into the pipe the client's call carries, replies, then
/// sends the client a pipe holding "pong".
fn fdScript(_: *Fake, bus: *Connection) !void {
    var m = try waitMessage(bus);
    defer m.deinit(bus.gpa);
    var r = m.message.reader();
    const w = m.takeFd(try r.unixFd()) orelse return error.TestNoFd;
    const written = writeAll(w, "ping");
    closeFd(w); // the client reads to the end
    try written;
    try bus.reply(m.message, .{});

    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.TestPipe;
    defer closeFd(pipe[0]);
    try writeAll(pipe[1], "pong");
    closeFd(pipe[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(bus.gpa);
    var bw: wire.Writer = .init(bus.gpa, &out);
    try bw.unixFd(0);
    try bus.signal("/f", "org.example.Fds", "Here", .{ .signature = "h", .bytes = out.items, .fds = &.{pipe[0]} });
    try waitForHangUp(undefined, bus);
}

fn readAll(fd: linux.fd_t, buf: []u8) ![]u8 {
    var len: usize = 0;
    while (len < buf.len) {
        const rc = linux.read(fd, buf[len..].ptr, buf.len - len);
        if (linux.errno(rc) != .SUCCESS) return error.TestRead;
        if (rc == 0) break;
        len += rc;
    }
    return buf[0..len];
}

test "fds pass both ways" {
    const gpa = testing.allocator;
    var f: Fake = .{ .script = fdScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();

    var pipe: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer closeFd(pipe[0]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var w: wire.Writer = .init(gpa, &out);
    try w.unixFd(0);
    var r = try c.callWait(.{ .path = "/f", .interface = "org.example.Fds", .member = "Take" }, .{ .signature = "h", .bytes = out.items, .fds = &.{pipe[1]} }, 2000);
    r.deinit(gpa);
    closeFd(pipe[1]); // ours; the copy sent is closed, the bus closed its own
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("ping", try readAll(pipe[0], &buf));

    var m = try nextWait(&c);
    defer m.deinit(gpa);
    try testing.expectEqual(1, m.fds.len);
    var mr = m.message.reader();
    const fd = m.takeFd(try mr.unixFd()).?;
    defer closeFd(fd);
    try testing.expectEqual(null, m.takeFd(0));
    try testing.expectEqualStrings("pong", try readAll(fd, &buf));
}

test "fds are refused when the bus didn't agree to pass them" {
    var f: Fake = .{ .agree_fds = false };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    try testing.expectError(error.NoFdPassing, c.call(.{ .path = "/a", .member = "M" }, .{ .fds = &.{0} }));
}

/// Waits for the test's go, then reads one call and replies with the
/// length of the bytes it carried.
fn slowReaderScript(f: *Fake, bus: *Connection) !void {
    f.waitForGo();
    var m = try waitMessage(bus);
    defer m.deinit(bus.gpa);
    var r = m.message.reader();
    const len = (try r.bytes()).len;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(bus.gpa);
    var w: wire.Writer = .init(bus.gpa, &out);
    try w.uint32(@intCast(len));
    try bus.reply(m.message, .{ .signature = "u", .bytes = out.items });
    try waitForHangUp(undefined, bus);
}

test "a write the socket won't take is queued and flushed" {
    const gpa = testing.allocator;
    var f: Fake = .{ .script = slowReaderScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    const small: i32 = 4096;
    try testing.expectEqual(0, linux.setsockopt(c.fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&small), @sizeOf(i32)));

    const n = 256 << 10;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    std.mem.writeInt(u32, try out.addManyAsArray(gpa, 4), n, .little);
    try out.appendNTimes(gpa, 'z', n);
    const serial = try c.call(.{ .path = "/big", .member = "Take" }, .{ .signature = "ay", .bytes = out.items });
    try testing.expect(c.wantsWrite());
    f.go.store(true, .release);

    const deadline = nowMs() + 2000;
    const answer = while (true) {
        if (try c.next()) |m| break m;
        if (nowMs() > deadline) return error.TestTimeout;
        try c.pollOnce(100);
    };
    var m = answer;
    defer m.deinit(gpa);
    try testing.expect(!c.wantsWrite());
    try testing.expectEqual(serial, m.message.header.fields.reply_serial.?);
    var r = m.message.reader();
    try testing.expectEqual(n, try r.uint32());
}

/// Waits for the test's go, then sends a signal without fds and one with
/// a pipe holding "fd", so the client reads both at once.
fn plainThenFdScript(f: *Fake, bus: *Connection) !void {
    f.waitForGo();
    try bus.signal("/a", "org.example.A", "Plain", .{});
    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.TestPipe;
    defer closeFd(pipe[0]);
    try writeAll(pipe[1], "fd");
    closeFd(pipe[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(bus.gpa);
    var w: wire.Writer = .init(bus.gpa, &out);
    try w.unixFd(0);
    try bus.signal("/a", "org.example.A", "WithFd", .{ .signature = "h", .bytes = out.items, .fds = &.{pipe[0]} });
    f.done.store(true, .release);
    try waitForHangUp(undefined, bus);
}

test "review of #477: a message without fds then one with fds, read in one go" {
    var f: Fake = .{ .script = plainThenFdScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    f.go.store(true, .release);
    f.waitForDone();
    var a = try nextWait(&c);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("Plain", a.message.header.fields.member.?);
    try testing.expectEqual(0, a.fds.len);
    var b = try nextWait(&c);
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("WithFd", b.message.header.fields.member.?);
    try testing.expectEqual(1, b.fds.len);
    var r = b.message.reader();
    const fd = b.takeFd(try r.unixFd()).?;
    defer closeFd(fd);
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("fd", try readAll(fd, &buf));
}

/// Waits for the test's go, then reads calls until `End` and reports
/// their serials in a signal `Report`, "2,3,".
fn serialsScript(f: *Fake, bus: *Connection) !void {
    f.waitForGo();
    var report: [256]u8 = undefined;
    var len: usize = 0;
    while (true) {
        var m = try waitMessage(bus);
        defer m.deinit(bus.gpa);
        len += (try std.fmt.bufPrint(report[len..], "{d},", .{m.message.header.serial})).len;
        if (std.mem.eql(u8, m.message.header.fields.member orelse "", "End")) break;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(bus.gpa);
    try bus.signal("/r", "org.example.Fake", "Report", try stringBody(&out, report[0..len]));
    try waitForHangUp(undefined, bus);
}

test "review of #477: a flush that fails partway sends each message once" {
    testing.log_level = .err; // its warnings are expected (#606)
    var f: Fake = .{ .script = serialsScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    var pipe: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer closeFd(pipe[0]);
    defer closeFd(pipe[1]);
    // 759 fds in flight, the bus not reading yet (serials 2, 3, 4).
    var many: [max_fds]linux.fd_t = undefined;
    @memset(&many, pipe[0]);
    for (0..3) |_| _ = try c.call(.{ .path = "/a", .member = "Fds" }, .{ .fds = &many });
    try testing.expect(!c.wantsWrite());

    // Past RLIMIT_NOFILE in flight, Linux refuses to send more fds
    // (ETOOMANYREFS) unless we're privileged; then nothing fails here and
    // the test checks only the order.
    var old: linux.rlimit = undefined;
    try testing.expectEqual(0, linux.getrlimit(.NOFILE, &old));
    var low = old;
    low.cur = @min(old.cur, 100);
    try testing.expectEqual(0, linux.setrlimit(.NOFILE, &low));
    var restored = false;
    defer if (!restored) {
        _ = linux.setrlimit(.NOFILE, &old);
    };
    // X goes out; Y, with an fd, is refused in the same flush and stays queued.
    try c.queue(.{ .kind = .method_call, .serial = c.takeSerial(), .fields = .{ .path = "/x", .member = "X" } }, .{});
    const y = c.call(.{ .path = "/y", .member = "Y" }, .{ .fds = &.{pipe[0]} });
    try testing.expectEqual(0, linux.setrlimit(.NOFILE, &old));
    restored = true;

    try c.flush();
    _ = try c.call(.{ .path = "/end", .member = "End" }, .{});
    f.go.store(true, .release);
    var m = try nextWait(&c);
    defer m.deinit(testing.allocator);
    try testing.expectEqualStrings("2,3,4,5,6,7,", try firstString(m.message));
    // Queued, so it went out: not an error.
    try testing.expectEqual(6, try y);
}

/// Reads one call and, on the test's go, answers it and hangs up without
/// reading the rest.
fn replyAndCloseScript(f: *Fake, bus: *Connection) !void {
    var m = try waitMessage(bus);
    defer m.deinit(bus.gpa);
    f.waitForGo();
    try bus.reply(m.message, .{});
    // Closed, not shut down: what it didn't read is freed, so the
    // client's socket polls writable and its write fails.
    closeFd(bus.fd);
    bus.fd = -1;
    f.done.store(true, .release);
}

test "review of #477: a reply the bus sent before hanging up is read, with output still queued" {
    const gpa = testing.allocator;
    var f: Fake = .{ .script = replyAndCloseScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    const small: i32 = 4096;
    try testing.expectEqual(0, linux.setsockopt(c.fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&small), @sizeOf(i32)));
    const serial = try c.call(.{ .path = "/a", .member = "Ask" }, .{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const n = 256 << 10;
    std.mem.writeInt(u32, try out.addManyAsArray(gpa, 4), n, .little);
    try out.appendNTimes(gpa, 'z', n);
    _ = try c.call(.{ .path = "/big", .member = "Take" }, .{ .signature = "ay", .bytes = out.items });
    try testing.expect(c.wantsWrite());
    f.go.store(true, .release);
    f.waitForDone();

    var m = try nextWait(&c);
    defer m.deinit(gpa);
    try testing.expectEqual(serial, m.message.header.fields.reply_serial.?);
    try testing.expectError(error.Disconnected, nextWait(&c));
}

fn garbageScript(_: *Fake, bus: *Connection) !void {
    try writeAll(bus.fd, "this is not a D-Bus message at all");
    try waitForHangUp(undefined, bus);
}

fn hugeScript(_: *Fake, bus: *Connection) !void {
    // A signal header claiming a body of almost 2 GiB.
    try writeAll(bus.fd, "l\x04\x00\x01" ++ "\xf0\xff\xff\x7f" ++ "\x01\x00\x00\x00" ++ "\x00\x00\x00\x00");
    try waitForHangUp(undefined, bus);
}

fn missingFdsScript(_: *Fake, bus: *Connection) !void {
    // Says one fd comes with it, sends none.
    try bus.send(.{
        .kind = .signal,
        .serial = bus.takeSerial(),
        .fields = .{ .path = "/a", .interface = "a.b", .member = "C", .unix_fds = 1 },
    }, .{});
    try waitForHangUp(undefined, bus);
}

test "garbage, a message over the cap, or fds claimed but not sent: Disconnected" {
    testing.log_level = .err; // its warnings are expected (#606)
    for ([_]*const fn (*Fake, *Connection) anyerror!void{ garbageScript, hugeScript, missingFdsScript }) |script| {
        var f: Fake = .{ .script = script };
        try f.start();
        defer f.join();
        var c = try f.open();
        defer c.deinit();
        try testing.expectError(error.Disconnected, nextWait(&c));
        try testing.expectError(error.Disconnected, c.next());
        try testing.expectError(error.Disconnected, c.call(.{ .path = "/a", .member = "M" }, .{}));
    }
}

test "the bus hanging up is Disconnected" {
    var f: Fake = .{ .script = hangUpAtOnce };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    try testing.expectError(error.Disconnected, nextWait(&c));
    try testing.expectError(error.Disconnected, c.callWait(.{ .path = "/a", .member = "M" }, .{}, 100));
}

fn busScript(_: *Fake, bus: *Connection) !void {
    while (true) {
        var m = try waitMessage(bus);
        defer m.deinit(bus.gpa);
        const member = m.message.header.fields.member orelse continue;
        var r = m.message.reader();
        const arg = try r.string();
        if (std.mem.eql(u8, member, "RequestName")) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(bus.gpa);
            var w: wire.Writer = .init(bus.gpa, &out);
            // Taken already unless asked to replace it.
            const flags: NameFlags = @bitCast(try r.uint32());
            try w.uint32(if (flags.replace_existing) 1 else 3);
            try bus.reply(m.message, .{ .signature = "u", .bytes = out.items });
        } else if (std.mem.startsWith(u8, arg, "type=")) {
            try bus.reply(m.message, .{});
        } else {
            try bus.replyError(m.message, "org.freedesktop.DBus.Error.MatchRuleInvalid", "bad rule");
        }
    }
}

test "the bus helpers: match rules and names" {
    var f: Fake = .{ .script = busScript };
    try f.start();
    defer f.join();
    var c = try f.open();
    defer c.deinit();
    try c.addMatch("type='signal',interface='org.example.S'", 2000);
    try c.removeMatch("type='signal',interface='org.example.S'", 2000);
    try testing.expectError(error.CallFailed, c.addMatch("nonsense", 2000));
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.MatchRuleInvalid", c.errorName());
    try testing.expectEqual(.exists, try c.requestName("org.example.App", .{}, 2000));
    try testing.expectEqual(.primary_owner, try c.requestName("org.example.App", .{ .replace_existing = true }, 2000));
}

test "live: the session bus answers GetId and ListNames (ZUI_DBUS_LIVE=1)" {
    if (testing.environ.getPosix("ZUI_DBUS_LIVE") == null) return error.SkipZigTest;
    const gpa = testing.allocator;
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    var c = try openSession(gpa, &env, default_timeout_ms);
    defer c.deinit();
    std.debug.print("\ndbus live: unique name {s}, fds {}, guid {s}\n", .{ c.uniqueName(), c.unix_fds, &c.guid });
    var id = try c.callWait(busMethod("GetId"), .{}, 5000);
    defer id.deinit(gpa);
    std.debug.print("dbus live: GetId {s}\n", .{try firstString(id.message)});
    var names = try c.callWait(busMethod("ListNames"), .{}, 5000);
    defer names.deinit(gpa);
    var r = names.message.reader();
    var list = try r.array();
    var count: usize = 0;
    while (list.peek() != null) : (count += 1) {
        const name = try list.string();
        if (count < 8) std.debug.print("dbus live: name {s}\n", .{name});
    }
    std.debug.print("dbus live: {d} names\n", .{count});
    try testing.expect(count > 0);
}

test "what was sent and what was taken leaves no copy in the buffers (a secret's bytes)" {
    var sp: [2]linux.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp)) != .SUCCESS) return error.TestSocket;
    var a: Connection = .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') };
    defer a.deinit();
    var b: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer b.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.string("hunter2-hunter2");
    _ = try a.call(.{ .path = "/s", .member = "Store" }, .{ .signature = "s", .bytes = body.items });
    _ = try a.call(.{ .path = "/s", .member = "Store" }, .{ .signature = "s", .bytes = body.items });
    try a.flush();
    // (A debug build's shrink fills the tail as undefined anyway; a
    // release build relies on `flush` zeroing it.)
    try testing.expect(std.mem.indexOf(u8, a.out.allocatedSlice(), "hunter2") == null);
    var m = try waitMessage(&b);
    m.deinit(testing.allocator);
    // The first message's bytes are gone from `in`; the second's wait.
    try testing.expect(std.mem.indexOf(u8, b.in.items[0..b.in_start], "hunter2") == null);
    var n = try waitMessage(&b);
    n.deinit(testing.allocator);
    try b.receive(); // compacts what was taken
    try testing.expect(std.mem.indexOf(u8, b.in.allocatedSlice(), "hunter2") == null);
}
