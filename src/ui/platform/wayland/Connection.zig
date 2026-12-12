// SPDX-License-Identifier: MIT

//! A client connection to a Wayland compositor: a Unix stream socket
//! carrying wire-format messages, with file descriptors passed alongside
//! as SCM_RIGHTS ancillary data.
//!
//! Linux only (raw syscalls via std.os.linux).

const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire.zig");
const trace = @import("trace.zig");
const log = std.log.scoped(.wayland);

const Connection = @This();

/// libwayland's limit on fds per message; we accept the same per recvmsg.
const max_fds = 28;

fd: linux.fd_t,
/// Next client-side object id. 1 is always wl_display.
// ponytail: ids are never reused; the client range lasts over two years
// at one frame callback per frame at 60 fps, then `newId` fails. Add a
// free list fed by wl_display.delete_id if that ever matters.
next_id: u32 = 2,
/// Interface of each live object, for the debug wire trace.
objects: trace.Objects = .{},

/// Received bytes not yet consumed: in[in_start..in_end].
in: [wire.max_message_size * 4]u8 = undefined,
in_start: usize = 0,
in_end: usize = 0,

/// Received fds not yet taken, FIFO: fds[fd_start..fd_end].
fds: [max_fds * 4]linux.fd_t = undefined,
fd_start: usize = 0,
fd_end: usize = 0,

/// What a connection's calls fail with.
pub const Error = error{ Disconnected, WouldBlock, Unexpected, Malformed, OutOfIds };

/// The highest client object id; 0xFF000000 and up are the server's.
pub const max_client_id: u32 = 0xFEFF_FFFF;

/// A complete message borrowed from the receive buffer. Valid until the
/// next `receive`.
pub const Message = struct {
    header: wire.Header,
    bytes: []const u8,
};

/// Resolves the compositor socket path as libwayland does: an absolute
/// WAYLAND_DISPLAY is used as is, otherwise it is relative to
/// XDG_RUNTIME_DIR; without WAYLAND_DISPLAY, "wayland-0", as libwayland
/// does. `NoDisplay` without XDG_RUNTIME_DIR for a relative name.
pub fn socketPath(buf: []u8, runtime_dir: ?[]const u8, display: ?[]const u8) error{ NoDisplay, NameTooLong }![]const u8 {
    const name = display orelse "wayland-0";
    if (std.fs.path.isAbsolute(name)) {
        if (name.len > buf.len) return error.NameTooLong;
        @memcpy(buf[0..name.len], name);
        return buf[0..name.len];
    }
    const dir = runtime_dir orelse return error.NoDisplay;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch error.NameTooLong;
}

/// Connects to the compositor socket at `path`. `ConnectionRefused`
/// when nothing is there, or nothing listening (refused or reset): no
/// compositor at that name. `AccessDenied` for a socket the app may
/// not open (EACCES, EPERM), not logged.
pub fn connect(path: []const u8) (Error || error{ NameTooLong, ConnectionRefused, AccessDenied })!Connection {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);

    const fd: linux.fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    errdefer _ = linux.close(fd);
    const rc = linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un));
    switch (linux.errno(rc)) {
        .NOENT, .CONNREFUSED, .CONNRESET => return error.ConnectionRefused,
        // Another user's socket, or a directory on the way we may not
        // search: the app's to explain, not a fault of ours.
        .ACCES, .PERM => return error.AccessDenied,
        else => _ = try check(rc),
    }
    return fromFd(fd);
}

/// Wraps an already connected socket (e.g. from WAYLAND_SOCKET or a test).
pub fn fromFd(fd: linux.fd_t) Connection {
    return .{ .fd = fd };
}

/// Closes the socket and any received fds nobody took.
pub fn close(c: *Connection) void {
    while (c.takeFd()) |fd| _ = linux.close(fd);
    _ = linux.close(c.fd);
}

/// Allocates a new client-side object id for a new_id argument;
/// `OutOfIds` once the client range is used up.
pub fn newId(c: *Connection) error{OutOfIds}!u32 {
    if (c.next_id > max_client_id) return error.OutOfIds;
    defer c.next_id += 1;
    return c.next_id;
}

/// `newId` for an object of interface `i`, remembered so the debug wire
/// trace can name it.
pub fn newObject(c: *Connection, i: trace.Interface) error{OutOfIds}!u32 {
    const id = try c.newId();
    c.objects.put(id, i);
    return id;
}

