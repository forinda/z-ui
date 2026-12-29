//! A connection to a PulseAudio server (#1073, Linux): pipewire-pulse on PipeWire desktops, PulseAudio itself on
//! older ones. It plays: playback streams fed with audio as the server asks for it. The wire format is `wire.zig`'s.
//!
//! Meant for an audio thread (`zui.audio`), never the frame loop: every wait is bounded (`open`'s and `create`'s by a
//! deadline, `poll`'s by its timeout), but they do wait. The socket is nonblocking; what the server sends is read in
//! whole packets, each checked, and a malformed one or a hang-up ends the connection (`error.Disconnected`).
//!
//! Found as libpulse finds it: `$PULSE_SERVER` (a `unix:` path; TCP servers aren't used), else
//! `$PULSE_RUNTIME_PATH/native`, else `$XDG_RUNTIME_DIR/pulse/native`. The cookie: `$PULSE_COOKIE`, else
//! `$XDG_CONFIG_HOME/pulse/cookie` (`~/.config/pulse/cookie`), else `~/.pulse-cookie`; none is sent as zeros (a
//! server that doesn't check takes it, pipewire-pulse doesn't).
//!
//! ponytail: no shared memory (audio is copied through the socket: a few hundred KiB a second), no TCP servers, no
//! recording yet (#815's input), at most `max_streams` streams.
const Client = @This();

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const wire = @import("wire.zig");
const files = @import("../wayland/files.zig");

const log = std.log.scoped(.audio);

/// Streams a connection plays at once.
pub const max_streams = 8;
/// How long `open` waits for the server to answer.
pub const open_ms = 2000;
/// Packets `poll` takes a call: a server that never stops sending can't keep the audio thread from its work.
pub const max_take = 64;

fd: linux.fd_t,
/// The protocol version both speak.
version: u32 = wire.version,
next_tag: u32 = 0,
/// What's been read and not yet taken: a frame's header and its payload.
in: [wire.header_len + wire.max_packet]u8 = undefined,
in_len: usize = 0,
/// The packet at the buffer's start was handed out: dropped before the next is read.
taken: bool = false,
/// A frame went out only in part (a write's deadline passed partway): the stream of frames can't be picked up again,
/// so the connection is over (review of #1073).
broken: bool = false,
streams: [max_streams]?State = @splat(null),

/// A stream's state, as the server's messages leave it.
pub const State = struct {
    channel: u32,
    sink_input: u32,
    spec: wire.Spec,
    /// Bytes the server asked for and hasn't been sent.
    wanted: u64,
    /// Bytes the server keeps queued.
    target: u32,
    /// The server ran out of data this many times.
    underflows: u32 = 0,
    /// It started playing.
    started: bool = false,
    /// The server ended it (its sink went away, the user killed it): write no more.
    killed: bool = false,
    /// A drain asked (`drain`) has played to its end.
    drained: bool = false,
    drain_tag: ?u32 = null,
};

/// A stream, by its place in `streams`.
pub const Stream = enum(u8) { _ };

pub const Error = error{
    /// No server: no socket, or it refused the connection.
    NoServer,
    /// The server refused us: the cookie, or permission.
    AccessDenied,
    /// The server hung up, or sent what doesn't read.
    Disconnected,
    /// It didn't answer in time.
    Timeout,
    /// It refused a request (a stream it can't play).
    Refused,
    /// No room for another stream.
    TooManyStreams,
    OutOfMemory,
};

/// Where the server and the cookie are.
pub const Env = struct {
    pulse_server: ?[]const u8 = null,
    pulse_runtime_path: ?[]const u8 = null,
    xdg_runtime_dir: ?[]const u8 = null,
    pulse_cookie: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
};

/// The server's socket path, in `buf`: null when none is named or it doesn't fit a socket address.
pub fn socketPath(env: Env, buf: *[108]u8) ?[:0]const u8 {
    if (env.pulse_server) |s| {
        // The first `unix:` entry of a list; a bare absolute path is one too. TCP servers are passed over.
        var it = std.mem.tokenizeAny(u8, s, " ");
        while (it.next()) |entry| {
            const path = if (std.mem.startsWith(u8, entry, "unix:")) entry[5..] else if (std.mem.startsWith(u8, entry, "/")) entry else continue;
            return std.fmt.bufPrintSentinel(buf, "{s}", .{path}, 0) catch null;
        }
        return null;
    }
    if (absolute(env.pulse_runtime_path)) |dir| return std.fmt.bufPrintSentinel(buf, "{s}/native", .{dir}, 0) catch null;
    if (absolute(env.xdg_runtime_dir)) |dir| return std.fmt.bufPrintSentinel(buf, "{s}/pulse/native", .{dir}, 0) catch null;
    return null;
}

