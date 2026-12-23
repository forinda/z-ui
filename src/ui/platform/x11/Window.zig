// SPDX-License-Identifier: MIT

//! A top-level window on an X server (X protocol:
//! https://www.x.org/releases/X11R7.7/doc/xproto/x11protocol.html), the
//! platform seam `Ui.run` drives as it drives Wayland's: frames drawn in
//! memory (`frame`) and put in the window (`present`, `present.zig`:
//! MIT-SHM, else PutImage strips), events read from the socket (`wait`,
//! `nextEvent`).
//!
//! What a window manager reads is set before the window maps, as the
//! ICCCM asks
//! (https://x.org/releases/X11R7.6/doc/xorg-docs/specs/ICCCM/icccm.html
//! § 4.1.2): WM_NAME and _NET_WM_NAME (`setTitle`), WM_CLASS from the
//! app id (instance and class both, `setAppId`), WM_NORMAL_HINTS (size
//! and limits), WM_HINTS (input), WM_PROTOCOLS (WM_DELETE_WINDOW: a
//! close; _NET_WM_PING: answered to the root, EWMH
//! https://specifications.freedesktop.org/wm-spec/latest/), _NET_WM_PID
//! with WM_CLIENT_MACHINE, _NET_WM_WINDOW_TYPE_NORMAL. The window maps at
//! the first `present`, so an app's `setAppId` before `Ui.run` lands
//! first. Its size comes from ConfigureNotify (several in one read: the
//! last), Expose puts the last frame back, DestroyNotify ends it.
//!
//! An X server has no frame callbacks: frames are paced at `frame_ms`
//! (`canDraw`), and while the server may still read shared memory (a
//! ShmPutImage's completion not in) nothing draws into it.
//!
//! The server's messages are untrusted: framing is `Connection`'s, each
//! event's fields are read from its fixed 32 bytes, sizes are clamped,
//! and errors are logged once per code (at warn), never a panic.
//!
//! ponytail: what this window doesn't do yet, each a story of epic #750:
//! input, focus (`activated`) and cursors (#790); the scale (Xft.dpi),
//! maximize, fullscreen and the other window requests, zui's own frame
//! (Motif hints), _NET_WM_SYNC_REQUEST and `activate` (#791); the
//! clipboard (#792); popups (#793); input methods (#794); TCP displays
//! (#928); several windows (`openWindow`, #929); `exportHandle` (portal
//! dialogs get no parent). `wait` is Wayland's, less its keys and
//! clipboard: one poll loop for both when they share more.
//!
//! Linux only (raw syscalls via std.os.linux).

const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire.zig");
const auth = @import("auth.zig");
const atom_names = @import("atoms.zig");
const present_ = @import("present.zig");
const Connection = @import("Connection.zig");
const event = @import("../event.zig");
const Event = event.Event;
const Cursor = @import("../cursor.zig").Cursor;
const WindowFrame = @import("../frame.zig");
const app_id = @import("../app_id.zig");
const wall_timer = @import("../wall_timer.zig");
const log = std.log.scoped(.x11);

const Window = @This();

const p = atom_names.predefined;

gpa: std.mem.Allocator,
conn: Connection,
atoms: atom_names.Atoms,
shm: ?present_.Shm,
/// The window's XID, its graphics context's, the root's.
window: u32 = 0,
gc: u32 = 0,
root: u32,
depth: u8,
/// The window's size in pixels (scale 1): the last ConfigureNotify's.
width: i32 = default_width,
height: i32 = default_height,
/// The size it comes back to (`WindowState`): no maximize on X11 yet.
restore_width: i32 = default_width,
restore_height: i32 = default_height,
/// The window frame's state (`WindowState.of`): never maximized yet.
state: WindowFrame.State = .{},
events: event.Queue = .{},
/// The size last pushed as a `resize` event.
reported_size: Event.Size = .{ .width = 0, .height = 0, .scale = 0 },
/// The frame's memory and its size.
memory: present_.Memory = .{},
memory_width: i32 = 0,
memory_height: i32 = 0,
/// One request's room, for PutImage strips.
scratch: []u8 = &.{},
/// MapWindow sent (at the first `present`).
mapped: bool = false,
/// A frame is in `memory`: Expose can put it back.
drawn: bool = false,
/// The next `present` must send a whole frame (`needsCommit`).
stale: bool = true,
/// Strips didn't fit the out buffer: the frame in memory goes whole once
/// the server has read the rest (`wait`), or with the next `present`.
owed: bool = false,
/// Frames are paced: none drawn before this (the monotonic clock, ms).
next_frame_ms: i64 = 0,
/// The window was destroyed: it draws no more.
gone: bool = false,
/// The cursor asked for; shown once input comes (#790).
cursor: Cursor = .default,
/// The app's limits (WM_NORMAL_HINTS), and the size `setSize` asked
/// before the window mapped (0: none).
limits: WindowFrame.Limits = .{},
asked_width: i32 = 0,
asked_height: i32 = 0,
/// Error codes logged once each.
logged: std.StaticBitSet(256) = .empty,
/// `openFromEnv`'s copy of the zone and locale environment.
zone_env: ?std.process.Environ.Map = null,
/// The wall-clock timer (`setWallTimer`).
wall: wall_timer.Timer = .{},
/// Set by `Ui.run`: `wait` wakes when it's readable.
wake_fd: linux.fd_t = -1,
/// Other fds `wait` wakes for (the debug server, the buses).
watch_fds: [max_watched]linux.fd_t = @splat(-1),
/// The app's own fds (`Ui.sources`).
app_fds: [max_app_fds]linux.pollfd = undefined,
app_fds_len: usize = 0,

/// What a window's calls fail with: the connection's, or a system
/// resource refused (a memfd).
pub const Error = Connection.Error || error{SystemResources};

/// What opening one fails with beyond `Error`: no `$DISPLAY`
/// (`NoDisplay`), one zui can't read (`InvalidDisplay`) or on another
/// machine (`RemoteDisplay`, #928), nothing at its socket
/// (`ConnectionRefused`), one the app may not open (`AccessDenied`), the
/// server saying no (`Refused`), a visual zui can't draw in
/// (`Unsupported`).
pub const OpenError = Error || error{ NoDisplay, InvalidDisplay, RemoteDisplay, ConnectionRefused, AccessDenied, NameTooLong, Refused, Unsupported };

/// Largest side in pixels.
pub const max_pixels = WindowFrame.max_side;
/// The size a window opens at.
pub const default_width = 800;
pub const default_height = 600;
/// The longest title sent, in bytes (cut on a character).
pub const max_title = 1024;
/// How many fds `watch_fds` holds.
pub const max_watched = 4;
/// The most reads of the socket a `wait` turn makes, and messages it
/// handles: a server flooding events can't hold the frame loop.
pub const max_reads = 8;
pub const max_messages = 256;
/// How many of the app's fds `app_fds` holds (`Sources.max_polled`).
pub const max_app_fds = 80;
/// A frame's time: X has no frame callbacks.
// ponytail: 60 frames a second whatever the screen; the Present
// extension's CompleteNotify, or RandR's refresh rate, paces to the
// display (#791).
pub const frame_ms = 16;

