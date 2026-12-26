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
//! #792: selections as a server keeps them (ICCCM § 2): owners
//! (SetSelectionOwner, GetSelectionOwner; `Options.steal_selection`),
//! ConvertSelection with no owner a SelectionNotify of None, to the
//! client's own window a SelectionRequest, to the test's (`setOwner`)
//! only logged; properties the client writes on other clients' windows
//! kept (ChangeProperty Replace and Append, DeleteProperty), GetProperty
//! with an offset and delete; windows gone (`goneWindow`) answering
//! BadWindow; `selectionRequest`, `selectionNotify`, `selectionClear`;
//! #932: a clipboard manager answering SAVE_TARGETS (`save_answer`).
//! #793: a compositing manager or none (_NET_WM_CM_S<n>'s owner, `compositor_screen`),
//! TranslateCoordinates as told (`origin`, `origin_reply`), the grabs
//! (XIGrabDevice, GrabPointer, GrabKeyboard) answered with
//! `grab_status` (the first `grab_refusals` refused), each CRTC's place (`crtc_rects`).
//! #794: InternAtom's only-if-exists (None for a name nobody interned).
//! #936: XFIXES (QueryVersion, SelectSelectionInput) and its
//! SelectionNotify of the compositing manager's selection
//! (`setCompositor`, `xfixesNotify`); XIQueryDevice without a master
//! pointer (`no_master_pointer`); XFIXES' version refused or as told
//! (`xfixes_refused`, `xfixes_version`); a DestroyWindow of the window
//! the pointer is in (`pointerIn`) answered as a server does.
//! #939: each CRTC's output and its millimetres (`output_mm`, GetCrtcInfo
//! listing output crtc + 0x100, GetOutputInfo answering), each mode's
//! size (`mode_sizes`), GetOutputInfo refused or never answered;
//! QueryPointer (`pointer`); TranslateCoordinates per window
//! (`window_origins`). #958: outputs' names (`output_names`),
//! GetOutputPrimary (`primary_output`, `primary_fails`).
//! The test sends events with `send` and looks at what came with
//! `count`, `last` and `waitFor`.
//! #933: TranslateCoordinates from the root through a stack of windows
//! (`setStack`): a drag out's look for its target.
//! #928: one listening on TCP (`startTcp`, `tcpListener`, `localPort`).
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
const Connection = @import("Connection.zig");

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
/// #936: XFIXES'.
pub const xfixes_major = 141;
pub const xfixes_first_event = 95;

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
    /// #939: each mode's size, in `modes`' order; past them 1920 × 1080.
    mode_sizes: []const [2]u16 = &.{},
    crtc_fails: bool = false,
    /// GetSelectionOwner says another client's window owns it (a newer
    /// owner took it meanwhile).
    steal_selection: bool = false,
    /// The test's owner (`setOwner`) answers ConvertSelection itself:
    /// TARGETS as UTF8_STRING alone, UTF8_STRING as this text.
    offer: ?[]const u8 = null,
    /// #932: the test's owner of CLIPBOARD_MANAGER (`setOwner`) answers
    /// a ConvertSelection of SAVE_TARGETS at once: a SelectionRequest of
    /// the text (into its window's 0x501), then the notify with its
    /// property: a clipboard manager that saved.
    save_answer: bool = false,
    /// #793: a compositing manager owns _NET_WM_CM_S<n> of screen
    /// `compositor_screen`.
    compositor: bool = false,
    compositor_screen: u8 = 0,
    /// TranslateCoordinates' answer: the window's place on the root, or
    /// an error, another screen, none.
    origin: [2]i16 = .{ 100, 50 },
    origin_reply: enum { ok, err, other_screen, silent } = .ok,
    /// XIGrabDevice's, GrabPointer's and GrabKeyboard's status (0
    /// Success, 1 AlreadyGrabbed...).
    grab_status: u8 = 0,
    /// The first this many grabs (of any kind) answered AlreadyGrabbed
    /// whatever `grab_status` says.
    grab_refusals: u8 = 0,
    /// Each CRTC's place on the root (x, y, width, height), in
    /// `crtcs`' order; past them 1920 × 1080 at 0, 0.
    crtc_rects: []const [4]i32 = &.{},
    /// #936: XFIXES offered (QueryVersion answered 5.0,
    /// SelectSelectionInput logged); the compositing manager comes and
    /// goes by `setCompositor` and `xfixesNotify`.
    xfixes: bool = false,
    /// XFixesQueryVersion's major version, or refused (BadImplementation).
    xfixes_version: u32 = 5,
    xfixes_refused: bool = false,
    /// #939: each CRTC's output's size in millimetres, in `crtcs`' order
    /// (its output crtc + 0x100; past them, no output listed);
    /// GetOutputInfo answered with BadOutput, or never.
    output_mm: []const [2]u32 = &.{},
    output_fails: bool = false,
    output_unanswered: bool = false,
    /// #958: each output's name, in `crtcs`' order (past them none);
    /// GetOutputPrimary's output (0: none), or BadMatch.
    output_names: []const []const u8 = &.{},
    primary_output: u32 = 0,
    primary_fails: bool = false,
    /// #939: QueryPointer's answer: the pointer on the root.
    pointer: [2]i16 = .{ 10, 10 },
    /// #939: TranslateCoordinates' answer for these windows (XID, x, y),
    /// before `origin`.
    window_origins: []const [3]i32 = &.{},
    /// #930: XISelectEvents of anything past the pointer's events
    /// (touches, gestures) answered with BadValue.
    xi_select_refused: bool = false,
    /// #936: XIQueryDevice lists no master pointer (the virtual core
    /// pointer listed as a slave).
    no_master_pointer: bool = false,
};