/// Sends one encoded message, with `fds` attached to its first byte.
// ponytail: one sendmsg per message; batch into an out buffer if syscall
// count ever shows up in a profile.
pub fn send(c: *Connection, msg: []const u8, fds: []const linux.fd_t) Error!void {
    std.debug.assert(fds.len <= max_fds);
    var control: [cmsgSpace(max_fds)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var sent: usize = 0;
    var first = true;
    while (sent < msg.len) {
        var iov = [_]std.posix.iovec_const{.{ .base = msg[sent..].ptr, .len = msg.len - sent }};
        var hdr: linux.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
        if (first and fds.len > 0) {
            const cmsg: *linux.cmsghdr = @ptrCast(&control);
            cmsg.* = .{ .len = cmsgLen(fds.len), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
            @memcpy(cmsgData(&control)[0..fds.len], fds);
            hdr.control = &control;
            hdr.controllen = cmsgSpace(fds.len);
        }
        sent += try check(linux.sendmsg(c.fd, &hdr, linux.MSG.NOSIGNAL));
        first = false;
    }
}

/// A file descriptor argument. It takes no bytes in the message; it is
/// sent alongside as SCM_RIGHTS ancillary data.
pub const Fd = struct { fd: linux.fd_t };

/// An array argument: length-prefixed bytes, padded to 4. A string
/// literal would encode as a string (with a NUL), so arrays say so.
pub const Array = struct { bytes: []const u8 };

/// Encodes and sends one request. `args` is a tuple in protocol order:
/// `u32` (uint, object, new_id), `i32` (int), `wire.Fixed`, a string
/// (`[]const u8` or literal), `Array`, or `Fd`. Non-negative integer literals
/// encode as uint. An untyped new_id (wl_registry.bind) is just its three
/// parts: interface string, version, id.
pub fn request(c: *Connection, object: u32, opcode: u16, args: anytype) Error!void {
    var buf: [wire.max_message_size]u8 = undefined;
    var fds: [max_fds]linux.fd_t = undefined;
    var n_fds: usize = 0;
    var w = wire.Writer.begin(&buf, object, opcode);
    inline for (args) |arg| {
        const T = @TypeOf(arg);
        switch (T) {
            u32, comptime_int => w.uint(arg),
            i32 => w.int(arg),
            wire.Fixed => w.fixed(arg),
            Array => w.array(arg.bytes),
            Fd => {
                fds[n_fds] = arg.fd;
                n_fds += 1;
            },
            []const u8, []u8, ?[]const u8 => w.string(arg), // null: the null string
            else => if (comptime isStringLiteral(T)) w.string(arg) else @compileError("unsupported argument type " ++ @typeName(T)),
        }
    }
    const msg = w.finish();
    log.debug("-> {f}", .{trace.Fmt{ .objects = &c.objects, .msg = msg, .direction = .request }});
    try c.send(msg, fds[0..n_fds]);
}

fn isStringLiteral(comptime T: type) bool {
    const info = @typeInfo(T);
    return info == .pointer and info.pointer.size == .one and
        @typeInfo(info.pointer.child) == .array and @typeInfo(info.pointer.child).array.child == u8;
}

/// Reads whatever the socket has into the receive buffer (blocking until
/// at least one byte arrives). Received fds are queued for `takeFd`.
pub fn receive(c: *Connection) Error!void {
    // Move unconsumed bytes to the front so there is room to read.
    const pending = c.in_end - c.in_start;
    std.mem.copyForwards(u8, c.in[0..pending], c.in[c.in_start..c.in_end]);
    c.in_start = 0;
    c.in_end = pending;
    const fd_pending = c.fd_end - c.fd_start;
    std.mem.copyForwards(linux.fd_t, c.fds[0..fd_pending], c.fds[c.fd_start..c.fd_end]);
    c.fd_start = 0;
    c.fd_end = fd_pending;

    var control: [cmsgSpace(max_fds)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var iov = [_]std.posix.iovec{.{ .base = c.in[c.in_end..].ptr, .len = c.in.len - c.in_end }};
    var hdr: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const n = try check(linux.recvmsg(c.fd, &hdr, linux.MSG.CMSG_CLOEXEC));
    if (n == 0) return error.Disconnected;
    c.in_end += n;

    // Collect SCM_RIGHTS fds from every control message.
    var off: usize = 0;
    while (off + @sizeOf(linux.cmsghdr) <= hdr.controllen) {
        const cmsg: *const linux.cmsghdr = @ptrCast(@alignCast(&control[off]));
        if (cmsg.len < @sizeOf(linux.cmsghdr)) break;
        if (cmsg.level == linux.SOL.SOCKET and cmsg.type == linux.SCM.RIGHTS) {
            const count = (cmsg.len - cmsgLen(0)) / @sizeOf(linux.fd_t);
            const data: [*]align(1) const linux.fd_t = @ptrCast(&control[off + cmsgLen(0)]);
            for (data[0..count]) |fd| {
                if (c.fd_end == c.fds.len) return error.Unexpected; // compositor flooded us with fds
                c.fds[c.fd_end] = fd;
                c.fd_end += 1;
            }
        }
        off += std.mem.alignForward(usize, cmsg.len, linux.cmsg_align);
    }
}

/// Returns the next complete message in the receive buffer, or null if
/// more bytes are needed (call `receive`). `error.Malformed` if the
/// compositor sent a size no valid message has; the connection is then
/// unusable, since message boundaries are lost.
pub fn nextMessage(c: *Connection) error{Malformed}!?Message {
    const bytes = c.in[c.in_start..c.in_end];
    const header = try wire.Header.parse(bytes) orelse return null;
    c.in_start += header.size;
    const msg = bytes[0..header.size];
    log.debug("<- {f}", .{trace.Fmt{ .objects = &c.objects, .msg = msg, .direction = .event }});
    // wl_display.delete_id(id): the compositor is done with that object.
    if (header.object == 1 and header.opcode == 1 and msg.len >= 12) c.objects.remove(std.mem.readInt(u32, msg[8..12], .native));
    return .{ .header = header, .bytes = msg };
}

/// Takes the oldest received fd. Events with fd arguments consume them in
/// order, so call this while decoding such an event.
pub fn takeFd(c: *Connection) ?linux.fd_t {
    if (c.fd_start == c.fd_end) return null;
    defer c.fd_start += 1;
    return c.fds[c.fd_start];
}

fn cmsgLen(n_fds: usize) usize {
    return std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align) + n_fds * @sizeOf(linux.fd_t);
}

fn cmsgSpace(n_fds: usize) usize {
    return std.mem.alignForward(usize, cmsgLen(n_fds), linux.cmsg_align);
}

fn cmsgData(control: []u8) [*]align(1) linux.fd_t {
    return @ptrCast(&control[cmsgLen(0)]);
}

/// Turns a raw syscall return into a value or an error, retrying nothing.
fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .AGAIN => error.WouldBlock,
        .PIPE, .CONNRESET, .CONNREFUSED, .NOENT => error.Disconnected,
        else => |e| {
            std.log.scoped(.wayland).err("syscall failed: {s}", .{@tagName(e)});
            return error.Unexpected;
        },
    };
}