/// Part of a buffer, in pixels.
pub const Area = present_.Area;

/// A buffer to draw the next frame into: ARGB8888, one u32 a pixel,
/// rows `stride` pixels apart.
pub const Buffer = struct {
    pixels: []u32,
    width: i32,
    height: i32,
    /// Always 1 (#791: Xft.dpi).
    scale: f32,
    stride: usize,
    /// One buffer: the last frame drawn is in it.
    buffer: u1 = 0,
};

/// Opens a window titled `title` on the X server `$DISPLAY` names, with
/// the Xauthority cookie for it (`auth.zig`). `env` is the process's.
pub fn openFromEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8) OpenError!Window {
    return openFromEnvIn(gpa, env, title, Connection.socket_dir);
}

/// `openFromEnv` with the server's sockets in `dir` (tests).
pub fn openFromEnvIn(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, dir: []const u8) OpenError!Window {
    const text = env.get("DISPLAY") orelse return error.NoDisplay;
    if (text.len == 0) return error.NoDisplay;
    const d = try Connection.parseDisplay(text);
    const deadline = Connection.now() + Connection.setup_timeout_ms;
    const fd = try Connection.connectIn(dir, d.number, deadline);
    var host: linux.utsname = undefined;
    const named = linux.errno(linux.uname(&host)) == .SUCCESS;
    var path_buf: [4096]u8 = undefined;
    var cookie: ?auth.Cookie = null;
    defer if (cookie) |*k| std.crypto.secureZero(u8, &k.buf);
    if (auth.path(&path_buf, env.get("XAUTHORITY"), env.get("HOME"))) |file| {
        cookie = auth.load(gpa, file, if (named) std.mem.sliceTo(&host.nodename, 0) else "", d.numberText()) catch |e| {
            _ = linux.close(fd);
            return e;
        };
    }
    const left: u32 = @intCast(std.math.clamp(deadline - Connection.now(), 1, Connection.setup_timeout_ms));
    const conn = try Connection.open(gpa, fd, if (cookie) |*k| k.data() else null, d.screen, left);
    var w = try open(gpa, conn, title);
    errdefer w.close();
    w.zone_env = .init(gpa);
    for ([_][]const u8{ "TZ", "TZDIR", "DBUS_SYSTEM_BUS_ADDRESS", "LC_ALL", "LC_MESSAGES", "LANG" }) |k| if (env.get(k)) |v| try w.zone_env.?.put(k, v);
    return w;
}

/// Creates a window on `conn` (which it takes: closed by `close`, or
/// here on error), unmapped until the first `present`. Waits (within
/// `Connection.setup_timeout_ms`) for the atoms and MIT-SHM's version.
pub fn open(gpa: std.mem.Allocator, conn: Connection, title: []const u8) Error!Window {
    const s = conn.setup.screen;
    var w: Window = .{ .gpa = gpa, .conn = conn, .atoms = undefined, .shm = null, .root = s.root, .depth = s.root_depth };
    errdefer w.conn.close();
    const deadline = Connection.now() + Connection.setup_timeout_ms;
    w.atoms = try atom_names.intern(&w.conn, deadline);
    w.shm = try present_.Shm.query(&w.conn, deadline);
    const names = w.atoms;
    w.scratch = try gpa.alloc(u8, w.conn.maxRequest());
    errdefer gpa.free(w.scratch);
    const wc = &w.conn;
    w.window = try wc.newId();
    w.gc = try wc.newId();
    var buf: [64]u8 = undefined;
    var cw = wire.Writer.begin(&buf, 1, 0); // CreateWindow, depth CopyFromParent
    cw.card32(w.window);
    cw.card32(w.root);
    cw.int16(0);
    cw.int16(0);
    cw.card16(default_width);
    cw.card16(default_height);
    cw.card16(0); // border width
    cw.card16(1); // InputOutput
    cw.card32(0); // visual CopyFromParent: the root's
    cw.values(&.{
        .{ 0x1, 0 }, // background-pixmap None: nothing cleared before a frame
        .{ 0x10, 1 }, // bit-gravity NorthWest: a resize keeps what's there
        .{ 0x800, ExposureMask | StructureNotifyMask },
    }, false);
    _ = try wc.send(try cw.finish(wc.setup.maximum_request_length), &.{});
    var gc = wire.Writer.begin(&buf, 55, 0); // CreateGC
    gc.card32(w.gc);
    gc.card32(w.window);
    gc.values(&.{.{ 0x10000, 0 }}, false); // graphics-exposures off
    _ = try wc.send(try gc.finish(wc.setup.maximum_request_length), &.{});

    try w.changeProperty(names.wm_protocols, p.atom, 32, std.mem.sliceAsBytes(&[_]u32{ names.wm_delete_window, names.net_wm_ping }));
    try w.changeProperty(names.net_wm_window_type, p.atom, 32, std.mem.asBytes(&names.net_wm_window_type_normal));
    // WM_HINTS: the input field, so the window manager gives it the keys.
    try w.changeProperty(p.wm_hints, p.wm_hints, 32, std.mem.sliceAsBytes(&[9]u32{ 1, 1, 0, 0, 0, 0, 0, 0, 0 }));
    var host: linux.utsname = undefined;
    if (linux.errno(linux.uname(&host)) == .SUCCESS) {
        try w.changeProperty(p.wm_client_machine, p.string, 8, std.mem.sliceTo(&host.nodename, 0));
        const pid: u32 = @intCast(linux.getpid());
        try w.changeProperty(names.net_wm_pid, p.cardinal, 32, std.mem.asBytes(&pid));
    }
    try w.normalHints();
    try w.setTitle(title);
    w.pushSize();
    // What came while waiting at startup.
    _ = try w.drain(Connection.max_queued);
    w.pushSize();
    return w;
}

/// The X event masks a window selects (X protocol § Events).
const ExposureMask = 1 << 15;
const StructureNotifyMask = 1 << 17;
const SubstructureNotifyMask = 1 << 19;
const SubstructureRedirectMask = 1 << 20;

/// Destroys the window and closes the connection.
pub fn close(w: *Window) void {
    if (!w.gone) w.destroy() catch {};
    w.memory.free();
    w.gpa.free(w.scratch);
    if (w.zone_env) |*m| m.deinit();
    w.wall.deinit();
    w.conn.close();
}

fn destroy(w: *Window) Error!void {
    const wc = &w.conn;
    if (w.shm) |*s| try s.detach(wc);
    var buf: [8]u8 = undefined;
    var fg = wire.Writer.begin(&buf, 60, 0); // FreeGC
    fg.card32(w.gc);
    _ = try wc.send(try fg.finish(wc.setup.maximum_request_length), &.{});
    var dw = wire.Writer.begin(&buf, 4, 0); // DestroyWindow
    dw.card32(w.window);
    _ = try wc.send(try dw.finish(wc.setup.maximum_request_length), &.{});
}