fn absolute(p: ?[]const u8) ?[]const u8 {
    const s = p orelse return null;
    return if (s.len > 0 and s[0] == '/') s else null;
}

/// The cookie's paths, most wanted first, in `bufs`.
pub fn cookiePaths(env: Env, bufs: *[3][std.fs.max_path_bytes]u8) [3]?[:0]const u8 {
    var out: [3]?[:0]const u8 = @splat(null);
    if (absolute(env.pulse_cookie)) |p| out[0] = std.fmt.bufPrintSentinel(&bufs[0], "{s}", .{p}, 0) catch null;
    if (absolute(env.xdg_config_home)) |c|
        out[1] = std.fmt.bufPrintSentinel(&bufs[1], "{s}/pulse/cookie", .{c}, 0) catch null
    else if (absolute(env.home)) |h|
        out[1] = std.fmt.bufPrintSentinel(&bufs[1], "{s}/.config/pulse/cookie", .{h}, 0) catch null;
    if (absolute(env.home)) |h| out[2] = std.fmt.bufPrintSentinel(&bufs[2], "{s}/.pulse-cookie", .{h}, 0) catch null;
    return out;
}

/// The cookie: the first of `cookiePaths` that reads as one (its first 256 bytes); zeros when none does.
pub fn loadCookie(gpa: std.mem.Allocator, env: Env) error{OutOfMemory}![wire.cookie_len]u8 {
    var cookie: [wire.cookie_len]u8 = @splat(0);
    var bufs: [3][std.fs.max_path_bytes]u8 = undefined;
    for (cookiePaths(env, &bufs)) |path| {
        const p = path orelse continue;
        const bytes = try files.read(gpa, p, wire.cookie_len) orelse continue;
        defer {
            @memset(bytes, 0);
            gpa.free(bytes);
        }
        if (bytes.len < wire.cookie_len) continue;
        @memcpy(&cookie, bytes[0..wire.cookie_len]);
        return cookie;
    }
    log.info("no PulseAudio cookie found: sending none", .{});
    return cookie;
}

/// Connects to the server `env` names, as the app `name` (`app_id` its id, may be empty).
pub fn open(gpa: std.mem.Allocator, env: Env, name: []const u8, app_id: []const u8) Error!Client {
    if (builtin.os.tag != .linux) return error.NoServer;
    var buf: [108]u8 = undefined;
    const path = socketPath(env, &buf) orelse return error.NoServer;
    var cookie = try loadCookie(gpa, env);
    defer @memset(&cookie, 0);
    const deadline = now() + open_ms;
    const fd = try connectUnix(path, deadline);
    errdefer _ = linux.close(fd);
    return handshake(fd, &cookie, name, app_id, deadline);
}

fn connectUnix(path: [:0]const u8, deadline: i64) Error!linux.fd_t {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NoServer;
    @memcpy(addr.path[0..path.len], path);
    // Nonblocking: reads and writes wait in `poll`, to a deadline.
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.NoServer;
    const fd: linux.fd_t = @intCast(rc);
    while (true) switch (linux.errno(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un)))) {
        .SUCCESS => break,
        .INTR => continue,
        // A full backlog: tried again shortly, to the deadline (a unix socket either connects or refuses at once
        // otherwise).
        .AGAIN => {
            if (now() >= deadline) {
                _ = linux.close(fd);
                return error.Timeout;
            }
            _ = linux.poll(&[0]linux.pollfd{}, 0, 10);
        },
        .ACCES, .PERM => {
            _ = linux.close(fd);
            return error.AccessDenied;
        },
        else => {
            _ = linux.close(fd);
            return error.NoServer;
        },
    };
    return fd;
}

