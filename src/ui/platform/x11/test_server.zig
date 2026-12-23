// SPDX-License-Identifier: MIT

//! Test-only: a fake X server on a socket pair, run on a thread of its
//! own, as the Wayland tests' fake compositor. It reads the setup
//! request (X protocol § "Connection Setup") and answers it as told
//! (`Options.setup`), then reads requests, numbering them as a server
//! does, logs each (`Request`), and answers what a window's startup
//! waits for: InternAtom, QueryExtension, MIT-SHM's QueryVersion
//! (https://www.x.org/releases/X11R7.7/doc/xextproto/shm.html), and
//! ShmAttachFd/ShmPutImage with an error or a completion event as told;
//! XKEYBOARD (UseExtension, PerClientFlags, GetControls, GetMap: the
//! "us,ru" keymap of `xkb.testMap`), XInputExtension (XIQueryVersion,
//! XIQueryDevice: `xinput.testDevices`) and RENDER (QueryVersion,
//! QueryPictFormats), each offered or not as told.
//! The test sends events with `send` and looks at what came with
//! `count`, `last` and `waitFor`.
//!
//! Linux only.

const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const wire = @import("wire.zig");
const xkb = @import("xkb.zig");
const xinput = @import("xinput.zig");
const cursor = @import("cursor.zig");
const randr = @import("randr.zig");

/// MIT-SHM's numbers here.
pub const shm_major = 130;
pub const shm_first_event = 65;
pub const shm_first_error = 128;
/// XKEYBOARD's, XInputExtension's and RENDER's.
pub const xkb_major = 135;
pub const xkb_first_event = 85;
pub const xi_major = 131;
pub const render_major = 139;
pub const render_first_error = 142;
/// RANDR's.
pub const randr_major = 140;
pub const randr_first_event = 89;

/// How the fake answers.
pub const Options = struct {
    setup: enum { ok, refuse, silent, hang_up } = .ok,
    test_setup: wire.TestSetup = .{},
    /// MIT-SHM offered, at this minor version.
    shm: bool = true,
    shm_minor: u16 = 2,
    /// ShmAttachFd answered with BadAccess (as across machines).
    attach_fails: bool = false,
    /// InternAtom answers 0 (a server that's broken).
    atom_zero: bool = false,
    /// Hangs up at the first InternAtom.
    hang_up_at_intern: bool = false,
    /// QueryExtension or MIT-SHM's QueryVersion answered with an error.
    shm_query_fails: enum { none, extension, version } = .none,
    /// MIT-SHM's major opcode and first event as announced (the real
    /// ones stay `shm_major` and `shm_first_event`).
    shm_announced: [2]u8 = .{ shm_major, shm_first_event },
    /// ShmPutImage never answered with its completion.
    no_completion: bool = false,
    /// XKEYBOARD offered; PerClientFlags granting detectable autorepeat;
    /// the repeat delay and interval GetControls says (ms).
    xkb: bool = true,
    detectable: bool = true,
    repeat_delay: u16 = 400,
    repeat_interval: u16 = 40,
    /// GetMaps from this one (counted from 0) answered with a reply that
    /// lies about its types.
    maps_broken_from: usize = std.math.maxInt(usize),
    /// The first GetMaps answered with an error.
    maps_refused: usize = 0,
    /// XInputExtension offered, at 2.`xi_minor`.
    xi: bool = true,
    xi_minor: u16 = 2,
    /// RENDER offered, at 0.`render_minor`, with ARGB32 or not; its
    /// CreateCursor answered with an error.
    render: bool = true,
    render_minor: u32 = 11,
    argb: bool = true,
    cursor_fails: bool = false,
    /// XKEYBOARD's UseExtension answers supported, and the first event
    /// QueryExtension announces for it.
    xkb_supported: bool = true,
    xkb_event: u8 = xkb_first_event,
    /// XIQueryVersion answered with an error, or at this major version.
    xi_refused: bool = false,
    xi_version: u16 = 2,
    /// RENDER's QueryVersion answered with an error.
    render_refused: bool = false,
    /// CreatePixmap of depth 32 answered with BadValue.
    pixmap_fails: bool = false,
    /// GetMap, XIQueryDevice and QueryPictFormats never answered.
    unanswered: bool = false,
    /// An EWMH window manager: the root's _NET_SUPPORTING_WM_CHECK set.
    wm: bool = false,
    /// The root's _NET_SUPPORTED: these atoms (those the client
    /// interned), with `wm`.
    supported: []const []const u8 = &.{},
    /// Hostile: _NET_SUPPORTED answered with this many atoms (`supported`
    /// first, then made-up ones), whatever the request's length asked.
    supported_overlong: usize = 0,
    /// Hostile: GetProperty answers with the value whatever type was
    /// asked for.
    ignore_type: bool = false,
    /// The root's RESOURCE_MANAGER (none when empty).
    resources: []const u8 = "",
    /// RANDR offered, at 1.`randr_minor`; GetScreenResourcesCurrent's
    /// CRTCs, the mode each shows (0: off) and the modes (id, dot clock,
    /// h total, v total, flags); GetCrtcInfo answered with an error.
    randr: bool = true,
    randr_minor: u32 = 6,
    crtcs: []const u32 = &.{0x41},
    crtc_modes: []const u32 = &.{0x50},
    modes: []const [5]u32 = &.{.{ 0x50, 148_500_000, 2200, 1125, 0 }},
    crtc_fails: bool = false,
};