/// Replaces property `property` of the window with `data` of `type` in
/// `format`-bit items.
fn changeProperty(w: *Window, property: u32, @"type": u32, format: u8, data: []const u8) Error!void {
    var buf: [24 + max_title + 8]u8 = undefined;
    var r = wire.Writer.begin(&buf, 18, 0); // ChangeProperty, Replace
    r.card32(w.window);
    r.card32(property);
    r.card32(@"type");
    r.card8(format);
    r.skip(3);
    r.card32(@intCast(data.len / (format / 8)));
    r.bytes(data);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
}

/// The environment the local zone is read from (`openFromEnv`'s `TZ`,
/// `TZDIR`, `DBUS_SYSTEM_BUS_ADDRESS`, locale), null when opened by
/// `open`.
pub fn zoneEnv(w: *const Window) ?*const std.process.Environ.Map {
    return if (w.zone_env) |*m| m else null;
}

/// Arms the wall-clock timer for `at` (ns since 1970), or disarms it.
pub fn setWallTimer(w: *Window, at: ?i96) bool {
    return w.wall.arm(at);
}

/// What the wall-clock timer says.
pub fn takeWallTimer(w: *Window) wall_timer.Wake {
    return w.wall.take();
}

/// Sets the title: WM_NAME and _NET_WM_NAME, cut on a character at
/// `max_title` bytes.
// ponytail: WM_NAME is UTF8_STRING, not the ICCCM's STRING or
// COMPOUND_TEXT: window managers from before EWMH show it as Latin-1.
pub fn setTitle(w: *Window, title: []const u8) Error!void {
    var n = @min(title.len, max_title);
    while (n > 0 and n < title.len and title[n] & 0xc0 == 0x80) n -= 1;
    try w.changeProperty(p.wm_name, w.atoms.utf8_string, 8, title[0..n]);
    try w.changeProperty(w.atoms.net_wm_name, w.atoms.utf8_string, 8, title[0..n]);
}

/// Names the app (a reverse DNS id, as the desktop entry's): WM_CLASS,
/// its instance and class both the id. Set before the first frame, it
/// is there as the window maps (window managers read it then).
pub fn setAppId(w: *Window, id: []const u8) (Error || error{InvalidAppId})!void {
    if (!app_id.valid(id)) return error.InvalidAppId;
    var buf: [2 * (app_id.max_len + 1)]u8 = undefined;
    const class = std.fmt.bufPrint(&buf, "{s}\x00{s}\x00", .{ id, id }) catch unreachable;
    try w.changeProperty(p.wm_class, p.string, 8, class);
}

/// Asks for a size in pixels (clamped to 1..`max_pixels`): before the
/// window maps, the size it maps at (WM_NORMAL_HINTS' user size);
/// after, a ConfigureWindow the window manager may grant (its
/// ConfigureNotify says).
pub fn setSize(w: *Window, width: i32, height: i32) Error!void {
    const cw = std.math.clamp(width, 1, max_pixels);
    const ch = std.math.clamp(height, 1, max_pixels);
    var buf: [20]u8 = undefined;
    var r = wire.Writer.begin(&buf, 12, 0); // ConfigureWindow
    r.card32(w.window);
    r.values(&.{ .{ 0x4, @intCast(cw) }, .{ 0x8, @intCast(ch) } }, true);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
    if (w.mapped) return;
    w.asked_width = cw;
    w.asked_height = ch;
    w.width = cw;
    w.height = ch;
    w.restore_width = cw;
    w.restore_height = ch;
    try w.normalHints();
    w.pushSize();
}

/// The smallest and largest size the window may take (WM_NORMAL_HINTS'
/// minimum and maximum; 0 none).
pub fn setLimits(w: *Window, limits: WindowFrame.Limits) Error!void {
    w.limits = limits.sane();
    try w.normalHints();
}

/// WM_NORMAL_HINTS (ICCCM § 4.1.2.3) from `limits` and the size asked.
fn normalHints(w: *Window) Error!void {
    var h: [18]u32 = @splat(0);
    if (w.asked_width > 0) {
        h[0] |= 2 | 8; // USSize, PSize
        h[3] = @intCast(w.asked_width);
        h[4] = @intCast(w.asked_height);
    }
    const l = w.limits;
    if (l.min_width > 0 or l.min_height > 0) {
        h[0] |= 16; // PMinSize
        h[5] = @intCast(l.min_width);
        h[6] = @intCast(l.min_height);
    }
    if (l.max_width > 0 or l.max_height > 0) {
        h[0] |= 32; // PMaxSize
        h[7] = @intCast(if (l.max_width > 0) l.max_width else max_pixels);
        h[8] = @intCast(if (l.max_height > 0) l.max_height else max_pixels);
    }
    try w.changeProperty(p.wm_normal_hints, p.wm_size_hints, 32, std.mem.sliceAsBytes(&h));
}

/// Keeps the cursor asked for.
// ponytail: shown with input (#790: cursors through RENDER or the
// cursor font); until then the window manager's.
pub fn setCursor(w: *Window, c: Cursor) Error!void {
    w.cursor = c;
}

/// Puts `e` in the window's queue as if the server had sent it.
pub fn inject(w: *Window, e: Event) void {
    w.events.push(e);
}

/// The next event, or null when there is none.
pub fn nextEvent(w: *Window) ?Event {
    return w.events.pop();
}

/// The buffer to draw the next frame into, at the window's size; the
/// last frame is in it (one buffer). Made again when the size changed.
// ponytail: one buffer, so a frame waits for the server to have read
// the last (ShmCompletion); two would draw while it reads.
pub fn frame(w: *Window) Error!Buffer {
    if (w.memory_width != w.width or w.memory_height != w.height) {
        if (w.shm) |*s| try s.detach(&w.conn);
        w.memory.free();
        w.drawn = false;
        w.memory_width = 0;
        w.memory_height = 0;
        const n = @as(usize, @intCast(w.width)) * @as(usize, @intCast(w.height)) * 4;
        w.memory = try present_.Memory.make(n);
        w.memory_width = w.width;
        w.memory_height = w.height;
        // Room for a frame in strips (and their headers) while the server
        // reads slowly; past it they wait for the next frame.
        w.conn.out_limit = @max(Connection.default_out_limit, n + n / 64 + (64 << 10));
        if (w.shm) |*s| if (!s.broken) try s.attach(&w.conn, &w.memory);
    }
    return .{
        .pixels = w.pixels(),
        .width = w.memory_width,
        .height = w.memory_height,
        .scale = 1,
        .stride = @intCast(w.memory_width),
    };
}

fn pixels(w: *const Window) []u32 {
    return @as([*]u32, @ptrCast(w.memory.mem.ptr))[0 .. w.memory.mem.len / 4];
}