/// `AUTH` and `SET_CLIENT_NAME` on a connected socket (the server's side, in tests), by `deadline`.
pub fn handshake(fd: linux.fd_t, cookie: *const [wire.cookie_len]u8, name: []const u8, app_id: []const u8, deadline: i64) Error!Client {
    var c: Client = .{ .fd = fd };
    var buf: [512]u8 = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    const auth_tag = c.tag();
    wire.auth(&w, auth_tag, cookie) catch unreachable; // 286 bytes
    try c.sendPacket(w.slice(), deadline);
    c.version = wire.authReply(try c.awaitReply(auth_tag, deadline)) catch return error.Disconnected;
    w = .{ .buf = &buf };
    const name_tag = c.tag();
    wire.setClientName(&w, name_tag, cut(name), cut(app_id)) catch return error.OutOfMemory;
    try c.sendPacket(w.slice(), deadline);
    _ = try c.awaitReply(name_tag, deadline);
    return c;
}

/// Names past 128 bytes are cut on a character: room in a packet.
fn cut(s: []const u8) []const u8 {
    if (s.len <= 128) return s;
    var n: usize = 128;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}

pub fn close(c: *Client) void {
    _ = linux.close(c.fd);
    c.* = undefined;
}

fn tag(c: *Client) u32 {
    defer c.next_tag = (c.next_tag + 1) % wire.no_tag;
    return c.next_tag;
}

/// A playback stream, as `p` asks.
pub fn create(c: *Client, p: wire.Playback, deadline: i64) Error!Stream {
    const slot = for (c.streams, 0..) |s, i| {
        if (s == null) break i;
    } else return error.TooManyStreams;
    var buf: [512]u8 = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    const t = c.tag();
    wire.createPlayback(&w, t, .{ .spec = p.spec, .name = cut(p.name), .target = p.target, .corked = p.corked, .volume = p.volume }) catch return error.OutOfMemory;
    try c.sendPacket(w.slice(), deadline);
    const made = wire.createdReply(try c.awaitReply(t, deadline), c.version, p.spec) catch return error.Disconnected;
    c.streams[slot] = .{ .channel = made.channel, .sink_input = made.sink_input, .spec = made.spec, .wanted = made.missing, .target = made.target };
    return @fromBackingInt(@intCast(slot));
}

/// A stream's state.
pub fn state(c: *Client, s: Stream) *State {
    return &(c.streams[@backingInt(s)].?);
}

/// Sends what `bytes` the stream was asked for (whole frames, in pieces of at most `wire.max_audio_frame`), by
/// `deadline`; how many went. A killed stream takes none.
pub fn write(c: *Client, s: Stream, bytes: []const u8, deadline: i64) Error!usize {
    const st = c.state(s);
    if (st.killed) return 0;
    const frame = st.spec.frameSize();
    var n: usize = @intCast(@min(bytes.len, st.wanted));
    n -= n % frame;
    var sent: usize = 0;
    while (sent < n) {
        var piece: usize = @min(n - sent, wire.max_audio_frame);
        piece -= piece % frame;
        try c.sendFrame(.{ .length = @intCast(piece), .channel = st.channel }, bytes[sent..][0..piece], deadline);
        sent += piece;
        st.wanted -= piece;
    }
    return sent;
}

/// Pauses or resumes a stream (nothing asked while paused).
pub fn cork(c: *Client, s: Stream, paused: bool, deadline: i64) Error!void {
    var buf: [32]u8 = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    wire.cork(&w, c.tag(), c.state(s).channel, paused) catch unreachable;
    try c.sendPacket(w.slice(), deadline);
}

/// Drops what the server holds of a stream (a stop that shouldn't play out).
pub fn flush(c: *Client, s: Stream, deadline: i64) Error!void {
    try c.onChannel(.flush_playback_stream, s, deadline);
}

/// Asks to be told once what was sent has played (`State.drained`).
pub fn drain(c: *Client, s: Stream, deadline: i64) Error!void {
    var buf: [32]u8 = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    const t = c.tag();
    wire.onChannel(&w, .drain_playback_stream, t, c.state(s).channel) catch unreachable;
    c.state(s).drain_tag = t;
    c.state(s).drained = false;
    try c.sendPacket(w.slice(), deadline);
}

/// Ends a stream; its place is free again.
pub fn delete(c: *Client, s: Stream, deadline: i64) Error!void {
    const st = c.streams[@backingInt(s)] orelse return;
    c.streams[@backingInt(s)] = null;
    if (st.killed) return;
    var buf: [32]u8 = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    wire.onChannel(&w, .delete_playback_stream, c.tag(), st.channel) catch unreachable;
    try c.sendPacket(w.slice(), deadline);
}