/// A property the test set on a window (`setProperty`).
pub const Prop = struct {
    pub const max = 4096;
    window: u32 = 0,
    atom: u32 = 0,
    type: u32 = 0,
    format: u8 = 0,
    len: usize = 0,
    data: [max]u8 = undefined,
};

/// A request as it came (its first `Request.kept` bytes).
pub const Request = struct {
    pub const kept = 160;
    opcode: u8,
    /// The data byte: an extension's minor opcode.
    data: u8,
    seq: u64,
    len: usize,
    bytes: [kept]u8,

    /// A CARD32 at `at` (within `kept`).
    pub fn card32(r: *const Request, at: usize) u32 {
        return std.mem.readInt(u32, r.bytes[at..][0..4], .little);
    }
    pub fn card16(r: *const Request, at: usize) u16 {
        return std.mem.readInt(u16, r.bytes[at..][0..2], .little);
    }
    pub fn body(r: *const Request) []const u8 {
        return r.bytes[0..@min(r.len, kept)];
    }
};

pub const Fake = struct {
    opts: Options,
    client: linux.fd_t,
    server: linux.fd_t,
    thread: std.Thread,
    lock: std.atomic.Value(bool) = .init(false),
    setup_done: bool = false,
    cookie_buf: [wire.max_auth]u8 = undefined,
    cookie_len: usize = 0,
    log: [1024]Request = undefined,
    log_len: usize = 0,
    seq: u64 = 0,
    atom_names: [64][32]u8 = undefined,
    atom_lens: [64]usize = @splat(0),
    atoms: usize = 0,
    /// The fd the last ShmAttachFd brought (closed by `stop`).
    shm_fd: linux.fd_t = -1,
    seg_ok: bool = false,
    fds: [8]linux.fd_t = undefined,
    fds_len: usize = 0,
    /// Every fd that came.
    fds_total: usize = 0,
    /// The thread reads nothing while set (`pause`).
    paused: std.atomic.Value(bool) = .init(false),
    /// The client's connection, flushed while `waitCount` and `waitSeq`
    /// wait (on the test's thread): its requests go out as they would
    /// in `Window.wait`.
    flusher: ?*@import("Connection.zig") = null,
    /// `startAt`'s listener, closed once it accepted.
    listener: linux.fd_t = -1,
    /// GetMaps answered so far.
    maps: usize = 0,
    /// Properties set by the test, answered by GetProperty.
    props: [16]Prop = @splat(.{}),

    pub fn start(opts: Options) !*Fake {
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
        const f = try testing.allocator.create(Fake);
        f.* = .{ .opts = opts, .client = sp[0], .server = sp[1], .thread = undefined };
        f.thread = try std.Thread.spawn(.{}, run, .{f});
        return f;
    }

    /// A server listening at `dir`/X`number` (a socket file), taking one
    /// client: for `openFromEnv`.
    pub fn startAt(opts: Options, dir: []const u8, number: u32) !*Fake {
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
        _ = try std.fmt.bufPrint(&addr.path, "{s}/X{d}", .{ dir, number });
        const l: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        try testing.expectEqual(.SUCCESS, linux.errno(linux.bind(l, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))));
        try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(l, 1)));
        const f = try testing.allocator.create(Fake);
        f.* = .{ .opts = opts, .client = -1, .server = -1, .thread = undefined, .listener = l };
        f.thread = try std.Thread.spawn(.{}, runAccepting, .{f});
        return f;
    }

    fn runAccepting(f: *Fake) void {
        const rc = linux.accept4(f.listener, null, null, linux.SOCK.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return;
        f.acquire();
        f.server = @intCast(rc);
        f.release();
        f.run();
    }

    /// Stops or starts reading what the client sends.
    pub fn pause(f: *Fake, on: bool) void {
        f.paused.store(on, .release);
    }

    /// How many fds came with requests.
    pub fn fdsReceived(f: *Fake) usize {
        f.acquire();
        defer f.release();
        return f.fds_total;
    }

    /// The client's end, for `Connection.open` (which takes it).
    pub fn takeClient(f: *Fake) linux.fd_t {
        defer f.client = -1;
        return f.client;
    }

    /// Stops the thread (it may still be reading) and frees it all.
    pub fn stop(f: *Fake) void {
        f.pause(false);
        if (f.listener >= 0) _ = linux.shutdown(f.listener, linux.SHUT.RDWR);
        f.acquire();
        const server = f.server;
        f.release();
        if (server >= 0) _ = linux.shutdown(server, linux.SHUT.RDWR);
        f.thread.join();
        if (f.server >= 0) _ = linux.close(f.server);
        if (f.listener >= 0) _ = linux.close(f.listener);
        if (f.client >= 0) _ = linux.close(f.client);
        if (f.shm_fd >= 0) _ = linux.close(f.shm_fd);
        for (f.fds[0..f.fds_len]) |fd| _ = linux.close(fd);
        testing.allocator.destroy(f);
    }

    pub fn acquire(f: *Fake) void {
        while (f.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    pub fn release(f: *Fake) void {
        f.lock.store(false, .release);
    }

    /// Sends bytes to the client (events, replies, garbage).
    pub fn send(f: *Fake, bytes: []const u8) void {
        f.acquire();
        defer f.release();
        f.write(bytes);
    }

    fn write(f: *Fake, bytes: []const u8) void {
        var done: usize = 0;
        while (done < bytes.len) {
            const rc = linux.sendto(f.server, bytes[done..].ptr, bytes.len - done, linux.MSG.NOSIGNAL, null, 0);
            if (linux.errno(rc) != .SUCCESS) return;
            done += rc;
        }
    }

    /// Sets property `atom` of `window` to `data` (`format`-bit items of
    /// `type`), as another client would; `notify`: a PropertyNotify
    /// follows, as the server sends.
    pub fn setProperty(f: *Fake, window: u32, name: u32, @"type": u32, format: u8, data: []const u8, notify: bool) void {
        f.acquire();
        defer f.release();
        const slot = for (&f.props) |*q| {
            if (q.atom == 0 or (q.window == window and q.atom == name)) break q;
        } else unreachable;
        slot.* = .{ .window = window, .atom = name, .type = @"type", .format = format, .len = data.len };
        @memcpy(slot.data[0..data.len], data);
        if (notify) f.write(&propertyNotify(window, name, false));
    }

    /// Hangs up on the client.
    pub fn hangUp(f: *Fake) void {
        _ = linux.shutdown(f.server, linux.SHUT.RDWR);
    }

    /// Waits until the setup is answered.
    pub fn waitSetup(f: *Fake) !void {
        try f.waitFor(struct {
            fn ok(g: *Fake) bool {
                return g.setup_done;
            }
        }.ok);
    }

    /// The cookie the setup request brought.
    pub fn cookie(f: *Fake) []const u8 {
        return f.cookie_buf[0..f.cookie_len];
    }

    /// Waits (5 s at most) until `cond` holds, under the lock.
    pub fn waitFor(f: *Fake, comptime cond: fn (*Fake) bool) !void {
        for (0..5000) |_| {
            f.acquire();
            const ok = cond(f);
            f.release();
            if (ok) return;
            std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        return error.Timeout;
    }

    /// Waits until at least `n` requests with `opcode` (and, for an
    /// extension, `minor`) came.
    pub fn waitCount(f: *Fake, opcode: u8, minor: ?u8, n: usize) !void {
        for (0..5000) |_| {
            if (f.flusher) |c| c.flush() catch {};
            if (f.count(opcode, minor) >= n) return;
            std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        return error.Timeout;
    }

    /// Waits until the server has read request `seq` (and those before).
    pub fn waitSeq(f: *Fake, seq: u64) !void {
        for (0..5000) |_| {
            if (f.flusher) |c| c.flush() catch {};
            f.acquire();
            const done = f.seq >= seq;
            f.release();
            if (done) return;
            std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        return error.Timeout;
    }

    /// How many requests with `opcode` (and `minor`) came.
    pub fn count(f: *Fake, opcode: u8, minor: ?u8) usize {
        f.acquire();
        defer f.release();
        var n: usize = 0;
        for (f.log[0..f.log_len]) |r| {
            if (r.opcode == opcode and (minor == null or r.data == minor.?)) n += 1;
        }
        return n;
    }

    /// The `i`th request with `opcode` (and `minor`), from the last when
    /// `i` is negative.
    pub fn nth(f: *Fake, opcode: u8, minor: ?u8, i: isize) ?Request {
        f.acquire();
        defer f.release();
        var found: [1024]usize = undefined;
        var n: usize = 0;
        for (f.log[0..f.log_len], 0..) |r, k| if (r.opcode == opcode and (minor == null or r.data == minor.?)) {
            found[n] = k;
            n += 1;
        };
        const at: isize = if (i < 0) @as(isize, @intCast(n)) + i else i;
        if (at < 0 or at >= n) return null;
        return f.log[found[@intCast(at)]];
    }

    /// Every request so far, in order (a copy).
    pub fn requests(f: *Fake, out: []Request) []Request {
        f.acquire();
        defer f.release();
        const n = @min(out.len, f.log_len);
        @memcpy(out[0..n], f.log[0..n]);
        return out[0..n];
    }

    /// The name of atom `a` as interned here.
    pub fn atomName(f: *Fake, a: u32) []const u8 {
        f.acquire();
        defer f.release();
        if (a < 0x100 or a - 0x100 >= f.atoms) return "?";
        const i = a - 0x100;
        return f.atom_names[i][0..f.atom_lens[i]];
    }

    /// The atom interned for `name`, 0 when none was.
    pub fn atom(f: *Fake, name: []const u8) u32 {
        f.acquire();
        defer f.release();
        for (0..f.atoms) |i| if (std.mem.eql(u8, f.atom_names[i][0..f.atom_lens[i]], name)) return @intCast(0x100 + i);
        return 0;
    }

    fn run(f: *Fake) void {
        f.serve() catch {};
    }

    /// Bytes read and not yet taken.
    const In = struct {
        buf: [1 << 20]u8 = undefined,
        len: usize = 0,
    };

    fn serve(f: *Fake) !void {
        const in = try std.heap.page_allocator.create(In);
        defer std.heap.page_allocator.destroy(in);
        in.* = .{};
        // The setup request.
        while (in.len < 12) try f.read(in);
        const n_name = std.mem.readInt(u16, in.buf[6..8], .little);
        const n_data = std.mem.readInt(u16, in.buf[8..10], .little);
        const setup_len = 12 + wire.pad4(n_name) + wire.pad4(n_data);
        while (in.len < setup_len) try f.read(in);
        f.acquire();
        f.cookie_len = n_data;
        @memcpy(f.cookie_buf[0..n_data], in.buf[12 + wire.pad4(n_name) ..][0..n_data]);
        f.release();
        take(in, setup_len);
        switch (f.opts.setup) {
            .silent => while (true) try f.read(in),
            .hang_up => return f.hangUp(),
            .refuse => {
                f.send(&(.{ 0, 11, 11, 0, 0, 0, 3, 0 } ++ "No protocol".* ++ .{0}));
                return;
            },
            .ok => {
                var buf: [1024]u8 = undefined;
                f.send(wire.testSetup(&buf, f.opts.test_setup));
            },
        }
        f.acquire();
        f.setup_done = true;
        f.release();
        while (true) {
            while (in.len < 4 or in.len < reqLen(in)) try f.read(in);
            const len = reqLen(in);
            if (len == 0) return; // BIG-REQUESTS: zui never sends them
            f.handle(in.buf[0..len]);
            take(in, len);
        }
    }

    fn reqLen(in: *const In) usize {
        return @as(usize, std.mem.readInt(u16, in.buf[2..4], .little)) * 4;
    }

    fn take(in: *In, n: usize) void {
        std.mem.copyForwards(u8, in.buf[0 .. in.len - n], in.buf[n..in.len]);
        in.len -= n;
    }

    fn read(f: *Fake, in: *In) !void {
        if (in.len == in.buf.len) return error.TestBufferFull;
        while (f.paused.load(.acquire)) std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        var control: [64]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var iov = [_]std.posix.iovec{.{ .base = in.buf[in.len..].ptr, .len = in.buf.len - in.len }};
        var hdr: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const rc = linux.recvmsg(f.server, &hdr, linux.MSG.CMSG_CLOEXEC);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return error.Disconnected;
        in.len += rc;
        if (hdr.controllen >= @sizeOf(linux.cmsghdr)) {
            const cmsg: *const linux.cmsghdr = @ptrCast(&control);
            if (cmsg.type == linux.SCM.RIGHTS) {
                const head = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align);
                const n = (cmsg.len - head) / 4;
                const data: [*]align(1) const linux.fd_t = @ptrCast(&control[head]);
                f.acquire();
                defer f.release();
                f.fds_total += n;
                for (data[0..n]) |fd| if (f.fds_len < f.fds.len) {
                    f.fds[f.fds_len] = fd;
                    f.fds_len += 1;
                } else {
                    _ = linux.close(fd);
                };
            }
        }
    }

    fn handle(f: *Fake, req: []const u8) void {
        f.acquire();
        defer f.release();
        f.seq += 1;
        if (f.log_len < f.log.len) {
            var r: Request = .{ .opcode = req[0], .data = req[1], .seq = f.seq, .len = req.len, .bytes = undefined };
            const n = @min(req.len, Request.kept);
            @memcpy(r.bytes[0..n], req[0..n]);
            f.log[f.log_len] = r;
            f.log_len += 1;
        }
        const seq16: u16 = @truncate(f.seq);
        var out: [32]u8 = @splat(0);
        out[0] = 1;
        std.mem.writeInt(u16, out[2..4], seq16, .little);
        switch (req[0]) {
            16 => { // InternAtom
                if (f.opts.hang_up_at_intern) return f.hangUp();
                const n = std.mem.readInt(u16, req[4..6], .little);
                const i = f.atoms;
                f.atoms += 1;
                @memcpy(f.atom_names[i][0..n], req[8..][0..n]);
                f.atom_lens[i] = n;
                std.mem.writeInt(u32, out[8..12], if (f.opts.atom_zero) 0 else @intCast(0x100 + i), .little);
                f.write(&out);
            },
            20 => f.getProperty(req, seq16), // GetProperty
            53 => if (f.opts.pixmap_fails and req[1] == 32) { // CreatePixmap
                var e: [32]u8 = @splat(0);
                e[1] = 2; // BadValue
                std.mem.writeInt(u16, e[2..4], seq16, .little);
                e[10] = 53;
                f.write(&e);
            },
            98 => { // QueryExtension
                const n = std.mem.readInt(u16, req[4..6], .little);
                const name = req[8..][0..n];
                const ours = f.opts.shm and std.mem.eql(u8, name, "MIT-SHM");
                if (ours and f.opts.shm_query_fails == .extension) return f.writeError(2, seq16, 0);
                out[8] = @intFromBool(ours);
                if (ours) out[9..12].* = .{ f.opts.shm_announced[0], f.opts.shm_announced[1], shm_first_error };
                for ([_]struct { []const u8, bool, [3]u8 }{
                    .{ "XKEYBOARD", f.opts.xkb, .{ xkb_major, f.opts.xkb_event, 137 } },
                    .{ "XInputExtension", f.opts.xi, .{ xi_major, 66, 129 } },
                    .{ "RENDER", f.opts.render, .{ render_major, 0, render_first_error } },
                    .{ "RANDR", f.opts.randr, .{ randr_major, randr_first_event, 147 } },
                }) |e| if (e[1] and std.mem.eql(u8, name, e[0])) {
                    out[8] = 1;
                    out[9..12].* = e[2];
                };
                f.write(&out);
            },
            xkb_major => switch (req[1]) {
                xkb.op.use_extension => {
                    out[1] = @intFromBool(f.opts.xkb_supported);
                    std.mem.writeInt(u16, out[8..10], 1, .little);
                    f.write(&out);
                },
                xkb.op.per_client_flags => {
                    out[8] = 1; // supported
                    out[12] = @intFromBool(f.opts.detectable);
                    f.write(&out);
                },
                xkb.op.get_controls => {
                    var b: [92]u8 = undefined;
                    f.write(xkb.testControls(&b, seq16, f.opts.repeat_delay, f.opts.repeat_interval, &.{ xkb.test_keys.shift, xkb.test_keys.control }));
                },
                xkb.op.get_map => {
                    if (f.opts.unanswered) return;
                    if (f.maps < f.opts.maps_refused) {
                        f.maps += 1;
                        var e: [32]u8 = @splat(0);
                        e[1] = 17; // BadImplementation
                        std.mem.writeInt(u16, e[2..4], seq16, .little);
                        std.mem.writeInt(u16, e[8..10], xkb.op.get_map, .little);
                        e[10] = xkb_major;
                        return f.write(&e);
                    }
                    var b: [4096]u8 = undefined;
                    const map = xkb.testMap(&b, seq16);
                    if (f.maps >= f.opts.maps_broken_from) b[15] = 3; // nTypes under totalTypes
                    f.maps += 1;
                    f.write(map);
                },
                else => {},
            },
            xi_major => switch (req[1]) {
                xinput.op.query_version => {
                    if (f.opts.xi_refused) return f.extError(seq16, xi_major, xinput.op.query_version);
                    std.mem.writeInt(u16, out[8..10], f.opts.xi_version, .little);
                    std.mem.writeInt(u16, out[10..12], f.opts.xi_minor, .little);
                    f.write(&out);
                },
                xinput.op.query_device => {
                    if (f.opts.unanswered) return;
                    var b: [1024]u8 = undefined;
                    f.write(xinput.testDevices(&b, seq16));
                },
                else => {},
            },
            render_major => switch (req[1]) {
                cursor.op.query_version => {
                    if (f.opts.render_refused) return f.extError(seq16, render_major, cursor.op.query_version);
                    std.mem.writeInt(u32, out[12..16], f.opts.render_minor, .little);
                    f.write(&out);
                },
                cursor.op.query_pict_formats => {
                    if (f.opts.unanswered) return;
                    var b: [256]u8 = undefined;
                    f.write(cursor.testFormats(&b, seq16, f.opts.argb));
                },
                cursor.op.create_cursor => if (f.opts.cursor_fails) {
                    var e: [32]u8 = @splat(0);
                    e[1] = render_first_error + 1; // BadPicture
                    std.mem.writeInt(u16, e[2..4], seq16, .little);
                    std.mem.writeInt(u16, e[8..10], cursor.op.create_cursor, .little);
                    e[10] = render_major;
                    f.write(&e);
                },
                else => {},
            },
            randr_major => switch (req[1]) {
                randr.op.query_version => {
                    std.mem.writeInt(u32, out[8..12], 1, .little);
                    std.mem.writeInt(u32, out[12..16], f.opts.randr_minor, .little);
                    f.write(&out);
                },
                randr.op.get_screen_resources_current => {
                    var b: [16384]u8 = undefined;
                    f.write(randr.testResources(&b, seq16, f.opts.crtcs, f.opts.modes));
                },
                randr.op.get_crtc_info => {
                    if (f.opts.crtc_fails) return f.extError(seq16, randr_major, randr.op.get_crtc_info);
                    const crtc = std.mem.readInt(u32, req[4..8], .little);
                    var mode: u32 = 0;
                    for (f.opts.crtcs, 0..) |c, i| if (c == crtc and i < f.opts.crtc_modes.len) {
                        mode = f.opts.crtc_modes[i];
                    };
                    var b: [32]u8 = undefined;
                    f.write(randr.testCrtc(&b, seq16, mode));
                },
                else => {},
            },
            shm_major => switch (req[1]) {
                0 => { // QueryVersion
                    if (f.opts.shm_query_fails == .version) return f.writeError(1, seq16, 0);
                    std.mem.writeInt(u16, out[8..10], 1, .little);
                    std.mem.writeInt(u16, out[10..12], f.opts.shm_minor, .little);
                    f.write(&out);
                },
                6 => { // AttachFd
                    if (f.fds_len > 0) {
                        if (f.shm_fd >= 0) _ = linux.close(f.shm_fd);
                        f.shm_fd = f.fds[0];
                        std.mem.copyForwards(linux.fd_t, f.fds[0 .. f.fds_len - 1], f.fds[1..f.fds_len]);
                        f.fds_len -= 1;
                    }
                    f.seg_ok = !f.opts.attach_fails;
                    if (f.opts.attach_fails) f.writeError(10, seq16, 6);
                },
                3 => { // PutImage
                    if (!f.seg_ok) {
                        f.writeError(shm_first_error, seq16, 3);
                    } else if (req[30] != 0 and !f.opts.no_completion) { // send-event
                        var ev: [32]u8 = @splat(0);
                        ev[0] = shm_first_event;
                        std.mem.writeInt(u16, ev[2..4], seq16, .little);
                        @memcpy(ev[4..8], req[4..8]); // drawable
                        std.mem.writeInt(u16, ev[8..10], 3, .little);
                        ev[10] = shm_major;
                        @memcpy(ev[12..16], req[32..36]); // shmseg
                        @memcpy(ev[16..20], req[36..40]); // offset
                        f.write(&ev);
                    }
                },
                else => {},
            },
            else => {},
        }
    }

    /// GetProperty: the root's _NET_SUPPORTING_WM_CHECK (with `wm`),
    /// _NET_SUPPORTED and RESOURCE_MANAGER, then what the test set.
    fn getProperty(f: *Fake, req: []const u8, seq16: u16) void {
        const window = std.mem.readInt(u32, req[4..8], .little);
        const which = std.mem.readInt(u32, req[8..12], .little);
        const want_type = std.mem.readInt(u32, req[12..16], .little);
        const units = std.mem.readInt(u32, req[20..24], .little);
        var value: []const u8 = "";
        var @"type": u32 = 0;
        var format: u8 = 0;
        var atoms: [2048]u32 = undefined;
        if (f.isAtom(which, "_NET_SUPPORTING_WM_CHECK") and f.opts.wm) {
            atoms[0] = 0x999;
            value = std.mem.sliceAsBytes(atoms[0..1]);
            @"type" = 33;
            format = 32;
        } else if (f.isAtom(which, "_NET_SUPPORTED") and f.opts.wm and f.opts.supported.len > 0) {
            var n: usize = 0;
            for (f.opts.supported) |name| for (0..f.atoms) |i| if (std.mem.eql(u8, f.atom_names[i][0..f.atom_lens[i]], name)) {
                atoms[n] = @intCast(0x100 + i);
                n += 1;
            };
            while (n < f.opts.supported_overlong) : (n += 1) atoms[n] = @intCast(0xf00000 + n);
            value = std.mem.sliceAsBytes(atoms[0..n]);
            @"type" = 4;
            format = 32;
        } else if (which == 23 and f.opts.resources.len > 0) {
            value = f.opts.resources;
            @"type" = 31;
            format = 8;
        }
        for (&f.props) |*q| if (q.atom == which and q.window == window) {
            value = q.data[0..q.len];
            @"type" = q.type;
            format = q.format;
        };
        var head: [32]u8 = @splat(0);
        head[0] = 1;
        std.mem.writeInt(u16, head[2..4], seq16, .little);
        if (format == 0) return f.write(&head);
        head[1] = format;
        std.mem.writeInt(u32, head[8..12], @"type", .little);
        if (want_type != 0 and want_type != @"type" and !f.opts.ignore_type) {
            std.mem.writeInt(u32, head[12..16], @intCast(value.len), .little);
            return f.write(&head);
        }
        // A hostile server answers with more than it was asked for.
        const n = if (f.opts.supported_overlong > 0 and f.isAtom(which, "_NET_SUPPORTED")) value.len else @min(value.len, @as(usize, units) * 4);
        std.mem.writeInt(u32, head[4..8], @intCast(wire.pad4(n) / 4), .little);
        std.mem.writeInt(u32, head[12..16], @intCast(value.len - n), .little);
        std.mem.writeInt(u32, head[16..20], @intCast(n / (format / 8)), .little);
        f.write(&head);
        f.write(value[0..n]);
        f.write((&[_]u8{ 0, 0, 0 })[0 .. wire.pad4(n) - n]);
    }

    fn isAtom(f: *Fake, a: u32, name: []const u8) bool {
        return a >= 0x100 and a - 0x100 < f.atoms and std.mem.eql(u8, f.atom_names[a - 0x100][0..f.atom_lens[a - 0x100]], name);
    }

    /// BadImplementation for an extension's request.
    fn extError(f: *Fake, seq16: u16, major: u8, minor: u16) void {
        var e: [32]u8 = @splat(0);
        e[1] = 17;
        std.mem.writeInt(u16, e[2..4], seq16, .little);
        std.mem.writeInt(u16, e[8..10], minor, .little);
        e[10] = major;
        f.write(&e);
    }

    fn writeError(f: *Fake, code: u8, seq16: u16, minor: u16) void {
        var e: [32]u8 = @splat(0);
        e[1] = code;
        std.mem.writeInt(u16, e[2..4], seq16, .little);
        std.mem.writeInt(u16, e[8..10], minor, .little);
        e[10] = shm_major;
        f.write(&e);
    }
};

/// A PropertyNotify of `atom` on `window` (test-only), NewValue or
/// Deleted.
pub fn propertyNotify(window: u32, atom: u32, deleted: bool) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = 28;
    std.mem.writeInt(u32, b[4..8], window, .little);
    std.mem.writeInt(u32, b[8..12], atom, .little);
    b[16] = @intFromBool(deleted);
    return b;
}