/// Shows `f` (from `frame`): maps the window first time, then puts the
/// `damage` areas (null: all of it) in it, through shared memory or in
/// strips. The next frame comes `frame_ms` later, and once the server
/// has read the shared memory.
pub fn present(w: *Window, f: Buffer, damage: ?[]const Area) Error!void {
    if (w.gone) return;
    if (!w.mapped) {
        var buf: [8]u8 = undefined;
        var r = wire.Writer.begin(&buf, 8, 0); // MapWindow
        r.card32(w.window);
        _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
        w.mapped = true;
    }
    const t = Connection.now();
    if (w.shm) |*s| if (s.pending > 0 and !s.waiting(t)) {
        // A completion that never came: taken as read, and the frame
        // goes whole in case the server missed some of it.
        log.info("no ShmCompletion in {d} ms: the frame goes whole", .{present_.Shm.completion_ms});
        s.pending = 0;
        w.stale = true;
    };
    const all = [_]Area{.{ .x = 0, .y = 0, .width = f.width, .height = f.height }};
    const areas: []const Area = if (w.stale or w.owed) &all else damage orelse &all;
    w.stale = false;
    w.owed = false;
    for (areas) |a| if (!try w.put(a)) break;
    w.drawn = true;
    w.next_frame_ms = t + frame_ms;
}

/// Puts area `a` of the frame in memory in the window, clipped to it.
/// False when strips didn't fit the out buffer: the next frame goes
/// whole (`stale`).
fn put(w: *Window, a: Area) Error!bool {
    const x0 = std.math.clamp(a.x, 0, w.memory_width);
    const y0 = std.math.clamp(a.y, 0, w.memory_height);
    const x1 = std.math.clamp(a.x +| a.width, x0, w.memory_width);
    const y1 = std.math.clamp(a.y +| a.height, y0, w.memory_height);
    if (x1 == x0 or y1 == y0) return true;
    const clipped: Area = .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
    if (present_.Shm.usable(&w.shm)) {
        try w.shm.?.put(&w.conn, w.window, w.gc, w.depth, w.memory_width, w.memory_height, clipped);
    } else if (!try present_.putStrips(&w.conn, w.scratch, w.window, w.gc, w.depth, w.pixels(), @intCast(w.memory_width), clipped)) {
        w.owed = true;
        return false;
    }
    return true;
}

/// Whether the next `present` must send the whole frame though it draws
/// the same: nothing shown yet, or shared memory refused since.
pub fn needsCommit(w: *const Window) bool {
    return w.stale or w.owed;
}

/// Paces a frame that showed nothing new: the next comes `frame_ms`
/// later.
pub fn requestFrame(w: *Window) Error!void {
    const t = Connection.now();
    if (w.next_frame_ms <= t) w.next_frame_ms = t + frame_ms;
}

/// Whether a frame may be drawn now: its time has come, the last one's
/// requests are written, and the server has read its shared memory (or
/// `Shm.completion_ms` went by).
pub fn canDraw(w: *const Window) bool {
    if (w.gone or w.conn.wantsWrite()) return false;
    const t = Connection.now();
    if (w.shm) |s| if (s.waiting(t)) return false;
    return t >= w.next_frame_ms;
}

