// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Where a D-Bus server listens, and a socket connected to it.
//!
//! A D-Bus address is a `;`-separated list of entries, each a transport
//! name, a colon and `key=value` pairs separated by commas:
//! `unix:path=/run/user/1000/bus;unix:abstract=/tmp/dbus-x,guid=...`.
//! Values are escaped like URIs, only simpler: every byte outside
//! `[-0-9A-Za-z_/.\*]` must be written `%xx`. A client tries the entries
//! in order; we take the first one we can connect to (`connectAddress`), a Unix socket by
//! `path` or (Linux only) by `abstract` name. `tmpdir`, `dir` and
//! `runtime` are for servers to listen on, and the other transports
//! (`tcp`, `nonce-tcp`, `unixexec`, `launchd`, `systemd`, `autolaunch`)
//! are skipped.
//!
//! The session bus is named by `DBUS_SESSION_BUS_ADDRESS`; without it
//! (or when it is `autolaunch:`), sd-bus and GDBus look for the socket
//! `$XDG_RUNTIME_DIR/bus`, and so do we.
//!
//! Spec: https://dbus.freedesktop.org/doc/dbus-specification.html
//! ("Server Addresses", "Transports", "Well-known Message Bus Instances").
//!
//! Linux only (raw syscalls via std.os.linux).

const std = @import("std");
const nowMs = @import("auth.zig").nowMs;
const linux = std.os.linux;

/// The size of `sockaddr_un.path`: what `parse` and `session` write.
pub const max_len = 108;

/// What resolving an address fails with.
pub const Error = error{
    /// Not a D-Bus address: a missing `:` or `=`, an empty key or value,
    /// a bad `%` escape, a byte that should have been escaped, or a
    /// `unix` entry without exactly one of path, abstract, dir, tmpdir
    /// and runtime.
    Malformed,
    /// The socket name doesn't fit in `sockaddr_un.path`.
    NameTooLong,
    /// Every entry is one a client can't connect to (or there are none).
    NoUsableAddress,
    /// Neither `DBUS_SESSION_BUS_ADDRESS` nor `XDG_RUNTIME_DIR` is set.
    NoSessionBus,
};

/// What `connect` fails with.
/// `Timeout`: the listener's backlog stayed full past the timeout.
pub const ConnectError = error{ NameTooLong, Disconnected, Timeout, Unexpected };

/// Resolves `address` to the first entry a client can connect to, as the
/// bytes of `sockaddr_un.path`: a filesystem path, or for an abstract
/// socket a nul byte followed by its name. Pass the result to `connect`,
/// or let `connectAddress` try every entry. The whole address is checked,
/// not just the entry taken. The result is in `buf`; a path takes at most
/// 107 bytes (room for its nul), an abstract name 108 with its leading
/// nul. Longer entries are skipped; when all are, `NameTooLong`.
pub fn parse(buf: *[max_len]u8, address: []const u8) Error![]const u8 {
    try checkSyntax(address);
    var entries = std.mem.splitScalar(u8, address, ';');
    var last: Error = error.NoUsableAddress;
    while (entries.next()) |entry| {
        if (entry.len == 0) continue;
        const name = parseEntry(entry, buf) catch |e| {
            last = e; // NameTooLong: Malformed was ruled out above
            continue;
        } orelse continue;
        return name;
    }
    return last;
}

/// Connects to the first entry of `address` that answers, trying them in
/// order as the spec says: an entry too long for `sockaddr_un` or with
/// nobody listening, or not taking connections within `timeout_ms`, is
/// skipped. Returns a socket as `connect` does; when every entry fails,
/// the last failure (`NoUsableAddress` when none was usable). The whole
/// address is checked first (`Malformed`). All entries share one
/// `timeout_ms`: each connect gets an even share of what is left among
/// the entries not yet tried, so a backlogged entry can't take the time a
/// later one needs, and none left is `Timeout`.
pub fn connectAddress(address: []const u8, timeout_ms: u32) (Error || ConnectError)!linux.fd_t {
    try checkSyntax(address);
    const deadline = nowMs() + timeout_ms;
    var untried: i64 = @intCast(std.mem.count(u8, address, ";") + 1);
    var buf: [max_len]u8 = undefined;
    var entries = std.mem.splitScalar(u8, address, ';');
    var last: (Error || ConnectError) = error.NoUsableAddress;
    while (entries.next()) |entry| {
        defer untried -= 1; // this one, whether tried or skipped
        if (entry.len == 0) continue;
        const name = parseEntry(entry, &buf) catch |e| {
            last = e;
            continue;
        } orelse continue;
        const left = deadline - nowMs();
        if (left <= 0) return error.Timeout;
        const share = @divTrunc(left, @max(1, untried));
        return connect(name, @intCast(@max(1, share))) catch |e| switch (e) {
            error.NameTooLong, error.Disconnected, error.Timeout => {
                last = e;
                continue;
            },
            else => return e,
        };
    }
    return last;
}