test "socketPath joins XDG_RUNTIME_DIR and WAYLAND_DISPLAY" {
    var buf: [108]u8 = undefined;
    try std.testing.expectEqualStrings("/run/user/1000/wayland-1", try socketPath(&buf, "/run/user/1000", "wayland-1"));
    // No WAYLAND_DISPLAY: "wayland-0", as libwayland does.
    try std.testing.expectEqualStrings("/run/user/1000/wayland-0", try socketPath(&buf, "/run/user/1000", null));
    try std.testing.expectEqualStrings("/tmp/wl", try socketPath(&buf, null, "/tmp/wl"));
    try std.testing.expectError(error.NoDisplay, socketPath(&buf, null, "wayland-0"));
}

test "new ids count up from 2 (1 is wl_display)" {
    var c = Connection.fromFd(-1);
    try std.testing.expectEqual(2, c.newId());
    try std.testing.expectEqual(3, c.newId());
}

test "message and fd round trip over a socket pair" {
    var sp: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    var a = Connection.fromFd(sp[0]);
    defer a.close();
    var b = Connection.fromFd(sp[1]);
    defer b.close();

    var pipe: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(0, linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer _ = linux.close(pipe[0]);
    defer _ = linux.close(pipe[1]);

    var buf: [64]u8 = undefined;
    var w = wire.Writer.begin(&buf, 5, 2);
    w.string("hello");
    try a.send(w.finish(), &.{pipe[1]});
    var w2 = wire.Writer.begin(&buf, 6, 0);
    try a.send(w2.finish(), &.{});

    try b.receive();
    const ev = (try b.nextMessage()).?;
    try std.testing.expectEqual(5, ev.header.object);
    try std.testing.expectEqual(2, ev.header.opcode);
    var r = wire.Reader.init(ev.bytes);
    try std.testing.expectEqualStrings("hello", (try r.string()).?);
    const fd = b.takeFd().?;
    defer _ = linux.close(fd);
    try std.testing.expect(fd != pipe[1]); // a new descriptor for the same pipe
    try std.testing.expectEqual(null, b.takeFd());
    // Linux ends a read at the boundary of a write that carried fds, so the
    // second message may need another receive. Real event loops do the same.
    const second = (try b.nextMessage()) orelse blk: {
        try b.receive();
        break :blk (try b.nextMessage()).?;
    };
    try std.testing.expectEqual(6, second.header.object);
    try std.testing.expectEqual(null, try b.nextMessage());
}

test "request encodes a tuple of arguments" {
    var sp: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    var a = Connection.fromFd(sp[0]);
    defer a.close();
    var b = Connection.fromFd(sp[1]);
    defer b.close();

    // wl_registry.bind(name, interface, version, id): untyped new_id
    try a.request(2, 0, .{ @as(u32, 7), "wl_compositor", 6, @as(u32, 3) });
    try a.request(9, 2, .{ @as(i32, -1), wire.Fixed.fromInt(1) });

    try b.receive();
    var r = wire.Reader.init((try b.nextMessage()).?.bytes);
    try std.testing.expectEqual(7, try r.uint());
    try std.testing.expectEqualStrings("wl_compositor", (try r.string()).?);
    try std.testing.expectEqual(6, try r.uint());
    try std.testing.expectEqual(3, try r.uint());
    const m2 = (try b.nextMessage()).?;
    try std.testing.expectEqual(9, m2.header.object);
    r = wire.Reader.init(m2.bytes);
    try std.testing.expectEqual(-1, try r.int());
    try std.testing.expectEqual(1.0, (try r.fixed()).toFloat());
}

test "request sends Fd arguments out of band" {
    var sp: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    var a = Connection.fromFd(sp[0]);
    defer a.close();
    var b = Connection.fromFd(sp[1]);
    defer b.close();
    var pipe: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(0, linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer _ = linux.close(pipe[0]);
    defer _ = linux.close(pipe[1]);

    // wl_shm.create_pool(id, fd, size): the fd takes no bytes on the wire
    try a.request(6, 0, .{ @as(u32, 10), Fd{ .fd = pipe[1] }, @as(i32, 4096) });
    try b.receive();
    const m = (try b.nextMessage()).?;
    try std.testing.expectEqual(16, m.header.size);
    const fd = b.takeFd().?;
    _ = linux.close(fd);
}

test "a message claiming size 0 is malformed, not an endless loop" {
    var sp: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    var a = Connection.fromFd(sp[0]);
    defer a.close();
    var b = Connection.fromFd(sp[1]);
    defer b.close();
    const words = [_]u32{ 7, 0 }; // object 7, opcode 0, size 0
    try a.send(std.mem.sliceAsBytes(&words), &.{});
    try b.receive();
    try std.testing.expectError(error.Malformed, b.nextMessage());
}

test "request encodes arrays, empty or not" {
    var sp: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    var a = Connection.fromFd(sp[0]);
    defer a.close();
    var b = Connection.fromFd(sp[1]);
    defer b.close();

    // xdg_toplevel.configure(width, height, states)
    try a.request(4, 0, .{ @as(i32, 10), @as(i32, 20), Array{ .bytes = &.{} } });
    try a.request(4, 0, .{ @as(i32, 10), @as(i32, 20), Array{ .bytes = &.{ 1, 2, 3, 4, 5 } } });

    try b.receive();
    for ([_][]const u8{ &.{}, &.{ 1, 2, 3, 4, 5 } }) |want| {
        const m = (try b.nextMessage()).?;
        var r = wire.Reader.init(m.bytes);
        try std.testing.expectEqual(10, try r.int());
        try std.testing.expectEqual(20, try r.int());
        try std.testing.expectEqualSlices(u8, want, try r.array());
        try std.testing.expect(r.pos == m.bytes.len); // nothing after
    }
}

test "client ids stop below the server's range" {
    var c = Connection.fromFd(-1);
    c.next_id = max_client_id;
    try std.testing.expectEqual(0xFEFF_FFFF, try c.newId());
    try std.testing.expectError(error.OutOfIds, c.newId());
    try std.testing.expectError(error.OutOfIds, c.newId());
}