/// Waits up to `timeout_ms` (null: forever, cut to the next frame's
/// time) for the server, `wake_fd`, `watch_fds`, `app_fds` or the wall
/// timer, and handles what the server sent. False on timeout.
pub fn wait(w: *Window, timeout_ms: ?i32) Error!bool {
    const timer = 2 + max_watched;
    const app = timer + 1;
    var all: [app + max_app_fds]linux.pollfd = undefined;
    const fds = all[0 .. app + @min(w.app_fds_len, max_app_fds)];
    @memcpy(fds[app..], w.app_fds[0 .. fds.len - app]);
    fds[0] = .{ .fd = w.conn.fd, .events = if (w.conn.wantsWrite()) linux.POLL.IN | linux.POLL.OUT else linux.POLL.IN, .revents = 0 };
    fds[1] = .{ .fd = w.wake_fd, .events = linux.POLL.IN, .revents = 0 };
    for (fds[2..timer], w.watch_fds) |*f, fd| f.* = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
    fds[timer] = .{ .fd = w.wall.fd, .events = linux.POLL.IN, .revents = 0 };
    var timeout: i32 = timeout_ms orelse -1;
    const t = Connection.now();
    var due = w.next_frame_ms;
    if (w.shm) |s| if (s.waiting(t)) {
        due = @max(due, s.since + present_.Shm.completion_ms);
    };
    const left = due - t;
    if (left > 0) {
        const soon: i32 = @intCast(@min(left, std.math.maxInt(i32)));
        timeout = if (timeout < 0) soon else @min(timeout, soon);
    }
    // Messages read last turn and not handled yet: no waiting.
    if (w.conn.ready()) timeout = 0;
    while (true) {
        const rc = linux.poll(fds.ptr, fds.len, timeout);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
    if (fds[0].revents & linux.POLL.OUT != 0) try w.conn.flush();
    const readable = fds[0].revents & ~@as(i16, linux.POLL.OUT) != 0 or w.conn.ready();
    if (readable) try w.dispatch();
    if (w.owed and w.drawn and !w.gone and !w.conn.wantsWrite()) {
        // The server read what was queued: the whole frame, now.
        w.owed = false;
        _ = try w.put(.{ .x = 0, .y = 0, .width = w.memory_width, .height = w.memory_height });
    }
    var woken = false;
    for (fds[1..]) |f| woken = woken or f.revents != 0;
    return readable or woken;
}

/// Reads what the server sent, without blocking, and handles it: at
/// most `max_reads` reads and `max_messages` messages (the rest next
/// turn: `wait` doesn't block while some are read).
pub fn dispatch(w: *Window) Error!void {
    var handled: usize = 0;
    for (0..max_reads) |_| {
        handled += try w.drain(max_messages - handled);
        if (handled == max_messages or !try w.conn.receive()) break;
    }
    w.pushSize();
}

/// Handles at most `most` whole messages read; how many it did.
fn drain(w: *Window, most: usize) Error!usize {
    var n: usize = 0;
    while (n < most) : (n += 1) {
        const m = try w.conn.next() orelse break;
        switch (m.kind) {
            .event => if (m.bytes.len == 32) try w.handleEvent(m.bytes[0..32]),
            .err => try w.handleError(m.bytes),
            .reply => {}, // nothing waits for one after startup
        }
    }
    return n;
}

/// A `resize` event when the size changed since the last one.
fn pushSize(w: *Window) void {
    const size: Event.Size = .{ .width = w.width, .height = w.height, .scale = 1 };
    if (std.meta.eql(size, w.reported_size)) return;
    w.reported_size = size;
    w.events.push(.{ .resize = size });
}

/// `e` after the size it came after.
fn push(w: *Window, e: Event) void {
    w.pushSize();
    w.events.push(e);
}

fn card32(b: *const [32]u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn card16(b: *const [32]u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

fn handleEvent(w: *Window, b: *const [32]u8) Error!void {
    if (w.shm) |*s| if (s.event(b)) return;
    // The window's own structure only from the server (another client's
    // SendEvent sets the top bit); ClientMessages are always sent ones.
    switch (b[0]) {
        12, 12 | 0x80 => if (card32(b, 4) == w.window and w.drawn) { // Expose: the last frame back
            _ = try w.put(.{ .x = card16(b, 8), .y = card16(b, 10), .width = card16(b, 12), .height = card16(b, 14) });
        },
        22 => if (card32(b, 8) == w.window) { // ConfigureNotify
            w.width = std.math.clamp(card16(b, 20), 1, max_pixels);
            w.height = std.math.clamp(card16(b, 22), 1, max_pixels);
            w.restore_width = w.width;
            w.restore_height = w.height;
        },
        17 => if (card32(b, 8) == w.window and !w.gone) { // DestroyNotify
            w.gone = true;
            w.push(.close);
        },
        33, 33 | 0x80 => if (card32(b, 4) == w.window and b[1] == 32 and card32(b, 8) == w.atoms.wm_protocols) { // ClientMessage
            const what = card32(b, 12);
            if (what == w.atoms.wm_delete_window) w.push(.close);
            if (what == w.atoms.net_wm_ping) try w.pong(b);
        },
        else => {},
    }
}

/// Answers _NET_WM_PING: the message back to the root, its window the
/// root (EWMH § _NET_WM_PING).
fn pong(w: *Window, b: *const [32]u8) Error!void {
    var buf: [44]u8 = undefined;
    var r = wire.Writer.begin(&buf, 25, 0); // SendEvent, propagate no
    r.card32(w.root);
    r.card32(SubstructureNotifyMask | SubstructureRedirectMask);
    var back = b.*;
    back[0] = 33;
    std.mem.writeInt(u32, back[4..8], w.root, .little);
    r.bytes(&back);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
}

fn handleError(w: *Window, b: []const u8) Error!void {
    if (w.shm) |*s| {
        const was = s.broken;
        if (s.failed(b)) {
            if (!was and w.drawn) {
                // What shared memory didn't show, in strips now.
                w.stale = true;
                _ = try w.put(.{ .x = 0, .y = 0, .width = w.memory_width, .height = w.memory_height });
            }
            return;
        }
    }
    if (w.logged.isSet(b[1])) return;
    w.logged.set(b[1]);
    log.warn("X error {d} for request {d}.{d}", .{ b[1], b[10], std.mem.readInt(u16, b[8..10], .little) });
}

const testing = std.testing;
const test_server = @import("test_server.zig");
const Fake = test_server.Fake;

/// A window on the fake server (test-only).
fn openOn(f: *Fake) !Window {
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    return open(testing.allocator, c, "Hello");
}

/// The string data of a ChangeProperty request.
/// The last ChangeProperty of `atom`'s data (its first bytes), copied
/// into `buf`.
fn propertyData(f: *Fake, atom: u32, buf: *[test_server.Request.kept]u8) []const u8 {
    const r = findProperty(f, atom) orelse return "";
    const n = @min(r.card32(20) * (r.bytes[16] / 8), test_server.Request.kept - 24);
    @memcpy(buf[0..n], r.bytes[24..][0..n]);
    return buf[0..n];
}

fn findProperty(f: *Fake, atom: u32) ?test_server.Request {
    var reqs: [256]test_server.Request = undefined;
    var found: ?test_server.Request = null;
    for (f.requests(&reqs)) |r| if (r.opcode == 18 and r.card32(8) == atom) {
        found = r;
    };
    return found;
}

test "x11: open creates the window with ICCCM and EWMH properties, and maps it only at the first frame" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    var pb: [test_server.Request.kept]u8 = undefined;
    try w.setAppId("org.example.Hello");
    try f.waitCount(18, null, 9);
    const cw = f.nth(1, null, 0).?;
    try testing.expectEqual(w.window, cw.card32(4));
    try testing.expectEqual(0x100, cw.card32(8)); // the root
    try testing.expectEqual(0x811, cw.card32(28)); // back-pixmap, bit gravity, event mask
    try testing.expectEqual(ExposureMask | StructureNotifyMask, cw.card32(40));
    try testing.expectEqual(0, f.count(8, null)); // not mapped
    try testing.expectEqualStrings("Hello", propertyData(f, p.wm_name, &pb));
    try testing.expectEqualStrings("Hello", propertyData(f, f.atom("_NET_WM_NAME"), &pb));
    try testing.expectEqualStrings("org.example.Hello\x00org.example.Hello\x00", propertyData(f, p.wm_class, &pb));
    const protocols = propertyData(f, f.atom("WM_PROTOCOLS"), &pb);
    try testing.expectEqual(f.atom("WM_DELETE_WINDOW"), std.mem.readInt(u32, protocols[0..4], .little));
    try testing.expectEqual(f.atom("_NET_WM_PING"), std.mem.readInt(u32, protocols[4..8], .little));
    const pid = propertyData(f, f.atom("_NET_WM_PID"), &pb);
    try testing.expectEqual(@as(u32, @intCast(linux.getpid())), std.mem.readInt(u32, pid[0..4], .little));
    try testing.expect(findProperty(f, p.wm_client_machine) != null);
    try testing.expectEqual(f.atom("_NET_WM_WINDOW_TYPE_NORMAL"), std.mem.readInt(u32, propertyData(f, f.atom("_NET_WM_WINDOW_TYPE"), &pb)[0..4], .little));
    try testing.expectEqual(Event{ .resize = .{ .width = 800, .height = 600, .scale = 1 } }, w.nextEvent().?);
    try testing.expectError(error.InvalidAppId, w.setAppId("no spaces allowed"));

    // The first frame maps it, after WM_CLASS.
    const px = try w.frame();
    try w.present(px, null);
    try f.waitCount(8, null, 1);
    try testing.expect(f.nth(8, null, 0).?.seq > findProperty(f, p.wm_class).?.seq);
    const second = try w.frame();
    try testing.expect(!w.canDraw()); // paced: shared memory read, and a frame's time
    w.next_frame_ms = 0;
    w.shm.?.pending = 0;
    try w.present(second, &.{.{ .x = 0, .y = 0, .width = 1, .height = 1 }});
    try testing.expectEqual(1, f.count(8, null)); // once
}

test "x11: open fails cleanly part way, and out of memory anywhere leaks nothing" {
    {
        const f = try Fake.start(.{ .atom_zero = true });
        defer f.stop();
        try testing.expectError(error.Malformed, openOn(f));
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const f = try Fake.start(.{});
            defer f.stop();
            const c = try Connection.open(gpa, f.takeClient(), null, 0, 1000);
            var w = try open(gpa, c, "t");
            defer w.close();
            _ = try w.frame();
        }
    }.run, .{});
}

test "x11: a frame goes through shared memory, and the next waits for its completion" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    const px = try w.frame();
    @memset(px.pixels, 0xff112233);
    try w.present(px, null);
    try f.waitCount(test_server.shm_major, present_.shm_attach_fd, 1);
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 1);
    const put_req = f.nth(test_server.shm_major, present_.shm_put_image, 0).?;
    try testing.expectEqual(800, put_req.card16(20)); // src width
    try testing.expectEqual(600, put_req.card16(22));
    try testing.expectEqual(0, f.count(72, null));
    // The server sees the frame in the memory it was given.
    const shared = linux.mmap(null, 4, .{ .READ = true }, .{ .TYPE = .SHARED }, f.shm_fd, 0);
    defer _ = linux.munmap(@ptrFromInt(shared), 4);
    try testing.expectEqual(0xff112233, @as(*const u32, @ptrFromInt(shared)).*);
    // No frame while the completion hasn't come.
    w.next_frame_ms = 0;
    try testing.expect(!w.canDraw());
    _ = try w.wait(1000);
    try testing.expectEqual(0, w.shm.?.pending);
    try testing.expect(w.canDraw());
    // A damaged area alone after.
    try w.present(px, &.{.{ .x = 10, .y = 20, .width = 30, .height = 40 }});
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 2);
    const second = f.nth(test_server.shm_major, present_.shm_put_image, 1).?;
    try testing.expectEqual(10, second.card16(16));
    try testing.expectEqual(20, second.card16(18));
    try testing.expectEqual(30, second.card16(20));
    try testing.expectEqual(40, second.card16(22));
}