/// Sets a stream's volume (`wire.volume_norm` is 100%).
pub fn setVolume(c: *Client, s: Stream, volume: u32, deadline: i64) Error!void {
    var buf: [300]u8 = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    const st = c.state(s);
    wire.setVolume(&w, c.tag(), st.sink_input, st.spec.channels, volume) catch unreachable;
    try c.sendPacket(w.slice(), deadline);
}

fn onChannel(c: *Client, command: wire.Command, s: Stream, deadline: i64) Error!void {
    var buf: [32]u8 = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    wire.onChannel(&w, command, c.tag(), c.state(s).channel) catch unreachable;
    try c.sendPacket(w.slice(), deadline);
}

/// Waits up to `timeout_ms` for the server, then takes all it sent: requests, underflows, kills, drains.
pub fn poll(c: *Client, timeout_ms: i32) Error!void {
    var pf = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
    _ = linux.poll(&pf, 1, timeout_ms);
    for (0..max_take) |_| c.take((try c.next()) orelse return);
}

fn take(c: *Client, m: wire.Message) void {
    switch (m) {
        .request => |r| if (c.byChannel(r.channel)) |st| {
            st.wanted = @min(st.wanted + r.bytes, 1 << 32);
        },
        .underflow => |ch| if (c.byChannel(ch)) |st| {
            st.underflows +|= 1;
        },
        .started => |ch| if (c.byChannel(ch)) |st| {
            st.started = true;
        },
        .killed => |ch| if (c.byChannel(ch)) |st| {
            st.killed = true;
            st.wanted = 0;
        },
        .reply => |r| for (&c.streams) |*s| if (s.*) |*st| if (st.drain_tag == r.tag) {
            st.drain_tag = null;
            st.drained = true;
        },
        .failed => |f| log.info("the sound server refused request {d}: error {d}", .{ f.tag, f.code }),
        .overflow, .suspended, .other => {},
    }
}

fn byChannel(c: *Client, channel: u32) ?*State {
    for (&c.streams) |*s| if (s.*) |*st| if (st.channel == channel) return st;
    return null;
}

/// Waits for the answer to `t`, taking what else comes meanwhile; refused: `AccessDenied` for a cookie or
/// permission, else `Refused`.
fn awaitReply(c: *Client, t: u32, deadline: i64) Error!wire.Reader {
    while (true) {
        while (try c.next()) |m| {
            switch (m) {
                .reply => |r| if (r.tag == t) return r.rest,
                .failed => |f| if (f.tag == t) return switch (f.code) {
                    wire.err_access, wire.err_authkey => error.AccessDenied,
                    wire.err_version => error.Disconnected,
                    else => error.Refused,
                },
                else => {},
            }
            c.take(m);
            // A server that keeps sending: the deadline still holds.
            if (now() >= deadline) return error.Timeout;
        }
        const left = deadline - now();
        if (left <= 0) return error.Timeout;
        var pf = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&pf, 1, @intCast(@min(left, 1000)));
    }
}

/// The next whole packet read, or null when none is in yet. The message's slices point into `in` and are good
/// until the next call.
fn next(c: *Client) Error!?wire.Message {
    if (c.broken) return error.Disconnected;
    // A packet taken last time leaves the buffer.
    if (c.in_len >= wire.header_len) {
        const h = wire.Header.parse(c.in[0..wire.header_len]) catch return error.Disconnected;
        const whole = wire.header_len + h.length;
        if (c.in_len >= whole and c.taken) {
            std.mem.copyForwards(u8, c.in[0 .. c.in_len - whole], c.in[whole..c.in_len]);
            c.in_len -= whole;
        }
    }
    c.taken = false;
    while (true) {
        if (c.in_len >= wire.header_len) {
            const h = wire.Header.parse(c.in[0..wire.header_len]) catch return error.Disconnected;
            if (c.in_len >= wire.header_len + h.length) {
                c.taken = true;
                return wire.message(c.in[wire.header_len..][0..h.length]) catch return error.Disconnected;
            }
        }
        const n = linux.read(c.fd, c.in[c.in_len..].ptr, c.in.len - c.in_len);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) return error.Disconnected else {
                c.in_len += n;
            },
            .INTR => {},
            .AGAIN => return null,
            else => return error.Disconnected,
        }
    }
}

/// A packet's frame.
fn sendPacket(c: *Client, payload: []const u8, deadline: i64) Error!void {
    try c.sendFrame(.{ .length = @intCast(payload.len), .channel = wire.packet_channel }, payload, deadline);
}