/// A property the test set on a window (`setProperty`), or the client
/// on another client's (ChangeProperty).
pub const Prop = struct {
    window: u32 = 0,
    atom: u32 = 0,
    type: u32 = 0,
    format: u8 = 0,
    data: std.ArrayList(u8) = .empty,
};

/// The client's windows: XIDs of `wire.TestSetup`'s base and mask.
fn clients(window: u32) bool {
    const o: wire.TestSetup = .{};
    return window & ~o.mask == o.base;
}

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
    /// Held while writing to the socket, `lock` let go meanwhile: a test
    /// thread waiting for the fake isn't stuck behind a large reply the
    /// client hasn't read yet.
    wlock: std.atomic.Value(bool) = .init(false),
    setup_done: bool = false,
    cookie_buf: [wire.max_auth]u8 = undefined,
    cookie_len: usize = 0,
    /// Grabs refused so far (`grab_refusals`).
    grabs_refused: u8 = 0,
    log: [1024]Request = undefined,
    log_len: usize = 0,
    seq: u64 = 0,
    atom_names: [256][256]u8 = undefined,
    atom_lens: [256]usize = @splat(0),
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
    /// Set while the reader waits in `pause` (it reads nothing more).
    held: std.atomic.Value(bool) = .init(false),
    /// The client's connection, flushed while `waitCount` and `waitSeq`
    /// wait (on the test's thread): its requests go out as they would
    /// in `Window.wait`.
    flusher: ?*Connection = null,
    /// `startAt`'s listener, closed once it accepted.
    listener: linux.fd_t = -1,
    /// `startTcp`'s port.
    port: u16 = 0,
    /// GetMaps answered so far.
    maps: usize = 0,
    /// Properties set by the test, answered by GetProperty.
    props: [32]Prop = @splat(.{}),
    /// Selection owners: selection atom, window.
    owners: [8][2]u32 = @splat(.{ 0, 0 }),
    /// Windows that are gone: requests on them are BadWindow.
    gone: [4]u32 = @splat(0),
    /// A property ChangeProperty refuses (`refuseProperty`).
    refused_property: u32 = 0,
    /// The window the pointer is in and the one under it (`pointerIn`).
    pointer_in: u32 = 0,
    pointer_under: u32 = 0,
    /// #933: windows TranslateCoordinates from the root finds
    /// (`setStack`): XID, its child under any point, its place on the
    /// root.
    stack: [8][4]i32 = @splat(.{ 0, 0, 0, 0 }),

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

    /// #928: a server listening on TCP at `ip` (`ip4` or `ip6`; tests
    /// use 127.0.0.x and ::1), port 0 (the kernel's pick, in `port`),
    /// taking one client: for `openFromEnv` with `DISPLAY` at
    /// `port - 6000`. `SkipZigTest` when the address can't be bound (no
    /// IPv6) or the port is under 6000.
    pub fn startTcp(opts: Options, ip: Connection.Host) !*Fake {
        const l = try tcpListener(ip, 0, true);
        errdefer _ = linux.close(l);
        const port = try localPort(l);
        if (port < Connection.tcp_port) return error.SkipZigTest;
        const f = try testing.allocator.create(Fake);
        f.* = .{ .opts = opts, .client = -1, .server = -1, .thread = undefined, .listener = l, .port = port };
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

    /// Whether the reader has stopped at `pause` (a read already under
    /// way when it was asked is handled first): until then the out
    /// buffer may still drain.
    pub fn isHeld(f: *Fake) bool {
        return f.held.load(.acquire);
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
        for (&f.props) |*q| q.data.deinit(std.heap.page_allocator);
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

    /// Writes `bytes` (called with `lock` held, let go while writing).
    fn write(f: *Fake, bytes: []const u8) void {
        f.writeParts(&.{bytes});
    }

    /// Writes `parts` in turn, nothing else between them (a reply's head
    /// and value: a `send` meanwhile waits); as `write`.
    fn writeParts(f: *Fake, parts: []const []const u8) void {
        while (f.wlock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            f.release();
            std.atomic.spinLoopHint();
            f.acquire();
        }
        f.release();
        defer {
            f.wlock.store(false, .release);
            f.acquire();
        }
        for (parts) |bytes| {
            var done: usize = 0;
            while (done < bytes.len) {
                const rc = linux.sendto(f.server, bytes[done..].ptr, bytes.len - done, linux.MSG.NOSIGNAL, null, 0);
                if (linux.errno(rc) != .SUCCESS) return;
                done += rc;
            }
        }
    }

    /// Sets property `atom` of `window` to `data` (`format`-bit items of
    /// `type`), as another client would; `notify`: a PropertyNotify
    /// follows, as the server sends.
    pub fn setProperty(f: *Fake, window: u32, name: u32, @"type": u32, format: u8, data: []const u8, notify: bool) void {
        f.acquire();
        defer f.release();
        f.change(window, name, @"type", format, data, false);
        if (notify) f.write(&propertyNotify(window, name, false));
    }

    /// `setProperty`, appending (ChangeProperty Append).
    pub fn appendProperty(f: *Fake, window: u32, name: u32, @"type": u32, format: u8, data: []const u8, notify: bool) void {
        f.acquire();
        defer f.release();
        f.change(window, name, @"type", format, data, true);
        if (notify) f.write(&propertyNotify(window, name, false));
    }

    fn slotOf(f: *Fake, window: u32, name: u32) ?*Prop {
        for (&f.props) |*q| if (q.atom == name and q.window == window) return q;
        return null;
    }

    fn change(f: *Fake, window: u32, name: u32, @"type": u32, format: u8, data: []const u8, append: bool) void {
        const slot = f.slotOf(window, name) orelse for (&f.props) |*q| {
            if (q.atom == 0) break q;
        } else unreachable;
        if (!append) slot.data.clearRetainingCapacity();
        slot.window = window;
        slot.atom = name;
        slot.type = @"type";
        slot.format = format;
        slot.data.appendSlice(std.heap.page_allocator, data) catch unreachable;
    }

    fn remove(f: *Fake, window: u32, name: u32) bool {
        const q = f.slotOf(window, name) orelse return false;
        q.data.deinit(std.heap.page_allocator);
        q.* = .{};
        return true;
    }

    /// Property `name` of `window` (its type, format and bytes copied
    /// into `out`, cut to it), as the test reads it; null when it isn't
    /// there.
    pub fn property(f: *Fake, window: u32, name: u32, out: []u8) ?struct { type: u32, format: u8, len: usize, data: []u8 } {
        f.acquire();
        defer f.release();
        const q = f.slotOf(window, name) orelse return null;
        const n = @min(out.len, q.data.items.len);
        @memcpy(out[0..n], q.data.items[0..n]);
        return .{ .type = q.type, .format = q.format, .len = q.data.items.len, .data = out[0..n] };
    }

    /// Deletes property `name` of `window`, as the client that has it
    /// would; `notify`: a PropertyNotify Deleted follows (to a client
    /// that selected PropertyChangeMask on it).
    pub fn deleteProperty(f: *Fake, window: u32, name: u32, notify: bool) void {
        f.acquire();
        defer f.release();
        _ = f.remove(window, name);
        if (notify) f.write(&propertyNotify(window, name, true));
    }

    /// Makes `window` the owner of `selection` (another client's).
    pub fn setOwner(f: *Fake, selection: u32, window: u32) void {
        f.acquire();
        defer f.release();
        f.own(selection, window);
    }

    fn own(f: *Fake, selection: u32, window: u32) void {
        const slot = for (&f.owners) |*o| {
            if (o[0] == selection or o[0] == 0) break o;
        } else unreachable;
        slot.* = .{ selection, window };
    }

    fn ownerOf(f: *Fake, selection: u32) u32 {
        for (f.owners) |o| if (o[0] == selection) return o[1];
        return 0;
    }

    /// Makes ChangeProperty of `property` on another client's window
    /// fail (BadAlloc, #794).
    pub fn refuseProperty(f: *Fake, name: u32) void {
        f.acquire();
        defer f.release();
        f.refused_property = name;
    }

    /// Makes `window` gone: requests on it are answered with BadWindow.
    pub fn goneWindow(f: *Fake, window: u32) void {
        f.acquire();
        defer f.release();
        for (&f.gone) |*g| if (g.* == 0) {
            g.* = window;
            return;
        };
        unreachable;
    }

    fn isGone(f: *Fake, window: u32) bool {
        for (f.gone) |g| if (g != 0 and g == window) return true;
        return false;
    }

    /// #936: a compositing manager runs from now on (GetSelectionOwner
    /// of _NET_WM_CM_S<n> says so), or none.
    pub fn setCompositor(f: *Fake, on: bool) void {
        f.acquire();
        defer f.release();
        f.opts.compositor = on;
    }

    /// #936: TranslateCoordinates answers the window at `x`, `y` on the
    /// root from now on (it moved).
    pub fn setOrigin(f: *Fake, x: i16, y: i16) void {
        f.acquire();
        defer f.release();
        f.opts.origin = .{ x, y };
    }

    /// #933: TranslateCoordinates from the root into `window` answers
    /// `child` (0: none) as the child under the point, and the point less
    /// `x`, `y` (the window's place on the root); the root's own entry
    /// names the top-level window under the pointer.
    pub fn setStack(f: *Fake, window: u32, child: u32, x: i32, y: i32) void {
        f.acquire();
        defer f.release();
        for (&f.stack) |*e| if (e[0] == 0 or e[0] == @as(i32, @bitCast(window))) {
            e.* = .{ @bitCast(window), @bitCast(child), x, y };
            return;
        };
        unreachable;
    }

    /// #936: the pointer is in window `xid` (mapped), over `under` (0:
    /// another client's window) beneath it: a DestroyWindow of `xid`
    /// sends what an X server sends (X protocol § DestroyWindow, its
    /// UnmapWindow): UnmapNotify, the pointer's Leave from it and Enter
    /// into `under` (NotifyNormal, nonlinear; XI2's with `xi`, else the
    /// core's), then DestroyNotify.
    pub fn pointerIn(f: *Fake, xid: u32, under: u32) void {
        f.acquire();
        defer f.release();
        f.pointer_in = xid;
        f.pointer_under = under;
    }

    /// `pointerIn`'s events for its window destroyed.
    fn destroyUnder(f: *Fake, xid: u32) void {
        var b: [32]u8 = @splat(0);
        b[0] = 18; // UnmapNotify
        std.mem.writeInt(u32, b[4..8], xid, .little);
        std.mem.writeInt(u32, b[8..12], xid, .little);
        f.write(&b);
        var x: [128]u8 = undefined;
        for ([_]struct { u16, u8, u32 }{ .{ xinput.ev.leave, 8, xid }, .{ xinput.ev.enter, 7, f.pointer_under } }) |c| {
            if (c[2] == 0) continue;
            if (f.opts.xi) {
                f.write(xinput.testCrossing(&x, xi_major, c[0], c[2], 5, 6, 3));
                continue;
            }
            b = @splat(0);
            b[0] = c[1];
            b[1] = 3; // NotifyNonlinear
            std.mem.writeInt(u32, b[8..12], 0x100, .little);
            std.mem.writeInt(u32, b[12..16], c[2], .little);
            std.mem.writeInt(i16, b[24..26], 5, .little);
            std.mem.writeInt(i16, b[26..28], 6, .little);
            b[30] = 0; // NotifyNormal
            b[31] = 1; // same screen
            f.write(&b);
        }
        b = @splat(0);
        b[0] = 17; // DestroyNotify
        std.mem.writeInt(u32, b[4..8], xid, .little);
        std.mem.writeInt(u32, b[8..12], xid, .little);
        f.write(&b);
    }

    /// #936: XFIXES' SelectionNotify of _NET_WM_CM_S<compositor_screen>
    /// on the root: `subtype` (0 SetSelectionOwner, 1
    /// SelectionWindowDestroy, 2 SelectionClientClose), the new `owner`;
    /// `sent`: as another client's SendEvent (the top bit); `selection`:
    /// another selection's atom instead (0: the compositor's).
    pub fn xfixesNotify(f: *Fake, subtype: u8, owner: u32, sent: bool, selection: u32) void {
        f.acquire();
        defer f.release();
        var cm: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&cm, "_NET_WM_CM_S{d}", .{f.opts.compositor_screen}) catch unreachable;
        var b: [32]u8 = @splat(0);
        b[0] = if (sent) xfixes_first_event | 0x80 else xfixes_first_event;
        b[1] = subtype;
        std.mem.writeInt(u32, b[4..8], 0x100, .little); // the root
        std.mem.writeInt(u32, b[8..12], owner, .little);
        std.mem.writeInt(u32, b[12..16], if (selection != 0) selection else f.internLocked(name), .little);
        f.write(&b);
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

    /// Whether the fake has read request `seq` and written all it
    /// answered so far.
    pub fn answeredUpTo(f: *Fake, seq: u64) bool {
        f.acquire();
        defer f.release();
        return f.seq >= seq and !f.wlock.load(.acquire);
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

    /// Forgets the requests logged so far (the log keeps 1024), so a
    /// test sending many can go on watching (#794).
    pub fn forget(f: *Fake) void {
        f.acquire();
        defer f.release();
        f.log_len = 0;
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

    /// `name`'s atom, interned as another client would (before the
    /// window asks).
    pub fn intern(f: *Fake, name: []const u8) u32 {
        f.acquire();
        defer f.release();
        return f.internLocked(name);
    }

    fn internLocked(f: *Fake, name: []const u8) u32 {
        const i = for (0..f.atoms) |k| {
            if (std.mem.eql(u8, f.atom_names[k][0..f.atom_lens[k]], name)) break k;
        } else blk: {
            const k = f.atoms;
            f.atoms += 1;
            @memcpy(f.atom_names[k][0..name.len], name);
            f.atom_lens[k] = @intCast(name.len);
            break :blk k;
        };
        return @intCast(0x100 + i);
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
        while (f.paused.load(.acquire)) {
            f.held.store(true, .release);
            std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        f.held.store(false, .release);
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
                const name = req[8..][0..n];
                // only-if-exists: None for a name nobody interned.
                const known = for (0..f.atoms) |k| {
                    if (std.mem.eql(u8, f.atom_names[k][0..f.atom_lens[k]], name)) break true;
                } else false;
                const a = if (req[1] != 0 and !known) 0 else f.internLocked(name);
                std.mem.writeInt(u32, out[8..12], if (f.opts.atom_zero) 0 else a, .little);
                f.write(&out);
            },
            2, 18, 19, 20, 25 => {
                const window = std.mem.readInt(u32, req[4..8], .little);
                if (f.isGone(window)) return f.badWindow(seq16, req[0], window);
                switch (req[0]) {
                    18 => if (!clients(window)) { // ChangeProperty on another client's window
                        if (f.refused_property != 0 and std.mem.readInt(u32, req[8..12], .little) == f.refused_property) {
                            var e: [32]u8 = @splat(0);
                            e[1] = 11; // BadAlloc
                            std.mem.writeInt(u16, e[2..4], seq16, .little);
                            e[10] = 18;
                            return f.write(&e);
                        }
                        const format = req[16];
                        const n = @as(usize, std.mem.readInt(u32, req[20..24], .little)) * (format / 8);
                        f.change(window, std.mem.readInt(u32, req[8..12], .little), std.mem.readInt(u32, req[12..16], .little), format, req[24..][0..n], req[1] == 2);
                    },
                    19 => _ = f.remove(window, std.mem.readInt(u32, req[8..12], .little)), // DeleteProperty
                    20 => f.getProperty(req, seq16),
                    else => {},
                }
            },
            4 => { // DestroyWindow
                const window = std.mem.readInt(u32, req[4..8], .little);
                if (window != 0 and window == f.pointer_in) {
                    f.pointer_in = 0;
                    f.destroyUnder(window);
                }
            },
            22 => f.own(std.mem.readInt(u32, req[8..12], .little), std.mem.readInt(u32, req[4..8], .little)), // SetSelectionOwner
            23 => { // GetSelectionOwner
                const sel = std.mem.readInt(u32, req[4..8], .little);
                var cm: [16]u8 = undefined;
                const cm_name = std.fmt.bufPrint(&cm, "_NET_WM_CM_S{d}", .{f.opts.compositor_screen}) catch unreachable;
                const owner = if (f.isAtom(sel, cm_name)) @as(u32, if (f.opts.compositor) 0x777 else 0) else if (f.isAtom(sel, "_NET_WM_CM_S0") or f.isAtom(sel, "_NET_WM_CM_S1")) 0 else if (f.opts.steal_selection) 0x999 else f.ownerOf(sel);
                std.mem.writeInt(u32, out[8..12], owner, .little);
                f.write(&out);
            },
            24 => { // ConvertSelection
                const requestor = std.mem.readInt(u32, req[4..8], .little);
                const sel = std.mem.readInt(u32, req[8..12], .little);
                const target = std.mem.readInt(u32, req[12..16], .little);
                const prop = std.mem.readInt(u32, req[16..20], .little);
                const time = std.mem.readInt(u32, req[20..24], .little);
                const owner = f.ownerOf(sel);
                if (owner == 0) {
                    f.write(&selectionNotify(time, requestor, sel, target, 0, false));
                } else if (clients(owner)) {
                    f.write(&selectionRequest(time, owner, requestor, sel, target, prop));
                } else if (f.opts.save_answer and f.isAtom(target, "SAVE_TARGETS")) {
                    // Asks for the text first, as a manager does.
                    f.write(&selectionRequest(time, requestor, owner, f.internLocked("CLIPBOARD"), f.internLocked("UTF8_STRING"), 0x501));
                    f.write(&selectionNotify(time, requestor, sel, target, prop, true));
                } else if (f.opts.offer) |text| {
                    const utf8 = for (0..f.atoms) |k| {
                        if (std.mem.eql(u8, f.atom_names[k][0..f.atom_lens[k]], "UTF8_STRING")) break @as(u32, @intCast(0x100 + k));
                    } else 0;
                    if (f.isAtom(target, "TARGETS")) {
                        f.change(requestor, prop, 4, 32, std.mem.asBytes(&utf8), false);
                    } else if (target == utf8) {
                        f.change(requestor, prop, utf8, 8, text, false);
                    } else return f.write(&selectionNotify(time, requestor, sel, target, 0, true));
                    f.write(&selectionNotify(time, requestor, sel, target, prop, true));
                }
            },
            38 => { // QueryPointer
                out[1] = 1;
                std.mem.writeInt(u32, out[8..12], 0x100, .little);
                std.mem.writeInt(i16, out[16..18], f.opts.pointer[0], .little);
                std.mem.writeInt(i16, out[18..20], f.opts.pointer[1], .little);
                f.write(&out);
            },
            40 => switch (f.opts.origin_reply) { // TranslateCoordinates
                .ok, .other_screen => {
                    // #933: from the root into a window of the stack.
                    const src = std.mem.readInt(u32, req[4..8], .little);
                    const dst = std.mem.readInt(u32, req[8..12], .little);
                    if (src == 0x100) for (f.stack) |e| if (e[0] != 0 and @as(u32, @bitCast(e[0])) == dst) {
                        out[1] = 1;
                        std.mem.writeInt(u32, out[8..12], @bitCast(e[1]), .little);
                        std.mem.writeInt(i16, out[12..14], @intCast(std.mem.readInt(i16, req[12..14], .little) - e[2]), .little);
                        std.mem.writeInt(i16, out[14..16], @intCast(std.mem.readInt(i16, req[14..16], .little) - e[3]), .little);
                        return f.write(&out);
                    };
                    out[1] = @intFromBool(f.opts.origin_reply == .ok);
                    var at: [2]i32 = .{ f.opts.origin[0], f.opts.origin[1] };
                    for (f.opts.window_origins) |o| if (o[0] == std.mem.readInt(u32, req[4..8], .little)) {
                        at = .{ o[1], o[2] };
                    };
                    std.mem.writeInt(i16, out[12..14], @intCast(at[0]), .little);
                    std.mem.writeInt(i16, out[14..16], @intCast(at[1]), .little);
                    f.write(&out);
                },
                .err => f.badWindow(seq16, 40, std.mem.readInt(u32, req[4..8], .little)),
                .silent => {},
            },
            26, 31 => { // GrabPointer, GrabKeyboard
                out[1] = f.grabStatus();
                f.write(&out);
            },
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
                    .{ "XFIXES", f.opts.xfixes, .{ xfixes_major, xfixes_first_event, 150 } },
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
                    var b: [2048]u8 = undefined;
                    const devs = xinput.testDevices(&b, seq16, .{ .pressure = f.internLocked("Abs Pressure"), .tilt_x = f.internLocked("Abs Tilt X"), .tilt_y = f.internLocked("Abs Tilt Y") });
                    // The first device's use: a slave pointer.
                    if (f.opts.no_master_pointer) std.mem.writeInt(u16, b[34..36], 3, .little);
                    f.write(devs);
                },
                xinput.op.grab_device => {
                    out[8] = f.grabStatus();
                    f.write(&out);
                },
                // #930: a mask past the pointer's (touches, gestures)
                // refused, as a server that won't take them.
                xinput.op.select_events => if (f.opts.xi_select_refused and req.len >= 16) {
                    const units = std.mem.readInt(u16, req[14..16], .little);
                    const mask = req[16..@min(req.len, 16 + @as(usize, units) * 4)];
                    var past = false;
                    for (mask, 0..) |m, i| if (i >= 3 or (i == 2 and m & 0xfc != 0)) {
                        if (m != 0) past = true;
                    };
                    if (past) {
                        var e: [32]u8 = @splat(0);
                        e[1] = 2; // BadValue
                        std.mem.writeInt(u16, e[2..4], seq16, .little);
                        std.mem.writeInt(u16, e[8..10], xinput.op.select_events, .little);
                        e[10] = xi_major;
                        f.write(&e);
                    }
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
                    f.write(randr.testResources(&b, seq16, f.opts.crtcs, f.opts.modes, f.opts.mode_sizes));
                },
                randr.op.get_crtc_info => {
                    if (f.opts.crtc_fails) return f.extError(seq16, randr_major, randr.op.get_crtc_info);
                    const crtc = std.mem.readInt(u32, req[4..8], .little);
                    var mode: u32 = 0;
                    var rect: [4]i32 = .{ 0, 0, 1920, 1080 };
                    var output: u32 = 0;
                    for (f.opts.crtcs, 0..) |c, i| if (c == crtc) {
                        if (i < f.opts.crtc_modes.len) mode = f.opts.crtc_modes[i];
                        if (i < f.opts.crtc_rects.len) rect = f.opts.crtc_rects[i];
                        if (i < f.opts.output_mm.len) output = c + 0x100;
                    };
                    var b: [40]u8 = undefined;
                    f.write(randr.testCrtcWith(&b, seq16, mode, rect, output));
                },
                randr.op.get_output_info => {
                    if (f.opts.output_unanswered) return;
                    if (f.opts.output_fails) return f.extError(seq16, randr_major, randr.op.get_output_info);
                    const output = std.mem.readInt(u32, req[4..8], .little);
                    var mm: [2]u32 = .{ 0, 0 };
                    var name: []const u8 = "";
                    for (f.opts.crtcs, 0..) |c, i| if (c + 0x100 == output and i < f.opts.output_mm.len) {
                        mm = f.opts.output_mm[i];
                        if (i < f.opts.output_names.len) name = f.opts.output_names[i];
                    };
                    var b: [512]u8 = undefined;
                    f.write(randr.testOutputNamed(&b, seq16, mm, name));
                },
                randr.op.get_output_primary => {
                    if (f.opts.primary_fails) return f.extError(seq16, randr_major, randr.op.get_output_primary);
                    std.mem.writeInt(u32, out[8..12], f.opts.primary_output, .little);
                    f.write(&out);
                },
                else => {},
            },
            xfixes_major => if (req[1] == 0) { // XFixesQueryVersion
                if (f.opts.xfixes_refused) return f.extError(seq16, xfixes_major, 0);
                std.mem.writeInt(u32, out[8..12], f.opts.xfixes_version, .little);
                f.write(&out);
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
        const offset = @as(usize, std.mem.readInt(u32, req[16..20], .little)) * 4;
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
        const stored = f.slotOf(window, which);
        if (stored) |q| {
            value = q.data.items;
            @"type" = q.type;
            format = q.format;
        }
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
        if (offset > value.len) return f.writeError(2, seq16, 0); // BadValue
        value = value[offset..];
        // A hostile server answers with more than it was asked for.
        const n = if (f.opts.supported_overlong > 0 and f.isAtom(which, "_NET_SUPPORTED")) value.len else @min(value.len, @as(usize, units) * 4);
        std.mem.writeInt(u32, head[4..8], @intCast(wire.pad4(n) / 4), .little);
        std.mem.writeInt(u32, head[12..16], @intCast(value.len - n), .little);
        std.mem.writeInt(u32, head[16..20], @intCast(n / (format / 8)), .little);
        f.writeParts(&.{ &head, value[0..n], (&[_]u8{ 0, 0, 0 })[0 .. wire.pad4(n) - n] });
        // Deleted once all of it was read (X protocol § GetProperty).
        if (req[1] != 0 and n == value.len and stored != null) _ = f.remove(window, which);
    }

    fn badWindow(f: *Fake, seq16: u16, major: u8, window: u32) void {
        var e: [32]u8 = @splat(0);
        e[1] = 3; // BadWindow
        std.mem.writeInt(u16, e[2..4], seq16, .little);
        std.mem.writeInt(u32, e[4..8], window, .little);
        e[10] = major;
        f.write(&e);
    }

    /// A grab's status (`grab_refusals`, then `grab_status`).
    fn grabStatus(f: *Fake) u8 {
        if (f.grabs_refused < f.opts.grab_refusals) {
            f.grabs_refused += 1;
            return 1;
        }
        return f.opts.grab_status;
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

/// A SelectionRequest (test-only), as the server sends an owner.
pub fn selectionRequest(time: u32, owner: u32, requestor: u32, selection: u32, target: u32, prop: u32) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = 30;
    for ([_]u32{ time, owner, requestor, selection, target, prop }, 0..) |v, i| std.mem.writeInt(u32, b[4 + 4 * i ..][0..4], v, .little);
    return b;
}

/// A SelectionNotify (test-only): the server's (property None, no
/// owner) or an owner's through SendEvent (`sent`).
pub fn selectionNotify(time: u32, requestor: u32, selection: u32, target: u32, prop: u32, sent: bool) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = if (sent) 31 | 0x80 else 31;
    for ([_]u32{ time, requestor, selection, target, prop }, 0..) |v, i| std.mem.writeInt(u32, b[4 + 4 * i ..][0..4], v, .little);
    return b;
}

/// A SelectionClear (test-only): `owner` lost `selection` at `time`.
pub fn selectionClear(time: u32, owner: u32, selection: u32) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = 29;
    for ([_]u32{ time, owner, selection }, 0..) |v, i| std.mem.writeInt(u32, b[4 + 4 * i ..][0..4], v, .little);
    return b;
}

/// A TCP socket bound to `ip`:`port` (test-only; 0: the kernel's pick),
/// listening (backlog 1) when `listening`. `SkipZigTest` when the
/// address can't be bound (no IPv6 here, the port taken).
pub fn tcpListener(ip: Connection.Host, port: u16, listening: bool) !linux.fd_t {
    const family: u32 = if (ip == .ip6) linux.AF.INET6 else linux.AF.INET;
    const rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SkipZigTest;
    const fd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);
    const bound = switch (ip) {
        .ip4 => |a| b: {
            const sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(a) };
            break :b linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in));
        },
        .ip6 => |a| b: {
            const sa: linux.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, port), .flowinfo = 0, .addr = a, .scope_id = 0 };
            break :b linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in6));
        },
        else => unreachable,
    };
    if (linux.errno(bound) != .SUCCESS) return error.SkipZigTest;
    if (listening) try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(fd, 1)));
    return fd;
}

/// The port `fd` is bound to (test-only).
pub fn localPort(fd: linux.fd_t) !u16 {
    var sa: linux.sockaddr.in6 = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in6);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.getsockname(fd, @ptrCast(&sa), &len)));
    return std.mem.bigToNative(u16, sa.port);
}