/// The areas the fake's PutImages covered, as a mask of `width` ×
/// `height` (test-only), each pixel's count.
fn covered(f: *Fake, out: []u8, width: usize) !void {
    @memset(out, 0);
    var reqs: [1024]test_server.Request = undefined;
    for (f.requests(&reqs)) |r| if (r.opcode == 72) {
        const pw = r.card16(12);
        const ph = r.card16(14);
        const x: usize = r.card16(16);
        const y: usize = r.card16(18);
        try testing.expectEqual(24 + pw * ph * 4, r.len);
        for (0..ph) |j| for (0..pw) |i| {
            out[(y + j) * width + x + i] += 1;
        };
    };
}

test "x11: without MIT-SHM, frames go in strips that cover the damage exactly" {
    const f = try Fake.start(.{ .shm = false, .test_setup = .{ .max_request = 4096 / 4 } });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    try testing.expectEqual(null, w.shm);
    try w.setSize(100, 50);
    const px = try w.frame();
    for (px.pixels, 0..) |*q, i| q.* = @intCast(i);
    try w.present(px, null);
    // 4096 bytes a request: 10 rows of 100 pixels each.
    try f.waitCount(72, null, 5);
    var mask: [100 * 50]u8 = undefined;
    try covered(f, &mask, 100);
    for (mask) |m| try testing.expectEqual(1, m);
    try testing.expect(w.canDraw() == false); // paced
    // A damaged area alone, then one past the edge, clipped.
    w.next_frame_ms = 0;
    try w.present(px, &.{ .{ .x = 3, .y = 4, .width = 5, .height = 6 }, .{ .x = 90, .y = 45, .width = 50, .height = 50 } });
    try f.waitCount(72, null, 7);
    try covered(f, &mask, 100);
    for (0..50) |y| for (0..100) |x| {
        const in_a = x >= 3 and x < 8 and y >= 4 and y < 10;
        const in_b = x >= 90 and y >= 45;
        try testing.expectEqual(@as(u8, 1) + @intFromBool(in_a) + @intFromBool(in_b), mask[y * 100 + x]);
    };
    // The pixels as they are in memory.
    const strip = f.nth(72, null, 5).?;
    try testing.expectEqual(4 * 100 + 3, std.mem.readInt(u32, strip.bytes[24..28], .little));
}

test "x11: MIT-SHM before 1.2 (no ShmAttachFd) is as none" {
    const f = try Fake.start(.{ .shm_minor = 1 });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    try testing.expectEqual(null, w.shm);
}

test "x11: a row longer than a request is split in pieces" {
    const f = try Fake.start(.{ .shm = false, .test_setup = .{ .max_request = 4096 / 4 } });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    try w.setSize(2000, 3);
    const px = try w.frame();
    try w.present(px, null);
    // (4096 - 24) / 4 = 1018 pixels a request: two a row.
    try f.waitCount(72, null, 6);
    var mask: [2000 * 3]u8 = undefined;
    try covered(f, &mask, 2000);
    for (mask) |m| try testing.expectEqual(1, m);
    try testing.expectEqual(1018, f.nth(72, null, 0).?.card16(12));
    try testing.expectEqual(982, f.nth(72, null, 1).?.card16(12));
}

test "x11: shared memory refused, the frame goes again in strips and later ones too" {
    const f = try Fake.start(.{ .attach_fails = true });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    const px = try w.frame();
    try w.present(px, null);
    try testing.expect(!w.needsCommit());
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 1);
    // The BadAccess, then the put's BadShmSeg.
    for (0..100) |_| if (w.shm.?.pending > 0) {
        _ = try w.wait(1000);
    };
    try testing.expect(w.shm.?.broken);
    try f.waitCount(72, null, 1); // the whole frame in strips
    w.next_frame_ms = 0;
    try testing.expect(w.canDraw());
    // The next frame whole, though only a corner changed: 8 strips of
    // 81 rows (a request's 256 KiB).
    try f.waitSeq(w.conn.sent);
    const before = f.count(72, null);
    try w.present(try w.frame(), &.{.{ .x = 0, .y = 0, .width = 2, .height = 2 }});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(before + 8, f.count(72, null));
    try testing.expectEqual(1, f.count(test_server.shm_major, present_.shm_put_image));
}

/// An event's 32 bytes (test-only).
fn ev(code: u8, fields: []const struct { usize, u32 }) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = code;
    for (fields) |x| std.mem.writeInt(u32, b[x[0]..][0..4], x[1], .little);
    return b;
}

fn configure(window: u32, width: u16, height: u16) [32]u8 {
    var b = ev(22, &.{ .{ 4, window }, .{ 8, window } });
    std.mem.writeInt(u16, b[20..22], width, .little);
    std.mem.writeInt(u16, b[22..24], height, .little);
    return b;
}

fn expose(window: u32, x: u16, y: u16, width: u16, height: u16) [32]u8 {
    var b = ev(12, &.{.{ 4, window }});
    for ([_]u16{ x, y, width, height }, 0..) |v, i| std.mem.writeInt(u16, b[8 + 2 * i ..][0..2], v, .little);
    return b;
}

test "x11: Expose puts the last frame back where it says" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    _ = w.nextEvent();
    f.send(&expose(w.window, 0, 0, 10, 10)); // before any frame: nothing
    _ = try w.wait(1000);
    _ = try w.frame(); // nor while the first is being drawn
    f.send(&expose(w.window, 0, 0, 10, 10));
    _ = try w.wait(1000);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, f.count(72, null));
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    const strips = f.count(72, null);
    f.send(&expose(w.window, 5, 6, 7, 8));
    _ = try w.wait(1000);
    try f.waitCount(72, null, strips + 1);
    const r = f.nth(72, null, -1).?;
    try testing.expectEqual([4]u16{ 7, 8, 5, 6 }, [4]u16{ r.card16(12), r.card16(14), r.card16(16), r.card16(18) });
    try testing.expectEqual(null, w.nextEvent()); // nothing for the app
}