/// A frame, whole or not at all: `Timeout` when its deadline passes before any of it went; past its first byte the
/// connection ends instead (`broken`: the next frame would start in the middle of this one).
fn sendFrame(c: *Client, h: wire.Header, payload: []const u8, deadline: i64) Error!void {
    if (c.broken) return error.Disconnected;
    const head = h.encode();
    var off: usize = 0;
    const total = head.len + payload.len;
    while (off < total) {
        const part = if (off < head.len) head[off..] else payload[off - head.len ..];
        const n = linux.sendto(c.fd, part.ptr, part.len, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(n)) {
            .SUCCESS => off += n,
            .INTR => {},
            .AGAIN => {
                const left = deadline - now();
                if (left <= 0) {
                    if (off == 0) return error.Timeout;
                    c.breakOff();
                    return error.Disconnected;
                }
                var pf = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.OUT, .revents = 0 }};
                _ = linux.poll(&pf, 1, @intCast(@min(left, 1000)));
            },
            else => {
                c.breakOff();
                return error.Disconnected;
            },
        }
    }
}

fn breakOff(c: *Client) void {
    c.broken = true;
    _ = linux.shutdown(c.fd, linux.SHUT.RDWR);
    log.info("the sound server stopped taking data: connection ended", .{});
}

/// The monotonic clock in ms.
pub fn now() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

const testing = std.testing;

/// A socket pair: the client's end nonblocking, as `connectUnix` makes it; the server's the test's.
fn pair() ![2]linux.fd_t {
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    _ = linux.fcntl(sp[0], linux.F.SETFL, linux.fcntl(sp[0], linux.F.GETFL, 0) | 0o4000); // O_NONBLOCK
    return sp;
}

/// The server sends a packet: `command`, `tag`, then what `rest` writes.
fn says(fd: linux.fd_t, command: wire.Command, t: u32, rest: anytype) !void {
    var buf: [1024]u8 = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    try wire.begin(&w, command, t);
    try rest.write(&w);
    const h: wire.Header = .{ .length = @intCast(w.len), .channel = wire.packet_channel };
    // One send: the socket's buffer holds many more packets so than in two pieces each.
    var whole: [wire.header_len + 1024]u8 = undefined;
    @memcpy(whole[0..wire.header_len], &h.encode());
    @memcpy(whole[wire.header_len..][0..w.len], w.slice());
    const n = wire.header_len + w.len;
    try testing.expectEqual(n, linux.sendto(fd, &whole, n, 0, null, 0));
}

const U32s = struct {
    v: []const u32,
    fn write(s: U32s, w: *wire.Writer) !void {
        for (s.v) |x| try w.putU32(x);
    }
};
const Created = struct {
    channel: u32,
    fn write(s: Created, w: *wire.Writer) !void {
        for ([_]u32{ s.channel, 0x1f3, 1024, 0x40_0000, 1024, 960, 256 }) |x| try w.putU32(x);
        try w.putSpec(stereo);
        try w.putMap(2);
        try w.putU32(0x41);
        try w.putString("sink");
        try w.putBool(false);
        try w.putRaw("U\x00\x00\x00\x00\x00\x00\x10\x00" ++ "fB\x01PN"); // a latency, a PCM format
    }
};
const stereo: wire.Spec = .{ .format = .s16le, .rate = 48000, .channels = 2 };
const test_cookie: [wire.cookie_len]u8 = @splat(5);

/// The handshake's answers: auth (tag 0) at `version`, the client's name (tag 1).
fn greets(fd: linux.fd_t, v: u32) !void {
    try says(fd, .reply, 0, U32s{ .v = &.{v} });
    try says(fd, .reply, 1, U32s{ .v = &.{0x1f1} });
}

/// Everything the client sent, read without waiting.
fn sentBy(fd: linux.fd_t, buf: []u8) []u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var pf = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&pf, 1, 0) == 0) break;
        const n = linux.read(fd, buf[len..].ptr, buf.len - len);
        if (n == 0 or linux.errno(n) != .SUCCESS) break;
        len += n;
    }
    return buf[0..len];
}