/// Connects to the session bus: `connectAddress` of `env_address` (the
/// value of `DBUS_SESSION_BUS_ADDRESS`), else the socket
/// `$XDG_RUNTIME_DIR/bus`, with the rules of `session`; a connect waits
/// at most `timeout_ms`.
pub fn connectSession(env_address: ?[]const u8, runtime_dir: ?[]const u8, timeout_ms: u32) (Error || ConnectError)!linux.fd_t {
    if (env_address) |a| {
        if (a.len > 0 and !std.mem.eql(u8, a, "autolaunch:")) return connectAddress(a, timeout_ms);
    }
    var buf: [max_len]u8 = undefined;
    return connect(try session(&buf, null, runtime_dir), timeout_ms);
}

/// The system bus's address when `DBUS_SYSTEM_BUS_ADDRESS` is unset or
/// empty (the spec's well-known one; `/var/run` is `/run` on systemd).
pub const system_default = "unix:path=/var/run/dbus/system_bus_socket";

/// Where the system bus is: `env_address` (the value of
/// `DBUS_SYSTEM_BUS_ADDRESS`) when set and not empty, else
/// `system_default`.
pub fn system(env_address: ?[]const u8) []const u8 {
    const a = env_address orelse return system_default;
    return if (a.len > 0) a else system_default;
}

/// Checks every entry's syntax (`Malformed`), unescaping nothing.
fn checkSyntax(address: []const u8) Error!void {
    var entries = std.mem.splitScalar(u8, address, ';');
    // Empty entries (`a;;b`, a trailing `;`) are skipped, as sd-bus does.
    while (entries.next()) |entry| {
        if (entry.len > 0) _ = try parseEntry(entry, null);
    }
}

/// Where the session bus is: `parse` of `env_address` (the value of
/// `DBUS_SESSION_BUS_ADDRESS`) when set, else the socket
/// `$XDG_RUNTIME_DIR/bus`. An empty or `autolaunch:` address counts as
/// unset; an empty or relative `runtime_dir` as missing
/// (`NoSessionBus`).
pub fn session(buf: *[max_len]u8, env_address: ?[]const u8, runtime_dir: ?[]const u8) Error![]const u8 {
    if (env_address) |a| {
        if (a.len > 0 and !std.mem.eql(u8, a, "autolaunch:")) return parse(buf, a);
    }
    const dir = runtime_dir orelse return error.NoSessionBus;
    if (dir.len == 0 or dir[0] != '/') return error.NoSessionBus;
    return std.fmt.bufPrint(buf[0 .. max_len - 1], "{s}/bus", .{dir}) catch error.NameTooLong;
}

/// Opens a blocking, close-on-exec Unix stream socket connected to
/// `name` (from `parse`: a path, or a nul and an abstract name). Blocking
/// so the auth handshake can read and write it plainly; the connection
/// layer turns on O_NONBLOCK once authenticated. Caller closes the fd.
/// Nobody listening (no such path, refused) is `Disconnected`; a
/// listener whose backlog stays full for `timeout_ms` is `Timeout`.
pub fn connect(name: []const u8, timeout_ms: u32) ConnectError!linux.fd_t {
    std.debug.assert(name.len > 0);
    const limit: usize = if (name[0] == 0) max_len else max_len - 1;
    if (name.len > limit) return error.NameTooLong;
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..name.len], name);

    const fd: linux.fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    errdefer _ = linux.close(fd);
    // The length covers the name only, as libdbus does: an abstract
    // name's trailing zeros would otherwise be part of it.
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + name.len);
    // A Unix connect blocks while the listener's backlog is full, as long
    // as the send timeout says (then EAGAIN: `Timeout`); 0 is forever.
    // ponytail: no EINTR retry; the app's signals would interrupt it.
    try sendTimeout(fd, @max(1, timeout_ms));
    _ = try check(linux.connect(fd, &addr, len));
    try sendTimeout(fd, 0); // blocking writes wait as long as they need
    return fd;
}