test "x11: two events in one read: configures coalesced, order kept" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    _ = w.nextEvent();
    f.send(&(configure(w.window, 300, 200) ++ configure(w.window, 310, 210) ++ configure(w.window, 320, 220)));
    _ = try w.wait(1000);
    try testing.expectEqual(Event{ .resize = .{ .width = 320, .height = 220, .scale = 1 } }, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    // Expose and configure: the frame put back as it is in memory, then the size.
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    const strips = f.count(72, null);
    f.send(&(expose(w.window, 0, 0, 5, 5) ++ configure(w.window, 400, 300)));
    _ = try w.wait(1000);
    try f.waitCount(72, null, strips + 1);
    try testing.expectEqual(Event{ .resize = .{ .width = 400, .height = 300, .scale = 1 } }, w.nextEvent().?);
    // A size and a close, in the order they came.
    var del = ev(33, &.{ .{ 4, w.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    del[1] = 32;
    f.send(&(configure(w.window, 500, 400) ++ del));
    _ = try w.wait(1000);
    try testing.expectEqual(Event{ .resize = .{ .width = 500, .height = 400, .scale = 1 } }, w.nextEvent().?);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    f.send(&(del ++ configure(w.window, 600, 500)));
    _ = try w.wait(1000);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    try testing.expectEqual(Event{ .resize = .{ .width = 600, .height = 500, .scale = 1 } }, w.nextEvent().?);
    // Sizes clamped; another window's ignored.
    f.send(&(configure(w.window, 0, 0xffff) ++ configure(w.window + 1, 9, 9)));
    _ = try w.wait(1000);
    try testing.expectEqual(Event{ .resize = .{ .width = 1, .height = max_pixels, .scale = 1 } }, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
}

test "x11: WM_DELETE_WINDOW closes, _NET_WM_PING is answered to the root, others ignored" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    _ = w.nextEvent();
    var ping = ev(33, &.{ .{ 4, w.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("_NET_WM_PING") }, .{ 16, 1234 }, .{ 20, w.window } });
    ping[1] = 32;
    ping[0] |= 0x80; // sent by the window manager
    f.send(&ping);
    _ = try w.wait(1000);
    try f.waitCount(25, null, 1);
    const r = f.nth(25, null, 0).?;
    try testing.expectEqual(0x100, r.card32(4)); // to the root
    try testing.expectEqual(SubstructureNotifyMask | SubstructureRedirectMask, r.card32(8));
    try testing.expectEqual(33, r.bytes[12]);
    try testing.expectEqual(0x100, r.card32(16)); // its window the root
    try testing.expectEqual(1234, r.card32(28)); // the timestamp kept
    try testing.expectEqual(null, w.nextEvent());
    // Another protocol, format 8, another window, another type: nothing.
    var other = ev(33, &.{ .{ 4, w.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, 77 } });
    other[1] = 32;
    var format8 = ev(33, &.{ .{ 4, w.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    format8[1] = 8;
    var elsewhere = ev(33, &.{ .{ 4, w.window + 5 }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    elsewhere[1] = 32;
    var typed = ev(33, &.{ .{ 4, w.window }, .{ 8, 99 }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    typed[1] = 32;
    f.send(&(other ++ format8 ++ elsewhere ++ typed));
    _ = try w.wait(1000);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expectEqual(1, f.count(25, null));
}

test "x11: DestroyNotify ends the window: a close, no more frames" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    _ = w.nextEvent();
    f.send(&ev(17, &.{ .{ 4, w.window + 3 }, .{ 8, w.window + 3 } })); // another's
    _ = try w.wait(1000);
    try testing.expectEqual(null, w.nextEvent());
    f.send(&(ev(17, &.{ .{ 4, w.window }, .{ 8, w.window } }) ++ ev(17, &.{ .{ 4, w.window }, .{ 8, w.window } })));
    _ = try w.wait(1000);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expect(w.gone and !w.canDraw());
}

test "x11: titles cut on a character; WM_NORMAL_HINTS carry the size asked and the limits" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    var pb: [test_server.Request.kept]u8 = undefined;
    var long: [max_title + 1]u8 = @splat('a');
    @memcpy(long[max_title - 1 ..][0..2], "é");
    try w.setTitle(&long);
    try f.waitCount(18, null, 10);
    try testing.expectEqual(max_title - 1, findProperty(f, p.wm_name).?.card32(20));

    try w.setLimits(.{ .min_width = 200, .min_height = 100 });
    try w.setSize(640, 480);
    try testing.expectEqual(640, w.width);
    _ = w.nextEvent();
    try testing.expectEqual(Event{ .resize = .{ .width = 640, .height = 480, .scale = 1 } }, w.nextEvent().?);
    try f.waitCount(12, null, 1);
    const cfg = f.nth(12, null, 0).?;
    try testing.expectEqual(0xc, cfg.card16(8));
    try testing.expectEqual([2]u32{ 640, 480 }, [2]u32{ cfg.card32(12), cfg.card32(16) });
    var hints = propertyData(f, p.wm_normal_hints, &pb);
    try testing.expectEqual(18 * 4, hints.len);
    try testing.expectEqual(2 | 8 | 16, std.mem.readInt(u32, hints[0..4], .little));
    try testing.expectEqual(640, std.mem.readInt(u32, hints[12..16], .little));
    try testing.expectEqual(200, std.mem.readInt(u32, hints[20..24], .little));

    // Mapped: asked of the window manager, the size its ConfigureNotify's.
    try w.present(try w.frame(), null);
    try w.setSize(10_000_000, 300);
    try f.waitCount(12, null, 2);
    try testing.expectEqual(max_pixels, f.nth(12, null, 1).?.card32(12));
    try testing.expectEqual(640, w.width);
    try w.setLimits(.{ .max_width = 900 });
    try f.waitCount(18, null, 13);
    hints = propertyData(f, p.wm_normal_hints, &pb);
    try testing.expectEqual(2 | 8 | 32, std.mem.readInt(u32, hints[0..4], .little));
    try testing.expectEqual([2]u32{ 900, max_pixels }, [2]u32{ std.mem.readInt(u32, hints[28..32], .little), std.mem.readInt(u32, hints[32..36], .little) });
}

test "x11: a hostile server: errors logged once and passed over, unknown events ignored, a hang-up an error" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    _ = w.nextEvent();
    var err = ev(0, &.{});
    err[1] = 3; // BadWindow
    var unknown = ev(99, &.{});
    unknown[1] = 0xff;
    var reply = ev(1, &.{}); // a reply nobody waits for
    reply[1] = 0;
    const generic = ev(wire.generic_event, &.{.{ 4, 2 }}); // and 8 more bytes
    f.send(&(err ++ err ++ unknown ++ reply ++ generic ++ @as([8]u8, @splat(0xee))));
    _ = try w.wait(1000);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expect(w.logged.isSet(3));
    // A length past what any message has: Malformed.
    const huge = ev(1, &.{.{ 4, 0x1000_0000 }});
    f.send(&huge);
    try testing.expectError(error.Malformed, w.wait(1000));
}

test "x11: the server hanging up is Disconnected" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    f.hangUp();
    try testing.expectError(error.Disconnected, w.wait(1000));
}

test "x11: wait wakes for the wake fd and times out, cut to the next frame's time" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    defer for (sp) |fd| {
        _ = linux.close(fd);
    };
    w.wake_fd = sp[0];
    try testing.expect(!try w.wait(0));
    _ = linux.write(sp[1], "x", 1);
    try testing.expect(try w.wait(1000));
    var b: [1]u8 = undefined;
    _ = linux.read(sp[0], &b, 1);
    // Forever, but a frame is due soon: back by then.
    w.next_frame_ms = Connection.now() + 20;
    const t0 = Connection.now();
    try testing.expect(!try w.wait(null));
    try testing.expect(Connection.now() - t0 < 1000);
}

test "x11: a server that stops reading never blocks the frame loop; what's queued goes once it reads" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    _ = w.nextEvent();
    try w.setSize(2000, 1000); // 8 MB a frame: past any socket buffer
    try f.waitSeq(w.conn.sent);
    f.pause(true);
    const wake: linux.fd_t = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
    defer _ = linux.close(wake);
    w.wake_fd = wake;
    const px = try w.frame();
    @memset(px.pixels, 0xff445566);
    const t = Connection.now();
    try w.present(px, null);
    try testing.expect(Connection.now() - t < 1000);
    try testing.expect(w.conn.wantsWrite());
    w.next_frame_ms = 0;
    try testing.expect(!w.canDraw()); // its strips still queued
    // The loop still wakes.
    _ = linux.write(wake, std.mem.asBytes(&@as(u64, 1)), 8);
    try testing.expect(try w.wait(5000));
    try testing.expect(Connection.now() - t < 2000);
    w.wake_fd = -1; // taken (as `Ui.run`'s waker would)
    // Exposes meanwhile don't grow the buffer past its limit: the frame
    // is owed whole instead.
    for (0..4) |_| f.send(&expose(w.window, 0, 0, 2000, 1000));
    const until = Connection.now() + 10_000;
    while (!w.owed and Connection.now() < until) _ = try w.wait(10);
    try testing.expect(w.owed);
    try testing.expect(w.conn.queued() <= w.conn.out_limit);
    f.pause(false);
    while ((w.conn.wantsWrite() or w.owed) and Connection.now() < until) _ = try w.wait(100);
    try testing.expect(!w.owed and !w.conn.wantsWrite());
    try testing.expect(w.canDraw());
    try f.waitSeq(w.conn.sent);
    // Every pixel sent at least once, the last request whole.
    const last = f.nth(72, null, -1).?;
    try testing.expectEqual(f.seq, last.seq);
}

test "x11: DestroyNotify and ConfigureNotify another client sends are ignored" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    _ = w.nextEvent();
    var destroy_ev = ev(17, &.{ .{ 4, w.window }, .{ 8, w.window } });
    destroy_ev[0] |= 0x80;
    var size = configure(w.window, 300, 200);
    size[0] |= 0x80;
    f.send(&(destroy_ev ++ size));
    _ = try w.wait(1000);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expect(!w.gone);
    try testing.expectEqual(800, w.width);
}

test "x11: MIT-SHM that errs or announces impossible numbers is as none, never a failed open" {
    inline for (.{
        test_server.Options{ .shm_query_fails = .extension },
        test_server.Options{ .shm_query_fails = .version },
        test_server.Options{ .shm_announced = .{ 100, test_server.shm_first_event } },
        test_server.Options{ .shm_announced = .{ test_server.shm_major, 40 } },
        test_server.Options{ .shm_announced = .{ test_server.shm_major, 130 } },
    }) |o| {
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        try testing.expectEqual(null, w.shm);
    }
}

test "x11: a ShmCompletion that never comes: after its time the next frame goes whole" {
    const f = try Fake.start(.{ .no_completion = true });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    try w.present(try w.frame(), null);
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 1);
    w.next_frame_ms = 0;
    try testing.expect(!w.canDraw());
    // Another client's (synthetic) completion isn't the server's.
    var fake_done = ev(test_server.shm_first_event | 0x80, &.{.{ 12, w.shm.?.seg }});
    f.send(&fake_done);
    _ = try w.wait(100);
    try testing.expectEqual(1, w.shm.?.pending);
    // `wait` wakes when its time is up.
    const t = Connection.now();
    while (!w.canDraw()) _ = try w.wait(5000);
    try testing.expect(Connection.now() - t >= present_.Shm.completion_ms - 20);
    try testing.expect(Connection.now() - t < present_.Shm.completion_ms + 1000);
    try w.present(try w.frame(), &.{.{ .x = 0, .y = 0, .width = 1, .height = 1 }});
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 2);
    const second = f.nth(test_server.shm_major, present_.shm_put_image, 1).?;
    try testing.expectEqual(800, second.card16(20)); // whole
    try testing.expectEqual(600, second.card16(22));
    try testing.expectEqual(1, w.shm.?.pending);
}

test "x11: a flood of events is handled a turn's worth at a time" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    try w.setSize(4, 4);
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    const before = f.count(72, null);
    var flood: [2 * max_messages * 32]u8 = undefined;
    for (0..2 * max_messages) |i| flood[i * 32 ..][0..32].* = expose(w.window, 0, 0, 1, 1);
    f.send(&flood);
    std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    _ = try w.wait(1000);
    try f.waitSeq(w.conn.sent);
    try testing.expect(f.count(72, null) - before <= max_messages);
    try testing.expect(w.conn.ready()); // the rest next turn, without waiting
    w.next_frame_ms = 0;
    const t = Connection.now();
    var turns: usize = 0;
    while (w.conn.ready() and turns < 10) : (turns += 1) try testing.expect(try w.wait(1000));
    try testing.expect(Connection.now() - t < 500);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2 * max_messages, f.count(72, null) - before);
}