test "#1073: a stream: the handshake, its creation, the server's requests, writes of what it asked, underflows, a kill" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const sp = try pair();
    defer _ = linux.close(sp[1]);
    try greets(sp[1], 35);
    try says(sp[1], .reply, 2, Created{ .channel = 7 });
    try says(sp[1], .request, wire.no_tag, U32s{ .v = &.{ 7, 4096 } });
    try says(sp[1], .request, wire.no_tag, U32s{ .v = &.{ 99, 4096 } }); // another stream's: none of ours
    try says(sp[1], .started, wire.no_tag, U32s{ .v = &.{7} });
    var c = try handshake(sp[0], &test_cookie, "Tasks", "org.forinda.Tasks", now() + 2000);
    defer c.close();
    try testing.expectEqual(@as(u32, 35), c.version);
    const s = try c.create(.{ .spec = stereo, .name = "Focus" }, now() + 2000);
    try c.poll(0);
    try testing.expectEqual(@as(u64, 1024 + 4096), c.state(s).wanted);
    try testing.expect(c.state(s).started);
    var out: [8192]u8 = undefined;
    _ = sentBy(sp[1], &out); // the requests so far
    // More than asked: only what was asked goes, whole frames.
    const audio: [6000]u8 = @splat(1);
    try testing.expectEqual(@as(usize, 5120), try c.write(s, &audio, now() + 2000));
    try testing.expectEqual(@as(u64, 0), c.state(s).wanted);
    const got = sentBy(sp[1], &out);
    const h = std.mem.readInt(u32, got[0..4], .big);
    try testing.expectEqual(@as(u32, 5120), h);
    try testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, got[4..8], .big));
    try testing.expectEqual(@as(usize, wire.header_len + 5120), got.len);
    // An underflow and a kill: written no more.
    try says(sp[1], .underflow, wire.no_tag, U32s{ .v = &.{7} });
    try says(sp[1], .playback_stream_killed, wire.no_tag, U32s{ .v = &.{7} });
    try says(sp[1], .request, wire.no_tag, U32s{ .v = &.{ 7, 4096 } }); // late: the stream is gone
    try c.poll(0);
    try testing.expectEqual(@as(u32, 1), c.state(s).underflows);
    try testing.expect(c.state(s).killed);
    try testing.expectEqual(@as(usize, 0), try c.write(s, &audio, now() + 2000));
    try c.delete(s, now() + 2000);
    try testing.expectEqual(@as(?State, null), c.streams[@backingInt(s)]);
}

test "#1073: a drain is heard once its answer comes; cork, flush and volume go as packets" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const sp = try pair();
    defer _ = linux.close(sp[1]);
    try greets(sp[1], 35);
    try says(sp[1], .reply, 2, Created{ .channel = 3 });
    var c = try handshake(sp[0], &test_cookie, "Tasks", "", now() + 2000);
    defer c.close();
    const s = try c.create(.{ .spec = stereo, .name = "Chime" }, now() + 2000);
    try c.cork(s, true, now() + 2000);
    try c.flush(s, now() + 2000);
    try c.setVolume(s, wire.volume_norm / 2, now() + 2000);
    try c.drain(s, now() + 2000); // tag 6
    var out: [4096]u8 = undefined;
    const got = sentBy(sp[1], &out);
    try testing.expect(std.mem.indexOf(u8, got, "L\x00\x00\x00\x29L\x00\x00\x00\x03L\x00\x00\x00\x03" ++ "1") != null); // cork
    try testing.expect(std.mem.indexOf(u8, got, "L\x00\x00\x00\x25L\x00\x00\x00\x05L\x00\x00\x01\xf3v\x02\x00\x00\x80\x00") != null); // volume
    try testing.expect(!c.state(s).drained);
    try says(sp[1], .reply, 6, U32s{ .v = &.{} });
    try c.poll(0);
    try testing.expect(c.state(s).drained);
}