/// Checks one `transport:key=value,...` entry. Returns the socket name
/// unescaped into `out` for a usable `unix` entry, null for one we can't
/// connect to. With `out` null, only the syntax is checked.
fn parseEntry(entry: []const u8, out: ?*[max_len]u8) Error!?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, entry, ':') orelse return error.Malformed;
    const transport = entry[0..colon];
    if (transport.len == 0) return error.Malformed;
    const unix = std.mem.eql(u8, transport, "unix");

    var location: ?[2][]const u8 = null;
    var locations: usize = 0;
    if (colon + 1 < entry.len) {
        var pairs = std.mem.splitScalar(u8, entry[colon + 1 ..], ',');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.Malformed;
            const key = pair[0..eq];
            const value = pair[eq + 1 ..];
            if (key.len == 0 or value.len == 0) return error.Malformed;
            _ = try unescape(value, null);
            for ([_][]const u8{ "path", "abstract", "runtime", "dir", "tmpdir" }) |k| {
                if (std.mem.eql(u8, key, k)) {
                    locations += 1;
                    location = .{ key, value };
                }
            }
        }
    }
    if (!unix) return null;
    // The spec: exactly one of path, abstract, runtime, dir, tmpdir.
    if (locations != 1) return error.Malformed;
    const key, const value = location.?; // locations == 1 above

    if (std.mem.eql(u8, key, "runtime")) {
        var yes: [3]u8 = undefined;
        const n = unescape(value, &yes) catch return error.Malformed;
        if (!std.mem.eql(u8, yes[0..n], "yes")) return error.Malformed;
        return null;
    }
    // dir and tmpdir are for servers to listen in.
    const buf = out orelse return null;
    if (std.mem.eql(u8, key, "path")) {
        const n = try unescape(value, buf[0 .. max_len - 1]);
        if (std.mem.indexOfScalar(u8, buf[0..n], 0) != null) return error.Malformed;
        return buf[0..n];
    }
    if (std.mem.eql(u8, key, "abstract")) {
        buf[0] = 0;
        const n = try unescape(value, buf[1..]);
        return buf[0 .. 1 + n];
    }
    return null;
}

/// Unescapes `value` into `out` (when given) and returns its length.
/// `NameTooLong` when `out` is too short; `Malformed` for a `%` without
/// two hex digits or a byte that should have been escaped.
fn unescape(value: []const u8, out: ?[]u8) Error!usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (n += 1) {
        var byte = value[i];
        if (byte == '%') {
            if (value.len - i < 3) return error.Malformed;
            const high = std.fmt.charToDigit(value[i + 1], 16) catch return error.Malformed;
            const low = std.fmt.charToDigit(value[i + 2], 16) catch return error.Malformed;
            byte = high * 16 + low;
            i += 3;
        } else {
            if (!optionallyEscaped(byte)) return error.Malformed;
            i += 1;
        }
        if (out) |o| {
            if (n >= o.len) return error.NameTooLong;
            o[n] = byte;
        }
    }
    return n;
}

/// The bytes a value may hold unescaped: `[-0-9A-Za-z_/.\*]`, the
/// backslash included as libdbus reads it.
fn optionallyEscaped(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-_/.\\*", byte) != null;
}

fn sendTimeout(fd: linux.fd_t, ms: u32) ConnectError!void {
    const tv: linux.timeval = .{ .sec = ms / 1000, .usec = ms % 1000 * 1000 };
    _ = try check(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval)));
}

fn check(rc: usize) ConnectError!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .NOENT, .CONNREFUSED => error.Disconnected,
        .AGAIN => error.Timeout,
        else => |e| {
            std.log.scoped(.dbus).err("syscall failed: {s}", .{@tagName(e)});
            return error.Unexpected;
        },
    };
}