test "x11: ShmAttachFd shares the memory read-only" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    f.flusher = &w.conn;
    defer w.close();
    _ = try w.frame();
    try f.waitCount(test_server.shm_major, present_.shm_attach_fd, 1);
    try testing.expectEqual(1, f.nth(test_server.shm_major, present_.shm_attach_fd, 0).?.bytes[8]);
}

test "x11: openFromEnv reaches the server in its socket dir with the host's cookie" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var host: linux.utsname = undefined;
    _ = linux.uname(&host);
    const name = std.mem.sliceTo(&host.nodename, 0);
    // An Xauthority file: another display's cookie, then ours.
    var xa: std.ArrayList(u8) = .empty;
    defer xa.deinit(testing.allocator);
    for ([_][2][]const u8{ .{ "8", "not-this-one" }, .{ "7", "0123456789abcdef" } }) |e| {
        for ([_][]const u8{ "\x01\x00", name, e[0], auth.name, e[1] }, 0..) |part, k| {
            if (k > 0) try xa.appendSlice(testing.allocator, &.{ @intCast(part.len >> 8), @truncate(part.len) });
            try xa.appendSlice(testing.allocator, part);
        }
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "xauth", .data = xa.items });
    var path_buf: [128]u8 = undefined;
    const xauth = try std.fmt.bufPrint(&path_buf, "{s}/xauth", .{dir});
    const f = try Fake.startAt(.{}, dir, 7);
    defer f.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DISPLAY", ":7");
    try env.put("XAUTHORITY", xauth);
    try env.put("TZ", "UTC");
    var w = try openFromEnvIn(testing.allocator, &env, "t", dir);
    defer w.close();
    try f.waitSetup();
    try testing.expectEqualStrings("0123456789abcdef", f.cookie());
    try testing.expectEqualStrings("UTC", w.zoneEnv().?.get("TZ").?);
    try testing.expectError(error.ConnectionRefused, openFromEnvIn(testing.allocator, &env, "t", "/nonexistent"));
}