test "#1073: refused, too old, silent, hung up or garbled: an error, never a panic" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    {
        const sp = try pair();
        defer _ = linux.close(sp[1]);
        try says(sp[1], .@"error", 0, U32s{ .v = &.{wire.err_authkey} });
        try testing.expectError(error.AccessDenied, handshake(sp[0], &test_cookie, "a", "", now() + 2000));
        _ = linux.close(sp[0]);
    }
    {
        const sp = try pair();
        defer _ = linux.close(sp[1]);
        try greets(sp[1], 12);
        try testing.expectError(error.Disconnected, handshake(sp[0], &test_cookie, "a", "", now() + 2000));
        _ = linux.close(sp[0]);
    }
    {
        const sp = try pair();
        defer _ = linux.close(sp[1]);
        try testing.expectError(error.Timeout, handshake(sp[0], &test_cookie, "a", "", now() + 50));
        _ = linux.close(sp[0]);
    }
    {
        const sp = try pair();
        _ = linux.close(sp[1]);
        try testing.expectError(error.Disconnected, handshake(sp[0], &test_cookie, "a", "", now() + 2000));
        _ = linux.close(sp[0]);
    }
    {
        const sp = try pair();
        defer _ = linux.close(sp[1]);
        const junk = "\x00\x00\x00\x08\x00\x00\x00\x01" ++ @as([12]u8, @splat(0)); // audio on a channel, to us
        try testing.expectEqual(junk.len, linux.sendto(sp[1], junk, junk.len, 0, null, 0));
        try testing.expectError(error.Disconnected, handshake(sp[0], &test_cookie, "a", "", now() + 2000));
        _ = linux.close(sp[0]);
    }
    // A create the server refuses.
    {
        const sp = try pair();
        defer _ = linux.close(sp[1]);
        try greets(sp[1], 35);
        try says(sp[1], .@"error", 2, U32s{ .v = &.{3} });
        var c = try handshake(sp[0], &test_cookie, "a", "", now() + 2000);
        defer c.close();
        try testing.expectError(error.Refused, c.create(.{ .spec = stereo, .name = "x" }, now() + 2000));
    }
}

test "#1073: every prefix and byte flip of a server's whole conversation: an error or a stream, never a panic" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The conversation as bytes, recorded once.
    var transcript: [2048]u8 = undefined;
    const len = blk: {
        const sp = try pair();
        defer _ = linux.close(sp[0]);
        defer _ = linux.close(sp[1]);
        try greets(sp[0], 35);
        try says(sp[0], .reply, 2, Created{ .channel = 7 });
        try says(sp[0], .request, wire.no_tag, U32s{ .v = &.{ 7, 4096 } });
        break :blk sentBy(sp[1], &transcript).len;
    };
    for (0..len + 1) |cut_at| for ([_]?u8{ null, 0x01, 0xff }) |flip| {
        var bytes = transcript;
        if (flip) |x| if (cut_at < len) {
            bytes[cut_at] ^= x;
        };
        const n = if (flip == null) cut_at else len;
        const sp = try pair();
        if (n > 0) _ = linux.sendto(sp[1], &bytes, n, 0, null, 0);
        _ = linux.shutdown(sp[1], linux.SHUT.WR);
        defer _ = linux.close(sp[1]);
        var c = handshake(sp[0], &test_cookie, "a", "", now() + 2000) catch {
            _ = linux.close(sp[0]);
            continue;
        };
        defer c.close();
        const s = c.create(.{ .spec = stereo, .name = "x" }, now() + 2000) catch continue;
        c.poll(0) catch {};
        _ = c.state(s);
    };
}

test "#1073: where the server and the cookie are" {
    var b: [108]u8 = undefined;
    try testing.expectEqualStrings("/run/user/1000/pulse/native", socketPath(.{ .xdg_runtime_dir = "/run/user/1000" }, &b).?);
    try testing.expectEqualStrings("/r/native", socketPath(.{ .pulse_runtime_path = "/r", .xdg_runtime_dir = "/x" }, &b).?);
    try testing.expectEqualStrings("/s/sock", socketPath(.{ .pulse_server = "tcp:host unix:/s/sock", .xdg_runtime_dir = "/x" }, &b).?);
    try testing.expectEqual(@as(?[:0]const u8, null), socketPath(.{ .pulse_server = "tcp:host" }, &b));
    try testing.expectEqual(@as(?[:0]const u8, null), socketPath(.{ .xdg_runtime_dir = "relative" }, &b));
    try testing.expectEqual(@as(?[:0]const u8, null), socketPath(.{ .xdg_runtime_dir = "/" ++ @as([120]u8, @splat('a')) }, &b));
    var cb: [3][std.fs.max_path_bytes]u8 = undefined;
    const p = cookiePaths(.{ .pulse_cookie = "/c", .home = "/home/u" }, &cb);
    try testing.expectEqualStrings("/c", p[0].?);
    try testing.expectEqualStrings("/home/u/.config/pulse/cookie", p[1].?);
    try testing.expectEqualStrings("/home/u/.pulse-cookie", p[2].?);
    const q = cookiePaths(.{ .xdg_config_home = "/cfg", .home = "/h" }, &cb);
    try testing.expectEqual(@as(?[:0]const u8, null), q[0]);
    try testing.expectEqualStrings("/cfg/pulse/cookie", q[1].?);
}