const testing = std.testing;

fn expectParse(expected: []const u8, address: []const u8) !void {
    var buf: [max_len]u8 = undefined;
    try testing.expectEqualStrings(expected, try parse(&buf, address));
}

fn expectParseError(expected: Error, address: []const u8) !void {
    var buf: [max_len]u8 = undefined;
    try testing.expectError(expected, parse(&buf, address));
}

test "the spec's connectable unix addresses resolve to their socket" {
    try expectParse("/tmp/dbus-test", "unix:path=/tmp/dbus-test");
    try expectParse("/tmp/dbus-test", "unix:path=/tmp/dbus-test;unix:path=/tmp/dbus-test2");
    try expectParse("/run/user/1234/bus", "unix:path=/run/user/1234/bus");
    try expectParse("/run/dbus/system_bus_socket", "unix:path=/run/dbus/system_bus_socket");
    try expectParse("/var/run/dbus/system_bus_socket", "unix:path=/var/run/dbus/system_bus_socket");
    try expectParse("\x00/tmp/dbus-U8OSdmf7", "unix:abstract=/tmp/dbus-U8OSdmf7");
}

test "the spec's listen-only and non-unix addresses are not usable" {
    try expectParseError(error.NoUsableAddress, "tcp:host=127.0.0.1,port=4242");
    try expectParseError(error.NoUsableAddress, "tcp:host=127.0.0.1");
    try expectParseError(error.NoUsableAddress, "unix:tmpdir=/tmp");
    try expectParseError(error.NoUsableAddress, "unix:dir=/tmp");
    try expectParseError(error.NoUsableAddress, "unix:runtime=yes");
    try expectParseError(error.NoUsableAddress, "unix:runtime=yes;unix:tmpdir=/tmp");
    try expectParseError(error.NoUsableAddress, "nonce-tcp:host=localhost,port=1,noncefile=/tmp/n");
    try expectParseError(error.NoUsableAddress, "unixexec:path=/bin/sh");
    try expectParseError(error.NoUsableAddress, "launchd:env=DBUS_LAUNCHD_SESSION_BUS_SOCKET");
    try expectParseError(error.NoUsableAddress, "systemd:");
    try expectParseError(error.NoUsableAddress, "autolaunch:");
    try expectParseError(error.NoUsableAddress, "");
    try expectParseError(error.NoUsableAddress, ";;");
}

test "the first usable entry wins after unusable ones" {
    try expectParse("/run/user/1000/bus", "tcp:host=localhost,port=1;unix:tmpdir=/tmp;unix:path=/run/user/1000/bus;unix:path=/other");
    try expectParse("\x00abc", "autolaunch:;unix:abstract=abc,guid=0123456789abcdef0123456789abcdef");
}

test "values are unescaped" {
    try expectParse("/tmp/a b;c", "unix:path=/tmp/a%20b%3bc");
    try expectParse("/tmp/x", "unix:path=%2f%74mp%2Fx");
    try expectParse("/tmp/a-b_c.d*e\\f", "unix:path=/tmp/a-b_c.d*e\\f");
    try expectParse("\x00a\x00b", "unix:abstract=a%00b");
    // Keys and values of entries we skip are checked too.
    try expectParse("/a", "tcp:host=%31%32%37.0.0.1,port=1;unix:path=/a");
}

test "bad escapes and unescaped bytes are malformed" {
    try expectParseError(error.Malformed, "unix:path=/tmp/a%2");
    try expectParseError(error.Malformed, "unix:path=/tmp/a%");
    try expectParseError(error.Malformed, "unix:path=/tmp/a%zz");
    try expectParseError(error.Malformed, "unix:path=/tmp/a b");
    try expectParseError(error.Malformed, "unix:path=/tmp/caf\xc3\xa9");
    try expectParseError(error.Malformed, "unix:path=/a;tcp:host=a b");
    // A nul can't be in a filesystem path.
    try expectParseError(error.Malformed, "unix:path=/tmp/a%00b");
}