test "live: the desktop's sound server takes a stream, silent (ZUI_AUDIO_LIVE=1)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (testing.environ.getPosix("ZUI_AUDIO_LIVE") == null) return error.SkipZigTest;
    const env: Env = .{
        .pulse_server = testing.environ.getPosix("PULSE_SERVER"),
        .xdg_runtime_dir = testing.environ.getPosix("XDG_RUNTIME_DIR"),
        .pulse_cookie = testing.environ.getPosix("PULSE_COOKIE"),
        .xdg_config_home = testing.environ.getPosix("XDG_CONFIG_HOME"),
        .home = testing.environ.getPosix("HOME"),
    };
    var c = try open(testing.allocator, env, "zui test", "org.forinda.ZuiTest");
    defer c.close();
    try testing.expect(c.version >= wire.min_version);
    // Corked: it never asks for data, so nothing plays.
    const s = try c.create(.{ .spec = stereo, .name = "zui live test (silent)", .corked = true }, now() + 2000);
    try testing.expect(c.state(s).target > 0);
    try c.setVolume(s, wire.volume_norm / 2, now() + 2000);
    try c.poll(50);
    try c.delete(s, now() + 2000);
}

test "#1073 review: a write that times out partway through a frame ends the connection; nothing more is sent" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const sp = try pair();
    defer _ = linux.close(sp[1]);
    try greets(sp[1], 35);
    try says(sp[1], .reply, 2, Created{ .channel = 7 });
    try says(sp[1], .request, wire.no_tag, U32s{ .v = &.{ 7, 64 * 1024 * 1024 } });
    var c = try handshake(sp[0], &test_cookie, "a", "", now() + 2000);
    defer c.close();
    const s = try c.create(.{ .spec = stereo, .name = "x" }, now() + 2000);
    try c.poll(0);
    // The server reads nothing: the socket fills partway through some frame, and the deadline passes.
    const audio = try testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer testing.allocator.free(audio);
    @memset(audio, 0);
    try testing.expectError(error.Disconnected, c.write(s, audio, now() + 100));
    // From then on nothing goes, so no frame starts in the middle of another.
    try testing.expectError(error.Disconnected, c.cork(s, true, now() + 100));
    try testing.expectError(error.Disconnected, c.poll(0));
}

test "#1074 review: a server that never stops sending: poll takes at most a budget a call, a reply wait keeps its deadline" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const sp = try pair();
    defer _ = linux.close(sp[1]);
    try greets(sp[1], 35);
    try says(sp[1], .reply, 2, Created{ .channel = 7 });
    var c = try handshake(sp[0], &test_cookie, "Tasks", "", now() + 2000);
    defer c.close();
    const s = try c.create(.{ .spec = stereo, .name = "Focus" }, now() + 2000);
    for (0..max_take + 8) |_| try says(sp[1], .underflow, wire.no_tag, U32s{ .v = &.{7} });
    try c.poll(0);
    try testing.expectEqual(@as(u32, max_take), c.state(s).underflows);
    try c.poll(0);
    try testing.expectEqual(@as(u32, max_take + 8), c.state(s).underflows);
    // A wait whose time is up stops between packets, the reply still behind them.
    for (0..8) |_| try says(sp[1], .underflow, wire.no_tag, U32s{ .v = &.{7} });
    try says(sp[1], .reply, 9, U32s{ .v = &.{} });
    try testing.expectError(error.Timeout, c.awaitReply(9, now() - 1));
}

test "#1074 review: a server whose backlog stays full: connecting gives up at its deadline" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [108]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache/tmp/{s}/s", .{tmp.sub_path}, 0);
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const l: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(l);
    try testing.expectEqual(0, linux.bind(l, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)));
    try testing.expectEqual(0, linux.listen(l, 0));
    // Fill the backlog: nobody accepts.
    var held: [8]linux.fd_t = undefined;
    var n: usize = 0;
    while (n < held.len) {
        const fd: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0));
        if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) {
            _ = linux.close(fd);
            break;
        }
        held[n] = fd;
        n += 1;
    }
    defer for (held[0..n]) |fd| {
        _ = linux.close(fd);
    };
    const start = now();
    try testing.expectError(error.Timeout, connectUnix(path, start + 50));
    try testing.expect(now() - start < 1000);
}