test "missing parts and empty values are malformed" {
    try expectParseError(error.Malformed, "unix");
    try expectParseError(error.Malformed, ":path=/a");
    try expectParseError(error.Malformed, "unix:path");
    try expectParseError(error.Malformed, "unix:path=");
    try expectParseError(error.Malformed, "unix:abstract=");
    try expectParseError(error.Malformed, "unix:=x");
    try expectParseError(error.Malformed, "unix:path=/a,,guid=1");
    try expectParseError(error.Malformed, "unix:path=/a,");
    try expectParseError(error.Malformed, "unix:");
    try expectParseError(error.Malformed, "unix:guid=0123");
    try expectParseError(error.Malformed, "unix:path=/a,abstract=b");
    try expectParseError(error.Malformed, "unix:path=/a,path=/b");
    try expectParseError(error.Malformed, "unix:path=/a,tmpdir=/tmp");
    try expectParseError(error.Malformed, "unix:runtime=no");
    try expectParseError(error.Malformed, "unix:path=/a;unix:");
}

test "names too long for sockaddr_un are refused, not truncated" {
    var long: [200]u8 = undefined;
    @memset(&long, 'a');
    var addr: [220]u8 = undefined;
    // 107 bytes of path is the most that fits with its nul.
    const fits = try std.fmt.bufPrint(&addr, "unix:path=/{s}", .{long[0..106]});
    var buf: [max_len]u8 = undefined;
    try testing.expectEqual(107, (try parse(&buf, fits)).len);
    try expectParseError(error.NameTooLong, try std.fmt.bufPrint(&addr, "unix:path=/{s}", .{long[0..107]}));
    // An abstract name has its leading nul and no terminator.
    try testing.expectEqual(108, (try parse(&buf, try std.fmt.bufPrint(&addr, "unix:abstract={s}", .{long[0..107]}))).len);
    try expectParseError(error.NameTooLong, try std.fmt.bufPrint(&addr, "unix:abstract={s}", .{long[0..108]}));
    // Escapes count once unescaped: 35 × "%61" is 35 bytes.
    var escaped: [200]u8 = undefined;
    for (0..35) |i| @memcpy(escaped[i * 3 ..][0..3], "%61");
    try testing.expectEqual(36, (try parse(&buf, try std.fmt.bufPrint(&addr, "unix:path=/{s}", .{escaped[0..105]}))).len);
}

test "the session bus comes from the env address, else the runtime dir" {
    var buf: [max_len]u8 = undefined;
    try testing.expectEqualStrings("/tmp/s", try session(&buf, "unix:path=/tmp/s", "/run/user/1000"));
    try testing.expectEqualStrings("/run/user/1000/bus", try session(&buf, null, "/run/user/1000"));
    try testing.expectEqualStrings("/run/user/1000/bus", try session(&buf, "", "/run/user/1000"));
    try testing.expectEqualStrings("/run/user/1000/bus", try session(&buf, "autolaunch:", "/run/user/1000"));
    try testing.expectError(error.NoSessionBus, session(&buf, null, null));
    try testing.expectError(error.NoSessionBus, session(&buf, null, ""));
    try testing.expectError(error.NoSessionBus, session(&buf, null, "run/user/1000"));
    try testing.expectError(error.NoUsableAddress, session(&buf, "tcp:host=a,port=1", "/run/user/1000"));
    try testing.expectError(error.Malformed, session(&buf, "unix:path=", "/run/user/1000"));
    var long: [110]u8 = undefined;
    @memset(&long, 'a');
    long[0] = '/';
    try testing.expectError(error.NameTooLong, session(&buf, null, long[0..104]));
    try testing.expectEqual(107, (try session(&buf, null, long[0..103])).len);
}

/// A listening Unix socket bound to `name` (sockaddr_un.path bytes).
fn listenOn(name: []const u8) !linux.fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..name.len], name);
    const fd: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    errdefer _ = linux.close(fd);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + name.len);
    try testing.expectEqual(0, linux.bind(fd, @ptrCast(&addr), len));
    try testing.expectEqual(0, linux.listen(fd, 1));
    return fd;
}

fn expectConnects(listener: linux.fd_t, name: []const u8) !void {
    const fd = try connect(name, 1000);
    defer _ = linux.close(fd);
    // Blocking and close-on-exec, as documented.
    try testing.expectEqual(0, linux.fcntl(fd, linux.F.GETFL, 0) & linux.SOCK.NONBLOCK);
    try testing.expect(linux.fcntl(fd, linux.F.GETFD, 0) & linux.FD_CLOEXEC != 0);
    const peer: linux.fd_t = @intCast(linux.accept4(listener, null, null, linux.SOCK.CLOEXEC));
    defer _ = linux.close(peer);
    try testing.expectEqual(1, linux.sendto(fd, "x", 1, linux.MSG.NOSIGNAL, null, 0));
    var got: [1]u8 = undefined;
    try testing.expectEqual(1, linux.read(peer, &got, 1));
    try testing.expectEqual('x', got[0]);
}

test "connect reaches a socket by path" {
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/zui-dbus-address-test-{d}", .{linux.getpid()}, 0);
    _ = linux.unlink(path);
    const listener = try listenOn(path);
    defer _ = linux.close(listener);
    defer _ = linux.unlink(path);
    try expectConnects(listener, path);
}

test "connect reaches a socket by abstract name" {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "\x00zui-dbus-address-test-{d}", .{linux.getpid()});
    const listener = try listenOn(name);
    defer _ = linux.close(listener);
    try expectConnects(listener, name);
}

test "connect to nobody is Disconnected, too long is NameTooLong" {
    try testing.expectError(error.Disconnected, connect("/nonexistent/zui-dbus-address-test", 1000));
    try testing.expectError(error.Disconnected, connect("\x00zui-dbus-address-test-nobody-listens", 1000));
    var long: [max_len]u8 = undefined;
    @memset(&long, 'a');
    long[0] = '/';
    try testing.expectError(error.NameTooLong, connect(&long, 1000));
}

test "review of #475: a too-long first entry falls through to the next usable one" {
    var long: [150]u8 = undefined;
    @memset(&long, 'a');
    var addr: [220]u8 = undefined;
    try expectParse("/run/user/1000/bus", try std.fmt.bufPrint(&addr, "unix:path=/{s};unix:path=/run/user/1000/bus", .{&long}));
    // All of them too long: the error says why.
    try expectParseError(error.NameTooLong, try std.fmt.bufPrint(&addr, "unix:path=/{s}", .{&long}));
}

test "review of #475: connecting tries each entry until one answers" {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "\x00zui-dbus-address-fallback-{d}", .{linux.getpid()});
    const listener = try listenOn(name);
    defer _ = linux.close(listener);
    var long: [150]u8 = undefined;
    @memset(&long, 'a');
    var addr: [300]u8 = undefined;
    const list = try std.fmt.bufPrint(&addr, "unix:path=/nonexistent/zui;unix:path=/{s};tcp:host=a,port=1;unix:abstract={s}", .{ &long, name[1..] });
    const fd = try connectAddress(list, 1000);
    defer _ = linux.close(fd);
    const peer: linux.fd_t = @intCast(linux.accept4(listener, null, null, linux.SOCK.CLOEXEC));
    _ = linux.close(peer);
    // Nobody answers anywhere: the last failure.
    try testing.expectError(error.Disconnected, connectAddress("unix:path=/nonexistent/a;unix:abstract=zui-nobody-listens", 1000));
    try testing.expectError(error.NoUsableAddress, connectAddress("tcp:host=a,port=1", 1000));
    try testing.expectError(error.Malformed, connectAddress("unix:path=/nonexistent/a;bad", 1000));
    // The session bus: its env address, tried the same way.
    const session_fd = try connectSession(list, "/run/user/1000", 1000);
    _ = linux.close(session_fd);
    const peer2: linux.fd_t = @intCast(linux.accept4(listener, null, null, linux.SOCK.CLOEXEC));
    _ = linux.close(peer2);
    try testing.expectError(error.NoSessionBus, connectSession(null, null, 1000));
}

test "the system bus: DBUS_SYSTEM_BUS_ADDRESS, else the well-known socket" {
    try std.testing.expectEqualStrings(system_default, system(null));
    try std.testing.expectEqualStrings(system_default, system(""));
    try std.testing.expectEqualStrings("unix:path=/x", system("unix:path=/x"));
}
