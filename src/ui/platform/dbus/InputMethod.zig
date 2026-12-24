// SPDX-License-Identifier: MIT

//! #937: an input method over D-Bus for an X11 window, as GTK's and Qt's
//! modules speak to fcitx5 and IBus: one input context (IC) per app,
//! keys forwarded to it while a field has the focus, its commits,
//! preedit and given-back keys as the window's events. Preferred over
//! XIM (`x11/xim.zig`) when the environment names fcitx or IBus
//! (`ime.pick`): UTF-8 throughout, no X transport.
//!
//! - fcitx5: the session bus, `org.fcitx.Fcitx5` else (a sandbox)
//!   `org.freedesktop.portal.Fcitx`; `InputMethod1.CreateInputContext`
//!   (`a(ss)` → `oay`), then the IC's `SetCapability` (preedit,
//!   formatted preedit), `FocusIn`/`FocusOut`/`Reset`, `SetCursorRect`
//!   (root pixels), `ProcessKeyEvent` (`uuubu`: keysym, X keycode,
//!   state, release, time → `b`); its signals `CommitString`,
//!   `UpdateFormattedPreedit`, `ForwardKey`.
//! - IBus: in a Flatpak the session bus's `org.freedesktop.portal.IBus`
//!   (`org.freedesktop.IBus.Portal`), else IBus's own bus
//!   (`$IBUS_ADDRESS`, else the file `ime.ibusBusFile` names), whose
//!   daemon is the bus itself; `CreateInputContext` (`s` → `o`), the
//!   IC's `SetCapabilities` (preedit, focus), `SetCursorLocation`,
//!   `ProcessKeyEvent` (`uuu`: keysym, evdev code, state with bit 30
//!   for a release → `b`); its signals `CommitText`,
//!   `UpdatePreeditText`, `HidePreeditText`, `ForwardKeyEvent`.
//!
//! Nothing waits after `open`: keys go out as they come (pipelined),
//! held in order until their answers settle them from the first
//! (answers in any order; an unhandled key, or an error, the app's);
//! signals act as they come. The first key unanswered `answer_ms`: every
//! held key the app's, in order, keys the app's until the IM says
//! anything again, late answers dropped by serial. No IC within
//! `setup_ms`, or an error creating it: the next name, then `failed`
//! (the window starts XIM). Once ready, the service leaving (the bus's
//! `NameOwnerChanged`) or the bus hanging up: the preedit cleared, held
//! keys the app's, keys plain (`gone`); it coming back makes the IC
//! again, the focus and caret sent again.
//!
//! Untrusted: IBus's own bus is taken only when its address file's
//! daemon (`IBUS_DAEMON_PID`) is alive, the socket's peer is this user
//! or root (`SO_PEERCRED`, before a byte is sent: an abstract name
//! anyone may bind) and the server's guid is the address's; replies and
//! signals count only from the unique name that answered
//! `CreateInputContext` (on IBus's own bus: none, or
//! `org.freedesktop.IBus`, which only the daemon, our peer, can be
//! there), errors also from the bus (`org.freedesktop.DBus`), on our
//! IC's path and interface, with their exact signatures; owners only
//! from the bus's `NameOwnerChanged`; text cleaned (`xim.cleanText`),
//! commits cut at `max_commit`, preedit segments at `ime.max_segments`,
//! held keys at `max_held` (past it a key is dropped).
//!
//! Windows taking turns: the old one's preedit cleared, the IC's `Reset`
//! asked with an answer, and what the IM sends until it's answered (a
//! commit of the old field's text) goes to the old window; held keys
//! settle to the window they came from.
//!
//! ponytail: `open` blocks at most `connect_timeout_ms` (before the
//! first frame); IBus's own bus hanging up (`ibus restart`) leaves keys
//! plain until the app starts again (a reconnect on focus-in, once the
//! address file changed, would bring it back); no preedit attributes,
//! surrounding text, lookup tables or `ClientCommitPreedit`; one IC per
//! app; X11 only (Wayland has text-input-v3); a key handed to the app
//! after `answer_ms` that the IM commits text for later is typed twice;
//! a forwarded key is named by its keysym alone; the IC's AddMatch is
//! made again each time the service comes back, never removed (one rule
//! per restart); a service gone for good leaves keys plain, XIM not
//! started then (only one never ready falls back); a caret after a
//! focus-in goes at the window's last known place, then where it is
//! once asked; windows switched twice before the first `Reset` is
//! answered send the first's late commits to the second (one window
//! waited on); a `Reset` unanswered `answer_ms` ends the wait.
//!
//! Spec: https://dbus.freedesktop.org/doc/dbus-specification.html;
//! fcitx5's dbusfrontend and fcitx5-gtk's fcitxgclient.c; IBus's
//! ibusinputcontext.c, ibusimcontext.c and portal/portal.c. Linux only.

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("Connection.zig");
const address = @import("address.zig");
const auth = @import("auth.zig");
const x11 = @import("../x11/Connection.zig");
const wire = @import("wire.zig");
const ime = @import("ime.zig");
const files = @import("../wayland/files.zig");
const Event = @import("../event.zig").Event;
const log = std.log.scoped(.dbus);

const InputMethod = @This();

/// Where the IC is: `creating` (`CreateInputContext` on its way),
/// `ready`, `gone` (it was ready, the service or bus went: keys plain),
/// `failed` (never ready: the window uses XIM).
pub const State = enum { creating, ready, gone, failed };

/// A framework's names: the bus names tried in turn, the object and
/// interface making ICs, the ICs' interface; `own_bus`: IBus's daemon
/// is the bus.
pub const Service = struct {
    kind: ime.Kind,
    names: []const []const u8,
    path: []const u8,
    interface: []const u8,
    ic_interface: []const u8,
    own_bus: bool = false,
};

pub const fcitx: Service = .{
    .kind = .fcitx,
    .names = &.{ "org.fcitx.Fcitx5", "org.freedesktop.portal.Fcitx" },
    .path = "/org/freedesktop/portal/inputmethod",
    .interface = "org.fcitx.Fcitx.InputMethod1",
    .ic_interface = "org.fcitx.Fcitx.InputContext1",
};
pub const ibus_portal: Service = .{
    .kind = .ibus,
    .names = &.{"org.freedesktop.portal.IBus"},
    .path = "/org/freedesktop/IBus",
    .interface = "org.freedesktop.IBus.Portal",
    .ic_interface = "org.freedesktop.IBus.InputContext",
};
pub const ibus: Service = .{
    .kind = .ibus,
    .names = &.{"org.freedesktop.IBus"},
    .path = "/org/freedesktop/IBus",
    .interface = "org.freedesktop.IBus",
    .ic_interface = "org.freedesktop.IBus.InputContext",
    .own_bus = true,
};

/// How long connecting and saying Hello may take, at `open`.
pub const connect_timeout_ms = 500;
/// How long the IC may take to be made.
pub const setup_ms = 2000;
/// How long a key may wait for its answer.
pub const answer_ms = 1000;
/// The most keys held for answers.
pub const max_held = 64;
/// #949 review: the most focus switches whose `Reset` waits at once
/// (more: the oldest's answers go to the window after it).
pub const max_leaves = 8;
/// The most UTF-8 a commit gives the app.
pub const max_commit = 4096;
/// The most UTF-8 a preedit holds before `Event.Preedit` cuts it.
pub const max_preedit = 1024;
/// The longest IC path taken.
pub const max_path = 255;

/// fcitx's capabilities: preedit (1 << 1), formatted preedit (1 << 4).
pub const fcitx_capabilities: u64 = (1 << 1) | (1 << 4);
/// IBus's: IBUS_CAP_PREEDIT_TEXT | IBUS_CAP_FOCUS.
pub const ibus_capabilities: u32 = 1 | (1 << 3);
/// IBus's release bit in a key's state (IBUS_RELEASE_MASK).
pub const ibus_release: u32 = 1 << 30;

/// What calls need of the window (as `xim.Ctx`).
pub const Ctx = struct {
    /// The monotonic clock (ms).
    now: i64,
    /// The window calling: keys and the focus are its.
    owner: *anyopaque,
    /// A key event handled as if no input method took it, on the window
    /// it came to.
    local: *const fn (*anyopaque, *const [32]u8) void,
    /// A preedit, text or key event for that window.
    push: *const fn (*anyopaque, Event) void,
};

/// A key for the IM: its keysym, X keycode, X state, whether released,
/// its time and the X event itself (the app's if the IM leaves it).
pub const Key = struct { sym: u32, code: u8, state: u16, release: bool, time: u32, raw: [32]u8 };

const Leave = struct { window: ?*anyopaque, serial: u32, at: i64 };

const Held = struct { raw: [32]u8, owner: *anyopaque, serial: u32, at: i64, answer: ?bool = null };

gpa: std.mem.Allocator,
conn: Connection,
service: *const Service,
/// Which of `service.names` is tried (or answered).
name_index: u8 = 0,
state: State = .creating,
ever_ready: bool = false,
/// The bus hung up (or we did): `fd` is -1.
hung: bool = false,
create_serial: u32 = 0,
deadline: i64 = 0,
/// The unique name that made the IC (session bus).
owner_buf: [255]u8 = undefined,
owner_len: u8 = 0,
ic_buf: [max_path]u8 = undefined,
ic_len: u8 = 0,
program_buf: [32]u8 = undefined,
program_len: u8 = 0,
/// What the app wants: the caret (the window's pixels), whether its
/// window has the keyboard, where that window is on the root, which
/// window.
area: ?Event.Area = null,
active: bool = false,
place: ?[2]i32 = null,
target: ?*anyopaque = null,
/// What the IM was told.
focus_sent: bool = false,
focus_target: ?*anyopaque = null,
rect_sent: ?[4]i32 = null,
keys: [max_held]Held = undefined,
keys_len: usize = 0,
/// Keys are the app's until the IM says anything (`answer_ms`).
stalled: bool = false,
preedit_shown: bool = false,
/// IBus's preedit as last updated (shown or not): `ShowPreeditText`
/// shows it again.
ibus_text: [max_preedit]u8 = undefined,
ibus_len: usize = 0,
ibus_caret: ?usize = null,
/// The focus switches whose `Reset` waits, oldest first: the IM's
/// commits and given-back keys go to the first's window (null: it
/// closed, they're dropped) until its `Reset` is answered (#949 review:
/// each its own, so A, B, C before the first answer keeps each window's).
leaves: [max_leaves]Leave = undefined,
leaves_len: usize = 0,
/// A key past `max_held` was dropped: the rest aren't logged.
dropped: bool = false,
/// Events given the app (`poll`, `tick` say whether any were).
pushed: u32 = 0,
/// A stranger's message was logged: the rest aren't.
warned: bool = false,

/// The input method the environment names (`GTK_IM_MODULE`,
/// `QT_IM_MODULE`, `XMODIFIERS`), its bus connected and its IC asked
/// for (`start`); null when none is named or its bus isn't there
/// (logged at info). Blocks at most `connect_timeout_ms`.
pub fn open(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, now: i64) error{OutOfMemory}!?InputMethod {
    const kind = ime.pick(.{ .gtk_im_module = env.get("GTK_IM_MODULE"), .qt_im_module = env.get("QT_IM_MODULE"), .xmodifiers = env.get("XMODIFIERS") }) orelse return null;
    // Before the bus: out of memory then leaves nothing open.
    var program: [32]u8 = undefined;
    const name = try programName(gpa, &program);
    var service: *const Service = &fcitx;
    const conn = switch (kind) {
        .fcitx => Connection.openSession(gpa, env, connect_timeout_ms),
        .ibus => if (linux.errno(linux.access("/.flatpak-info", linux.F_OK)) == .SUCCESS) blk: {
            service = &ibus_portal;
            break :blk Connection.openSession(gpa, env, connect_timeout_ms);
        } else blk: {
            service = &ibus;
            const addr = try ibusAddress(gpa, env) orelse {
                log.info("IBus is named but its bus isn't found: XIM", .{});
                return null;
            };
            defer gpa.free(addr);
            break :blk (openOwnBus(gpa, addr, linux.getuid()) catch |e| break :blk e) orelse return null;
        },
    } catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        log.info("no bus for the input method ({t}): XIM", .{e});
        return null;
    };
    return start(gpa, conn, service, name, now) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        log.info("the input method's bus didn't take our calls ({t}): XIM", .{e});
        return null;
    };
}

/// IBus's own bus address: `$IBUS_ADDRESS`, else the address file's
/// (`$IBUS_ADDRESS_FILE`, else by the Wayland display, then the X
/// display, as `ibus_get_socket_path`). Owned by the caller.
fn ibusAddress(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!?[]u8 {
    if (env.get("IBUS_ADDRESS")) |a| if (a.len > 0 and a.len <= ime.max_address) return try gpa.dupe(u8, a);
    var path_buf: [512]u8 = undefined;
    if (env.get("IBUS_ADDRESS_FILE")) |p| if (p.len > 0 and p.len < path_buf.len) {
        @memcpy(path_buf[0..p.len], p);
        path_buf[p.len] = 0;
        return addressIn(gpa, path_buf[0..p.len :0]);
    };
    const id = (try files.read(gpa, "/var/lib/dbus/machine-id", 256)) orelse (try files.read(gpa, "/etc/machine-id", 256)) orelse return null;
    defer gpa.free(id);
    const base: ime.IbusEnv = .{ .config_home = env.get("XDG_CONFIG_HOME"), .home = env.get("HOME") };
    var displays: [2]?[]const u8 = .{ null, env.get("DISPLAY") };
    // IBus names a Wayland session's file by it: `unix-wayland-0`.
    var wayland: [80]u8 = undefined;
    if (env.get("WAYLAND_DISPLAY")) |wd| if (wd.len > 0) {
        displays[0] = std.fmt.bufPrint(&wayland, ":{s}", .{wd}) catch null;
    };
    for (displays) |d| {
        var e = base;
        e.display = d orelse continue;
        const path = ime.ibusBusFile(path_buf[0 .. path_buf.len - 1], e, id) orelse continue;
        path_buf[path.len] = 0;
        if (try addressIn(gpa, path_buf[0..path.len :0])) |a| return a;
    }
    return null;
}

/// The address in IBus's file at `path`, null when its daemon
/// (`IBUS_DAEMON_PID`) isn't a live process of ours: a file left by an
/// IBus that died names a socket anyone may bind since.
fn addressIn(gpa: std.mem.Allocator, path: [:0]const u8) error{OutOfMemory}!?[]u8 {
    const text = (try files.read(gpa, path, 4096)) orelse return null;
    defer gpa.free(text);
    if (ime.ibusPidOf(text)) |pid| {
        // No such process (ESRCH), or another user's (EPERM): stale.
        if (pid <= 0 or linux.errno(linux.kill(pid, @fromBackingInt(@intCast(0)))) != .SUCCESS) {
            log.info("IBus's address file names a daemon that isn't running: ignored", .{});
            return null;
        }
    }
    return try gpa.dupe(u8, ime.ibusAddressOf(text) orelse return null);
}

/// IBus's own bus at `addr`: connected, its peer checked (root or `uid`)
/// before anything is sent, then the handshake, its guid the address's.
/// Null (logged at info) when either check fails; within
/// `connect_timeout_ms`.
fn openOwnBus(gpa: std.mem.Allocator, addr: []const u8, uid: u32) Connection.OpenError!?Connection {
    const deadline = auth.nowMs() + connect_timeout_ms;
    const sock = try address.connectAddress(addr, connect_timeout_ms);
    if (!x11.peerIs(sock, uid)) {
        _ = linux.close(sock);
        log.info("IBus's bus is another user's: XIM", .{});
        return null;
    }
    var conn = try Connection.fromFd(gpa, sock, @intCast(@max(1, deadline - auth.nowMs())));
    if (!ime.guidsMatch(addr, &conn.guid)) {
        conn.deinit();
        log.info("IBus's bus isn't the server its address names: XIM", .{});
        return null;
    }
    return conn;
}

/// The process's name (`/proc/self/comm`, cleaned), else "zui": what
/// fcitx keys its per-program state by.
fn programName(gpa: std.mem.Allocator, buf: *[32]u8) error{OutOfMemory}![]const u8 {
    const comm = (try files.read(gpa, "/proc/self/comm", 64)) orelse return "zui";
    defer gpa.free(comm);
    var n: usize = 0;
    for (std.mem.trim(u8, comm, " \n")) |c| {
        if (n == buf.len) break;
        if (c > ' ' and c < 0x7f) {
            buf[n] = c;
            n += 1;
        }
    }
    return if (n == 0) "zui" else buf[0..n];
}

/// Takes `conn`, a bus `service` is on: asks for an IC (on the session
/// bus after the AddMatch for its name's owner). Closes `conn` on
/// failure.
pub fn start(gpa: std.mem.Allocator, conn: Connection, service: *const Service, program: []const u8, now: i64) Connection.Error!InputMethod {
    var im: InputMethod = .{ .gpa = gpa, .conn = conn, .service = service };
    errdefer im.conn.deinit();
    const p = program[0..@min(program.len, im.program_buf.len)];
    @memcpy(im.program_buf[0..p.len], p);
    im.program_len = @intCast(p.len);
    try im.create(now, true);
    return im;
}

/// Hangs up.
pub fn deinit(im: *InputMethod) void {
    if (!im.hung) im.conn.deinit();
    im.* = undefined;
}

/// The fd a frame loop waits on; -1 once the bus is gone.
pub fn fd(im: *const InputMethod) linux.fd_t {
    return if (im.hung) -1 else im.conn.fd;
}

/// Whether calls wait to be sent: poll the fd for writing too.
pub fn wantsWrite(im: *const InputMethod) bool {
    return !im.hung and im.conn.wantsWrite();
}

/// Never ready: the window uses XIM (and deinits this).
pub fn failed(im: *const InputMethod) bool {
    return im.state == .failed;
}

/// Whether keys go through the input method now.
pub fn focused(im: *const InputMethod) bool {
    return im.state == .ready and im.focus_sent and !im.stalled;
}

/// The unique name that made the IC; empty before.
pub fn owner(im: *const InputMethod) []const u8 {
    return im.owner_buf[0..im.owner_len];
}

/// The caret (the window's pixels; null: nothing takes text), whether
/// `cx.owner` has the keyboard, and where the window is on the root
/// (null while unknown: the IC focused, its caret sent once known). A
/// window losing the keyboard that isn't the one the IM is for changes
/// nothing; one gaining it takes the IC (`FocusOut`, `Reset`, `FocusIn`
/// when it moves between windows).
pub fn want(im: *InputMethod, cx: Ctx, area: ?Event.Area, active: bool, place: ?[2]i32) error{OutOfMemory}!void {
    if (!active and im.target != null and im.target != cx.owner) return;
    if (im.target) |old| if (old != cx.owner and im.preedit_shown) {
        im.preedit_shown = false;
        im.pushed +%= 1;
        cx.push(old, .{ .preedit = .{} });
    };
    if (im.target != cx.owner) im.ibus_len = 0;
    im.target = cx.owner;
    im.area = area;
    im.active = active;
    im.place = place;
    try im.apply(cx);
}

/// A key from `cx.owner`: true when the IM has it (the app gets it when
/// the IM leaves it), false when it's the app's now.
pub fn key(im: *InputMethod, cx: Ctx, k: Key) error{OutOfMemory}!bool {
    if (!im.focused() or im.focus_target != cx.owner) return false;
    if (im.keys_len == max_held) {
        // ponytail: dropped, not the app's: the IM may still answer the
        // held ones (typed twice, out of order); a queue of the app's
        // keys behind them if 64 in flight is ever reached by a live IM.
        if (!im.dropped) log.info("input method: {d} keys unanswered, one dropped (and any more)", .{max_held});
        im.dropped = true;
        return true;
    }
    const serial = im.sendKey(k) catch |e| {
        try im.lose(cx, e);
        return false;
    };
    im.keys[im.keys_len] = .{ .raw = k.raw, .owner = cx.owner, .serial = serial, .at = cx.now };
    im.keys_len += 1;
    return true;
}

/// A window closing: its held keys dropped; the IM's, if it was for it,
/// let go (nothing pushed to it).
pub fn forget(im: *InputMethod, cx: Ctx) error{OutOfMemory}!void {
    var n: usize = 0;
    for (im.keys[0..im.keys_len]) |k| if (k.owner != cx.owner) {
        im.keys[n] = k;
        n += 1;
    };
    im.keys_len = n;
    for (im.leaves[0..im.leaves_len]) |*l| if (l.window == cx.owner) {
        l.window = null;
    };
    if (im.target == cx.owner) {
        im.preedit_shown = false;
        im.target = null;
        im.area = null;
        im.active = false;
        try im.apply(cx);
    }
    if (im.focus_target != cx.owner) return;
    im.focus_target = null;
    // #949 review: what the IM still sends for its focus (a commit as
    // it went) goes nowhere, not to the next window focused, until a
    // `Reset` asked now is answered.
    if (im.state == .ready and !im.hung) im.leave(cx, null) catch |e| try im.lose(cx, e);
}

/// Reads what came, without blocking. True when the app got events.
pub fn poll(im: *InputMethod, cx: Ctx) error{OutOfMemory}!bool {
    if (im.hung) return false;
    const before = im.pushed;
    var hung_up = false;
    im.conn.receive() catch |e| switch (e) {
        error.Disconnected => hung_up = true,
        else => try im.lose(cx, e),
    };
    // #949 review: a hang-up seen writing waits, as one seen reading,
    // for what came before it to be read.
    if (!im.hung and im.conn.wantsWrite()) im.conn.flush() catch |e| switch (e) {
        error.Disconnected => hung_up = true,
        else => try im.lose(cx, e),
    };
    while (!im.hung) {
        var m = (im.conn.next() catch |e| {
            try im.lose(cx, e);
            break;
        }) orelse break;
        defer m.deinit(im.gpa);
        try im.take(cx, m.message);
    }
    if (hung_up and !im.hung) try im.lose(cx, error.Disconnected);
    return im.pushed != before;
}

/// Each turn: the IC's deadline and the first key's. True when the app
/// got events.
pub fn tick(im: *InputMethod, cx: Ctx) error{OutOfMemory}!bool {
    const before = im.pushed;
    if (im.state == .creating and cx.now >= im.deadline) {
        log.info("input method {s}: no input context made in time", .{im.service.names[im.name_index]});
        try im.createFailed(cx);
    }
    while (im.leaves_len > 0 and cx.now >= im.leaves[0].at + answer_ms) im.dropLeaves(1);
    if (im.keys_len > 0 and cx.now >= im.keys[0].at + answer_ms) {
        log.info("input method {s}: no answer, keys typed without it", .{im.service.names[im.name_index]});
        im.endKeys(cx);
        im.stalled = true;
    }
    return im.pushed != before;
}

/// When `tick` has work (ms from `now`), null for none.
pub fn timeout(im: *const InputMethod, now: i64) ?i64 {
    var due: ?i64 = null;
    if (im.state == .creating) due = im.deadline;
    if (im.leaves_len > 0) {
        const l = im.leaves[0].at + answer_ms;
        due = if (due) |d| @min(d, l) else l;
    }
    if (im.keys_len > 0) {
        const k = im.keys[0].at + answer_ms;
        due = if (due) |d| @min(d, k) else k;
    }
    return if (due) |d| @max(0, d - now) else null;
}

// Messages

fn take(im: *InputMethod, cx: Ctx, m: wire.Message) error{OutOfMemory}!void {
    const h = m.header;
    const f = h.fields;
    switch (h.kind) {
        .method_return, .@"error" => {
            const serial = f.reply_serial orelse return;
            if (im.state == .creating and serial == im.create_serial) return im.created(cx, m);
            // The bus's error for a call of ours (the IM gone: no
            // answer, ServiceUnknown): settles it as unanswered.
            const from_bus = h.kind == .@"error" and std.mem.eql(u8, f.sender orelse "", "org.freedesktop.DBus");
            if (!from_bus and !im.fromIm(f.sender)) return;
            if (!from_bus) im.stalled = false;
            // Answers keep order: those before it are answered too.
            for (im.leaves[0..im.leaves_len], 1..) |l, n| if (l.serial == serial) return im.dropLeaves(n);
            for (im.keys[0..im.keys_len]) |*k| if (k.serial == serial) {
                k.answer = h.kind == .method_return and std.mem.eql(u8, f.signature, "b") and blk: {
                    var r = m.reader();
                    break :blk r.boolean() catch false;
                };
                break;
            };
            im.settle(cx);
        },
        .signal => {
            if (std.mem.eql(u8, f.member orelse "", "NameOwnerChanged") and std.mem.eql(u8, f.interface orelse "", "org.freedesktop.DBus")) {
                if (im.service.own_bus) return;
                if (!std.mem.eql(u8, f.sender orelse "", "org.freedesktop.DBus") or !std.mem.eql(u8, f.signature, "sss")) return;
                var r = m.reader();
                const name = r.string() catch return;
                const old = r.string() catch return;
                const new = r.string() catch return;
                if (!std.mem.eql(u8, name, im.service.names[im.name_index])) return;
                return im.ownerChanged(cx, old, new);
            }
            if (!im.fromIm(f.sender) or im.state != .ready or
                !std.mem.eql(u8, f.path orelse "", im.ic()) or
                !std.mem.eql(u8, f.interface orelse "", im.service.ic_interface))
            {
                if (!im.warned) log.info("input method: a signal not from our input context (from {s}): ignored, and any more", .{f.sender orelse "?"});
                im.warned = true;
                return;
            }
            im.stalled = false;
            im.signal(cx, m) catch {
                log.info("input method: a {s} that doesn't read ({s}): ignored", .{ f.member orelse "?", f.signature });
            };
        },
        else => {},
    }
}

/// Whether `sender` is the IM: the unique name that made the IC; on
/// IBus's own bus none or the daemon's name (only it can be there).
fn fromIm(im: *const InputMethod, sender: ?[]const u8) bool {
    if (im.service.own_bus) return if (sender) |s| std.mem.eql(u8, s, "org.freedesktop.IBus") else true;
    return im.owner_len > 0 and std.mem.eql(u8, sender orelse "", im.owner());
}

/// `CreateInputContext`'s answer.
fn created(im: *InputMethod, cx: Ctx, m: wire.Message) error{OutOfMemory}!void {
    const f = m.header.fields;
    if (m.header.kind == .@"error" and std.mem.eql(u8, f.sender orelse "", "org.freedesktop.DBus")) {
        log.info("input method {s}: {s}", .{ im.service.names[im.name_index], f.error_name orelse "an error" });
        return im.createFailed(cx);
    }
    if (im.service.own_bus) {
        if (!im.fromIm(f.sender)) return;
    } else {
        const s = f.sender orelse return;
        if (s.len == 0 or s[0] != ':' or s.len > im.owner_buf.len or !wire.validBusName(s)) return;
        @memcpy(im.owner_buf[0..s.len], s);
        im.owner_len = @intCast(s.len);
    }
    if (m.header.kind == .@"error") {
        log.info("input method {s}: {s}", .{ im.service.names[im.name_index], f.error_name orelse "an error" });
        return im.createFailed(cx);
    }
    const path = readPath(im.service.kind, m) orelse {
        log.info("input method {s}: CreateInputContext's answer doesn't read", .{im.service.names[im.name_index]});
        return im.createFailed(cx);
    };
    @memcpy(im.ic_buf[0..path.len], path);
    im.ic_len = @intCast(path.len);
    im.state = .ready;
    im.ever_ready = true;
    im.focus_sent = false;
    im.rect_sent = null;
    im.stalled = false;
    im.ready(cx) catch |e| return im.lose(cx, e);
}

fn readPath(kind: ime.Kind, m: wire.Message) ?[]const u8 {
    var r = m.reader();
    if (!std.mem.eql(u8, m.header.fields.signature, if (kind == .fcitx) "oay" else "o")) return null;
    const path = r.objectPath() catch return null;
    if (kind == .fcitx) _ = r.bytes() catch return null;
    return if (path.len <= max_path) path else null;
}

/// The IC made: its capabilities, the AddMatch for its signals (on the
/// session bus), the focus and caret as wanted.
fn ready(im: *InputMethod, cx: Ctx) (Connection.Error || error{OutOfMemory})!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(im.gpa);
    var w: wire.Writer = .init(im.gpa, &body);
    switch (im.service.kind) {
        .fcitx => {
            try w.uint64(fcitx_capabilities);
            _ = try im.icCall("SetCapability", "t", body.items);
        },
        .ibus => {
            try w.uint32(ibus_capabilities);
            _ = try im.icCall("SetCapabilities", "u", body.items);
        },
    }
    if (!im.service.own_bus) {
        var rule: [600]u8 = undefined;
        _ = try im.busCall("AddMatch", std.fmt.bufPrint(&rule, "type='signal',sender='{s}',path='{s}',interface='{s}'", .{ im.owner(), im.ic(), im.service.ic_interface }) catch unreachable);
    }
    try im.apply(cx);
}

/// No IC from this name: the next, else `failed` (never ready) or
/// `gone`.
fn createFailed(im: *InputMethod, cx: Ctx) error{OutOfMemory}!void {
    if (im.ever_ready) {
        im.state = .gone;
        return;
    }
    if (im.name_index + 1 < im.service.names.len) {
        im.name_index += 1;
        im.owner_len = 0;
        im.create(cx.now, true) catch |e| try im.lose(cx, e);
        return;
    }
    log.info("no input method answers: XIM", .{});
    im.state = .failed;
}

/// The service's owner changed: gone when it left, the IC made again
/// when it came.
fn ownerChanged(im: *InputMethod, cx: Ctx, old: []const u8, new: []const u8) error{OutOfMemory}!void {
    // Left, or handed straight to another (`replace`): gone, then back.
    if (im.state == .ready and std.mem.eql(u8, old, im.owner())) {
        log.info("input method {s} left: keys typed without it", .{im.service.names[im.name_index]});
        im.endKeys(cx);
        im.forgetPreedit(cx);
        im.endLeave();
        im.state = .gone;
        im.focus_sent = false;
        im.owner_len = 0;
    }
    if (new.len == 0 or im.state != .gone) return;
    im.owner_len = 0;
    im.create(cx.now, false) catch |e| try im.lose(cx, e);
}

/// One of the IC's signals.
fn signal(im: *InputMethod, cx: Ctx, m: wire.Message) wire.Error!void {
    const member = m.header.fields.member orelse return;
    const sig = m.header.fields.signature;
    var buf: [max_commit]u8 = undefined;
    switch (im.service.kind) {
        .fcitx => if (std.mem.eql(u8, member, "CommitString")) {
            if (!std.mem.eql(u8, sig, "s")) return error.Malformed;
            var r = m.reader();
            im.commit(cx, @import("../x11/xim.zig").cleanText(try r.string(), &buf));
        } else if (std.mem.eql(u8, member, "UpdateFormattedPreedit")) {
            im.preedit(cx, try ime.fcitxPreedit(m, buf[0..max_preedit]));
        } else if (std.mem.eql(u8, member, "ForwardKey")) {
            if (!std.mem.eql(u8, sig, "uub")) return error.Malformed;
            var r = m.reader();
            const sym = try r.uint32();
            const state = try r.uint32();
            im.forward(cx, ime.forwarded(sym, 0, state, try r.boolean()));
        },
        .ibus => if (std.mem.eql(u8, member, "CommitText")) {
            im.commit(cx, try ime.ibusCommit(m, &buf));
        } else if (std.mem.eql(u8, member, "UpdatePreeditText")) {
            const p = try ime.ibusPreedit(m, buf[0..max_preedit]);
            @memcpy(im.ibus_text[0..p.text.len], p.text);
            im.ibus_len = p.text.len;
            im.ibus_caret = p.caret;
            if (p.visible) im.preedit(cx, p) else im.clearPreedit(cx);
        } else if (std.mem.eql(u8, member, "ShowPreeditText")) {
            if (sig.len != 0) return error.Malformed;
            im.preedit(cx, .{ .text = im.ibus_text[0..im.ibus_len], .caret = im.ibus_caret });
        } else if (std.mem.eql(u8, member, "HidePreeditText")) {
            if (sig.len != 0) return error.Malformed;
            im.clearPreedit(cx);
        } else if (std.mem.eql(u8, member, "ForwardKeyEvent")) {
            if (!std.mem.eql(u8, sig, "uuu")) return error.Malformed;
            var r = m.reader();
            const sym = try r.uint32();
            const code = try r.uint32();
            const state = try r.uint32();
            im.forward(cx, ime.forwarded(sym, code, state & ~ibus_release, state & ibus_release != 0));
        },
    }
}

fn commit(im: *InputMethod, cx: Ctx, text: []const u8) void {
    if (text.len == 0) return;
    if (im.leaves_len == 0) im.clearPreedit(cx);
    var i: usize = 0;
    while (i < text.len) {
        var n = @min(text.len - i, Event.Text.max_text);
        while (i + n < text.len and text[i + n] & 0xc0 == 0x80) n -= 1;
        im.pushOut(cx, .{ .text = .init(text[i..][0..n]) });
        i += n;
    }
}

/// A preedit for the window the IM is for; while the old one's `Reset`
/// waits, the old field's: dropped (its preedit was cleared).
/// None while nothing takes text (`live`).
fn preedit(im: *InputMethod, cx: Ctx, p: ime.Preedit) void {
    if (im.leaves_len > 0 or !im.live()) return;
    if (p.text.len == 0 and !im.preedit_shown) return;
    im.preedit_shown = p.text.len > 0;
    im.push(cx, .{ .preedit = .init(p.text, p.caret) });
}

fn clearPreedit(im: *InputMethod, cx: Ctx) void {
    if (!im.preedit_shown) return;
    im.preedit_shown = false;
    im.push(cx, .{ .preedit = .{} });
}

/// The preedit cleared and IBus's forgotten: the focus left.
fn forgetPreedit(im: *InputMethod, cx: Ctx) void {
    im.clearPreedit(cx);
    im.ibus_len = 0;
}

fn forward(im: *InputMethod, cx: Ctx, f: ime.Forwarded) void {
    im.pushOut(cx, .{ .key = f.key });
    if (f.text) |t| im.pushOut(cx, .{ .text = t });
}

/// To the window the IM is for, if any.
fn push(im: *InputMethod, cx: Ctx, e: Event) void {
    const t = im.target orelse return;
    im.pushed +%= 1;
    cx.push(t, e);
}

/// A commit or given-back key: to the window the focus left while its
/// `Reset` waits (none once it closed), else as `push` while something
/// takes text (#949 review: a late one after the focus went to a
/// password field, or nowhere, dropped).
fn pushOut(im: *InputMethod, cx: Ctx, e: Event) void {
    if (im.leaves_len == 0) {
        if (im.live()) im.push(cx, e);
        return;
    }
    const t = im.leaves[0].window orelse return;
    im.pushed +%= 1;
    cx.push(t, e);
}

/// The IM told the focus is in the window it's for.
fn live(im: *const InputMethod) bool {
    return im.focus_sent and im.focus_target == im.target;
}

/// The first `n` switches' `Reset`s answered (or given up on).
fn dropLeaves(im: *InputMethod, n: usize) void {
    std.mem.copyForwards(Leave, im.leaves[0 .. im.leaves_len - n], im.leaves[n..im.leaves_len]);
    im.leaves_len -= n;
}

fn endLeave(im: *InputMethod) void {
    im.leaves_len = 0;
}

/// Answered keys from the first: those the IM left the app's.
fn settle(im: *InputMethod, cx: Ctx) void {
    var n: usize = 0;
    while (n < im.keys_len) : (n += 1) {
        const k = im.keys[n];
        const handled = k.answer orelse break;
        if (!handled) {
            im.pushed +%= 1;
            cx.local(k.owner, &k.raw);
        }
    }
    std.mem.copyForwards(Held, im.keys[0 .. im.keys_len - n], im.keys[n..im.keys_len]);
    im.keys_len -= n;
}

/// Every held key the IM hasn't taken the app's, in order.
fn endKeys(im: *InputMethod, cx: Ctx) void {
    const n = im.keys_len;
    im.keys_len = 0;
    for (im.keys[0..n]) |k| if (!(k.answer orelse false)) {
        im.pushed +%= 1;
        cx.local(k.owner, &k.raw);
    };
}

/// The focus and caret as wanted, told the IM.
fn apply(im: *InputMethod, cx: Ctx) error{OutOfMemory}!void {
    if (im.state != .ready) return;
    im.applyCalls(cx) catch |e| try im.lose(cx, e);
}

fn applyCalls(im: *InputMethod, cx: Ctx) (Connection.Error || error{OutOfMemory})!void {
    const on = im.active and im.area != null and im.target != null;
    if (im.focus_sent and (!on or im.focus_target != im.target)) {
        // Held keys stay: their answers settle them to their window.
        if (im.focus_target == im.target) im.forgetPreedit(cx);
        _ = try im.icCall("FocusOut", "", "");
        im.focus_sent = false;
    }
    if (!on) return;
    if (!im.focus_sent) {
        if (im.focus_target != null and im.focus_target != im.target) {
            // What answers the old focus (its commit) is the old
            // window's until this is answered (messages keep order).
            try im.leave(cx, im.focus_target);
        }
        _ = try im.icCall("FocusIn", "", "");
        im.focus_sent = true;
        im.focus_target = im.target;
        im.rect_sent = null;
    }
    const a = im.area.?;
    const at = im.place orelse return;
    const rect: [4]i32 = .{ toInt(a.x) +| at[0], toInt(a.y) +| at[1], toInt(a.w), toInt(a.h) };
    if (im.rect_sent) |s| if (std.mem.eql(i32, &s, &rect)) return;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(im.gpa);
    var w: wire.Writer = .init(im.gpa, &body);
    for (rect) |v| try w.int32(v);
    _ = try im.icCall(if (im.service.kind == .fcitx) "SetCursorRect" else "SetCursorLocation", "iiii", body.items);
    im.rect_sent = rect;
}

/// A `Reset` asked: until it's answered what the IM sends is
/// `window`'s (null: nobody's).
fn leave(im: *InputMethod, cx: Ctx, window: ?*anyopaque) (Connection.Error || error{OutOfMemory})!void {
    const serial = try im.icCallReply("Reset", "", "");
    // ponytail: past max_leaves the oldest's answers go to the window
    // after it; a queue as long as max_held if a live IM is ever that
    // slow.
    if (im.leaves_len == max_leaves) im.dropLeaves(1);
    im.leaves[im.leaves_len] = .{ .window = window, .serial = serial, .at = cx.now };
    im.leaves_len += 1;
}

fn toInt(v: f32) i32 {
    if (!(v == v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

fn sendKey(im: *InputMethod, k: Key) (Connection.Error || error{OutOfMemory})!u32 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(im.gpa);
    var w: wire.Writer = .init(im.gpa, &body);
    try w.uint32(k.sym);
    switch (im.service.kind) {
        .fcitx => {
            try w.uint32(k.code);
            try w.uint32(k.state);
            try w.boolean(k.release);
            try w.uint32(k.time);
            return im.icCallReply("ProcessKeyEvent", "uuubu", body.items);
        },
        .ibus => {
            try w.uint32(k.code -| 8);
            try w.uint32(@as(u32, k.state) | if (k.release) ibus_release else 0);
            return im.icCallReply("ProcessKeyEvent", "uuu", body.items);
        },
    }
}

fn ic(im: *const InputMethod) []const u8 {
    return im.ic_buf[0..im.ic_len];
}

/// The IC's own calls go to the name that made it.
fn destination(im: *const InputMethod) []const u8 {
    return if (im.service.own_bus) im.service.names[0] else im.owner();
}

/// A call to the IC whose answer isn't wanted.
fn icCall(im: *InputMethod, member: []const u8, sig: []const u8, bytes: []const u8) Connection.Error!u32 {
    return im.conn.call(.{ .destination = im.destination(), .path = im.ic(), .interface = im.service.ic_interface, .member = member, .flags = .{ .no_reply_expected = true } }, .{ .signature = sig, .bytes = bytes });
}

fn icCallReply(im: *InputMethod, member: []const u8, sig: []const u8, bytes: []const u8) Connection.Error!u32 {
    return im.conn.call(.{ .destination = im.destination(), .path = im.ic(), .interface = im.service.ic_interface, .member = member }, .{ .signature = sig, .bytes = bytes });
}

/// Asks for an IC from the name tried (on the session bus after the
/// AddMatch for its owner, when `watch`).
fn create(im: *InputMethod, now: i64, watch: bool) (Connection.Error || error{OutOfMemory})!void {
    const name = im.service.names[im.name_index];
    if (watch and !im.service.own_bus) {
        var rule: [256]u8 = undefined;
        _ = try im.busCall("AddMatch", std.fmt.bufPrint(&rule, "type='signal',sender='org.freedesktop.DBus',path='/org/freedesktop/DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='{s}'", .{name}) catch unreachable);
    }
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(im.gpa);
    var w: wire.Writer = .init(im.gpa, &body);
    const program = im.program_buf[0..im.program_len];
    switch (im.service.kind) {
        .fcitx => {
            const a = try w.beginArray('(');
            for ([_][2][]const u8{ .{ "program", program }, .{ "display", "x11:" } }) |kv| {
                try w.structure();
                try w.string(kv[0]);
                try w.string(kv[1]);
            }
            try w.endArray(a);
        },
        .ibus => try w.string(program),
    }
    im.create_serial = try im.conn.call(.{ .destination = name, .path = im.service.path, .interface = im.service.interface, .member = "CreateInputContext" }, .{ .signature = if (im.service.kind == .fcitx) "a(ss)" else "s", .bytes = body.items });
    im.state = .creating;
    im.deadline = now + setup_ms;
}

fn busCall(im: *InputMethod, member: []const u8, arg: []const u8) (Connection.Error || error{OutOfMemory})!u32 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(im.gpa);
    var w: wire.Writer = .init(im.gpa, &body);
    try w.string(arg);
    return im.conn.call(.{ .destination = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = member, .flags = .{ .no_reply_expected = true } }, .{ .signature = "s", .bytes = body.items });
}

/// The bus is gone or can't be trusted: hang up (logged at info); keys
/// plain from then on.
fn lose(im: *InputMethod, cx: Ctx, e: anyerror) error{OutOfMemory}!void {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    log.info("the input method's bus is gone ({t}): keys typed without it", .{e});
    im.endKeys(cx);
    im.forgetPreedit(cx);
    im.endLeave();
    im.state = if (im.ever_ready) .gone else .failed;
    im.focus_sent = false;
    if (!im.hung) im.conn.deinit();
    im.hung = true;
}

// Tests

const testing = std.testing;
const test_bus = @import("test_bus.zig");

/// A window, as the IM sees it: what it was given, as lines.
const Rec = struct {
    buf: [8192]u8 = undefined,
    len: usize = 0,

    fn cx(r: *Rec, now: i64) Ctx {
        return .{ .now = now, .owner = r, .local = local, .push = pushed_ };
    }

    fn print(r: *Rec, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(r.buf[r.len..], fmt, args) catch return;
        r.len += s.len;
    }

    fn local(owner_: *anyopaque, raw: *const [32]u8) void {
        const r: *Rec = @ptrCast(@alignCast(owner_));
        r.print("local {d}{s}\n", .{ raw[1], if (raw[0] == 3) " up" else "" });
    }

    fn pushed_(owner_: *anyopaque, e: Event) void {
        const r: *Rec = @ptrCast(@alignCast(owner_));
        switch (e) {
            .text => |t| r.print("text {s}\n", .{t.slice()}),
            .preedit => |p| r.print("preedit {s}|{?d}\n", .{ p.slice(), p.cursor }),
            .key => |k| r.print("key {t} {d}{s}{s}\n", .{ k.sym, k.code, if (k.pressed) "" else " up", if (k.mods.shift) " shift" else "" }),
            else => r.print("other\n", .{}),
        }
    }

    /// What came since the last look.
    fn take(r: *Rec) []const u8 {
        defer r.len = 0;
        return r.buf[0..r.len];
    }
};

fn testKey(code: u8, sym: u32, release: bool) Key {
    var raw: [32]u8 = @splat(0);
    raw[0] = if (release) 3 else 2;
    raw[1] = code;
    return .{ .sym = sym, .code = code, .state = 1, .release = release, .time = 1000 + @as(u32, code), .raw = raw };
}

const caret_area: Event.Area = .{ .x = 100.4, .y = 200, .w = 2, .h = 18 };
pub const ic_path = "/org/freedesktop/portal/inputcontext/7";
const ibus_ic = "/org/freedesktop/IBus/InputContext_3";

/// The IM on one end of a socket pair, the bus on the other: the test
/// plays the bus and the IM, setting senders as the bus does.
/// Test-only: an input method on a socket pair, the bus's end beside
/// it (`ready`: fcitx's handshake done), for the X11 window's tests.
pub const TestPair = Pair;

const Pair = struct {
    im: InputMethod,
    bus: Connection,
    gpa: std.mem.Allocator,
    serial: u32 = 100,

    pub fn init(gpa: std.mem.Allocator, service: *const Service) !Pair {
        var sp: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp)) != .SUCCESS) return error.TestSocket;
        const bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
        const im = start(gpa, .{ .gpa = gpa, .fd = sp[0], .unix_fds = false, .guid = @splat('0') }, service, "app", 0) catch |e| {
            var b = bus;
            b.deinit();
            return e;
        };
        return .{ .im = im, .bus = bus, .gpa = gpa };
    }

    pub fn deinit(p: *Pair) void {
        p.im.deinit();
        p.bus.deinit();
    }

    /// The next call the IM made: `member` on `path`.
    pub fn expectCall(p: *Pair, member: []const u8, path: []const u8) !Connection.Received {
        var m = try p.nextMessage();
        errdefer m.deinit(testing.allocator);
        try testing.expectEqual(wire.Header.Kind.method_call, m.message.header.kind);
        try testing.expectEqualStrings(member, m.message.header.fields.member.?);
        try testing.expectEqualStrings(path, m.message.header.fields.path.?);
        return m;
    }

    /// The next message to the bus, within 2 s.
    fn nextMessage(p: *Pair) !Connection.Received {
        for (0..2000) |_| {
            if (try p.bus.next()) |m| return m;
            var pfd = [_]linux.pollfd{.{ .fd = p.bus.fd, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&pfd, 1, 1);
            try p.bus.receive();
        }
        return error.Timeout;
    }

    /// Takes a call with no answer wanted.
    pub fn skipCall(p: *Pair, member: []const u8, path: []const u8) !void {
        var m = try p.expectCall(member, path);
        defer m.deinit(testing.allocator);
        try testing.expect(m.message.header.flags.no_reply_expected);
    }

    /// Sends a message as the bus relays it.
    fn send(p: *Pair, kind: wire.Header.Kind, reply_to: ?u32, sender: ?[]const u8, path: ?[]const u8, iface: ?[]const u8, member: ?[]const u8, err: ?[]const u8, sig: []const u8, body: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        p.serial += 1;
        try wire.encode(testing.allocator, &out, .{
            .header = .{ .kind = kind, .serial = p.serial, .fields = .{ .path = path, .interface = iface, .member = member, .sender = sender, .reply_serial = reply_to, .error_name = err, .signature = sig } },
            .body = body,
        });
        try test_bus.writeAll(p.bus.fd, out.items);
    }

    fn replyFrom(p: *Pair, sender: ?[]const u8, to: wire.Message, sig: []const u8, body: []const u8) !void {
        try p.send(.method_return, to.header.serial, sender, null, null, null, null, sig, body);
    }

    pub fn errorFrom(p: *Pair, sender: ?[]const u8, to: wire.Message, name: []const u8) !void {
        try p.send(.@"error", to.header.serial, sender, null, null, null, name, "s", "\x02\x00\x00\x00no\x00");
    }

    fn signalFrom(p: *Pair, sender: ?[]const u8, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, body: []const u8) !void {
        try p.send(.signal, null, sender, path, iface, member, null, sig, body);
    }

    fn ownerChanged(p: *Pair, name: []const u8, old: []const u8, new: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.string(name);
        try w.string(old);
        try w.string(new);
        try p.signalFrom("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameOwnerChanged", "sss", body.items);
    }

    /// The fcitx handshake: AddMatch, CreateInputContext (checked)
    /// answered by `sender`, SetCapability and the IC's AddMatch.
    fn fcitxReady(p: *Pair, rec: *Rec, name: []const u8, sender: []const u8) !void {
        var add = try p.expectCall("AddMatch", "/org/freedesktop/DBus");
        {
            defer add.deinit(testing.allocator);
            var r = add.message.reader();
            const rule = try r.string();
            try testing.expect(std.mem.indexOf(u8, rule, name) != null);
        }
        var c = try p.expectCall("CreateInputContext", fcitx.path);
        defer c.deinit(testing.allocator);
        try testing.expectEqualStrings(name, c.message.header.fields.destination.?);
        try testing.expectEqualStrings("a(ss)", c.message.header.fields.signature);
        var r = c.message.reader();
        var a = try r.array();
        var s = try a.structure();
        try testing.expectEqualStrings("program", try s.string());
        try testing.expectEqualStrings("app", try s.string());
        s = try a.structure();
        try testing.expectEqualStrings("display", try s.string());
        try testing.expectEqualStrings("x11:", try s.string());
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.objectPath(ic_path);
        const ay = try w.beginArray('y');
        for (0..16) |i| try w.byte(@intCast(i));
        try w.endArray(ay);
        try p.replyFrom(sender, c.message, "oay", body.items);
        _ = try p.im.poll(rec.cx(0));
        try testing.expectEqual(State.ready, p.im.state);
        var cap = try p.expectCall("SetCapability", ic_path);
        defer cap.deinit(testing.allocator);
        try testing.expectEqualStrings(sender, cap.message.header.fields.destination.?);
        var cr = cap.message.reader();
        try testing.expectEqual(fcitx_capabilities, try cr.uint64());
        try p.skipCall("AddMatch", "/org/freedesktop/DBus");
    }

    /// IBus's handshake: CreateInputContext answered by `sender`,
    /// SetCapabilities (and the IC's AddMatch on a session bus).
    fn ibusReady(p: *Pair, rec: *Rec, sender: ?[]const u8) !void {
        const session = !p.im.service.own_bus;
        if (session) try p.skipCall("AddMatch", "/org/freedesktop/DBus");
        var c = try p.expectCall("CreateInputContext", "/org/freedesktop/IBus");
        defer c.deinit(testing.allocator);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.objectPath(ibus_ic);
        try p.replyFrom(sender, c.message, "o", body.items);
        _ = try p.im.poll(rec.cx(0));
        try testing.expectEqual(State.ready, p.im.state);
        try p.skipCall("SetCapabilities", ibus_ic);
        if (session) try p.skipCall("AddMatch", "/org/freedesktop/DBus");
    }

    /// An fcitx IM made and ready (test-only).
    pub fn ready(gpa: std.mem.Allocator) !Pair {
        var p: Pair = try .init(gpa, &fcitx);
        errdefer p.deinit();
        var rec: Rec = .{};
        try p.fcitxReady(&rec, fcitx.names[0], ":1.5");
        return p;
    }

    /// Focus in with the caret: FocusIn, then SetCursorRect.
    fn focusIn(p: *Pair, rec: *Rec, path: []const u8, rect_member: []const u8) !void {
        try p.im.want(rec.cx(0), caret_area, true, .{ 0, 0 });
        try p.skipCall("FocusIn", path);
        var rect = try p.expectCall(rect_member, path);
        defer rect.deinit(testing.allocator);
        var r = rect.message.reader();
        try testing.expectEqual(@as(i32, 100), try r.int32());
        try testing.expectEqual(@as(i32, 200), try r.int32());
        try testing.expectEqual(@as(i32, 2), try r.int32());
        try testing.expectEqual(@as(i32, 18), try r.int32());
    }

    /// A key's ProcessKeyEvent, taken.
    pub fn takeKey(p: *Pair, path: []const u8) !Connection.Received {
        return p.expectCall("ProcessKeyEvent", path);
    }

    pub fn answer(p: *Pair, sender: ?[]const u8, call: *Connection.Received, handled: bool) !void {
        defer call.deinit(testing.allocator);
        try p.replyFrom(sender, call.message, "b", if (handled) "\x01\x00\x00\x00" else "\x00\x00\x00\x00");
    }

    pub fn fcitxSignal(p: *Pair, sender: []const u8, member: []const u8, sig: []const u8, body: []const u8) !void {
        try p.signalFrom(sender, ic_path, fcitx.ic_interface, member, sig, body);
    }
};

fn stringBody(s: []const u8, out: *std.ArrayList(u8)) !void {
    var w: wire.Writer = .init(testing.allocator, out);
    try w.string(s);
}

test "dbus input method fcitx: the IC made, focus and caret, a key the IM takes with its commit" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try testing.expect(!p.im.focused());
    try testing.expect(!try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    try testing.expect(p.im.focused());
    // The window moved: the caret again, on the root; unknown, nothing.
    try p.im.want(rec.cx(0), caret_area, true, .{ 10, 20 });
    {
        var rect = try p.expectCall("SetCursorRect", ic_path);
        defer rect.deinit(testing.allocator);
        var rr = rect.message.reader();
        try testing.expectEqual(@as(i32, 110), try rr.int32());
        try testing.expectEqual(@as(i32, 220), try rr.int32());
    }
    try p.im.want(rec.cx(0), caret_area, true, null);
    try p.im.want(rec.cx(0), caret_area, true, .{ 10, 20 });
    // The same caret again: nothing sent.
    try p.im.want(rec.cx(0), caret_area, true, .{ 10, 20 });
    try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    var k = try p.takeKey(ic_path);
    var r = k.message.reader();
    try testing.expectEqualStrings("uuubu", k.message.header.fields.signature);
    try testing.expectEqual(@as(u32, 'a'), try r.uint32());
    try testing.expectEqual(@as(u32, 38), try r.uint32());
    try testing.expectEqual(@as(u32, 1), try r.uint32());
    try testing.expect(!try r.boolean());
    try testing.expectEqual(@as(u32, 1038), try r.uint32());
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try stringBody("你好", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    try p.answer(":1.5", &k, true);
    try testing.expect(try p.im.poll(rec.cx(10)));
    try testing.expectEqualStrings("text 你好\n", rec.take());
    try testing.expectEqual(@as(usize, 0), p.im.keys_len);
}

test "dbus input method fcitx: two keys pipelined, answered out of order, settle in order" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    try testing.expect(try p.im.key(rec.cx(0), testKey(36, 0xff0d, false)));
    try testing.expect(try p.im.key(rec.cx(0), testKey(36, 0xff0d, true)));
    try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    var k1 = try p.takeKey(ic_path);
    var k2 = try p.takeKey(ic_path);
    var k3 = try p.takeKey(ic_path);
    try p.answer(":1.5", &k2, false);
    try p.answer(":1.5", &k3, true);
    try testing.expect(!try p.im.poll(rec.cx(1)));
    try testing.expectEqualStrings("", rec.take());
    try p.answer(":1.5", &k1, false);
    try testing.expect(try p.im.poll(rec.cx(2)));
    try testing.expectEqualStrings("local 36\nlocal 36 up\n", rec.take());
    try testing.expectEqual(@as(usize, 0), p.im.keys_len);
}

test "dbus input method fcitx: preedit with its caret, cleared by a commit; a forwarded key" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    const a = try w.beginArray('(');
    for ([_][]const u8{ "ni", "好" }) |s| {
        try w.structure();
        try w.string(s);
        try w.int32(8);
    }
    try w.endArray(a);
    try w.int32(2);
    try p.fcitxSignal(":1.5", "UpdateFormattedPreedit", "a(si)i", body.items);
    try testing.expect(try p.im.poll(rec.cx(0)));
    try testing.expectEqualStrings("preedit ni好|2\n", rec.take());
    body.clearRetainingCapacity();
    try stringBody("你好", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    // An empty preedit after: nothing more (already cleared).
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    const e = try w.beginArray('(');
    try w.endArray(e);
    try w.int32(0);
    try p.fcitxSignal(":1.5", "UpdateFormattedPreedit", "a(si)i", body.items);
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.uint32('x');
    try w.uint32(1);
    try w.boolean(false);
    try p.fcitxSignal(":1.5", "ForwardKey", "uub", body.items);
    try testing.expect(try p.im.poll(rec.cx(0)));
    try testing.expectEqualStrings("preedit |null\ntext 你好\nkey x 0 shift\ntext x\n", rec.take());
}

test "dbus input method: a key never answered: every held key the app's, keys plain until the IM speaks" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    try testing.expect(try p.im.key(rec.cx(100), testKey(38, 'a', false)));
    try testing.expect(try p.im.key(rec.cx(150), testKey(39, 's', false)));
    var k1 = try p.takeKey(ic_path);
    var k2 = try p.takeKey(ic_path);
    // The second taken while the first waits: not the app's after.
    try p.answer(":1.5", &k2, true);
    try testing.expect(!try p.im.poll(rec.cx(120)));
    try testing.expectEqual(@as(?i64, 1000), p.im.timeout(100));
    try testing.expect(!try p.im.tick(rec.cx(1099)));
    try testing.expect(try p.im.tick(rec.cx(1100)));
    try testing.expectEqualStrings("local 38\n", rec.take());
    try testing.expect(!p.im.focused());
    try testing.expect(!try p.im.key(rec.cx(1200), testKey(40, 'd', false)));
    // Late answers dropped; anything from the IM ends the stall.
    try p.answer(":1.5", &k1, false);
    try testing.expect(!try p.im.poll(rec.cx(1300)));
    try testing.expectEqualStrings("", rec.take());
    try testing.expect(p.im.focused());
    try testing.expect(try p.im.key(rec.cx(1400), testKey(40, 'd', false)));
}

test "dbus input method: no IC within setup_ms or an error: the next name, then failed" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.skipCall("AddMatch", "/org/freedesktop/DBus");
    var c = try p.expectCall("CreateInputContext", fcitx.path);
    c.deinit(testing.allocator);
    try testing.expectEqual(@as(?i64, setup_ms), p.im.timeout(0));
    _ = try p.im.tick(rec.cx(setup_ms - 1));
    try testing.expectEqual(State.creating, p.im.state);
    _ = try p.im.tick(rec.cx(setup_ms));
    // The portal's name next.
    try p.skipCall("AddMatch", "/org/freedesktop/DBus");
    var c2 = try p.expectCall("CreateInputContext", fcitx.path);
    defer c2.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.portal.Fcitx", c2.message.header.fields.destination.?);
    // The bus's own error (nobody owns the name), not the IM's.
    try p.errorFrom("org.freedesktop.DBus", c2.message, "org.freedesktop.DBus.Error.ServiceUnknown");
    _ = try p.im.poll(rec.cx(setup_ms + 1));
    try testing.expect(p.im.failed());
    // A late answer from the first changes nothing.
    try testing.expect(!try p.im.key(rec.cx(0), testKey(38, 'a', false)));
}

test "dbus input method: the service leaving and coming back" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    const a = try w.beginArray('(');
    try w.structure();
    try w.string("ka");
    try w.int32(0);
    try w.endArray(a);
    try w.int32(2);
    try p.fcitxSignal(":1.5", "UpdateFormattedPreedit", "a(si)i", body.items);
    _ = try p.im.poll(rec.cx(0));
    _ = rec.take();
    try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    var k = try p.takeKey(ic_path);
    k.deinit(testing.allocator);
    // Another's name leaving, or not from the bus: nothing.
    try p.ownerChanged("org.example.Other", ":1.5", "");
    {
        var fake: std.ArrayList(u8) = .empty;
        defer fake.deinit(testing.allocator);
        var fw: wire.Writer = .init(testing.allocator, &fake);
        try fw.string("org.fcitx.Fcitx5");
        try fw.string(":1.5");
        try fw.string("");
        try p.signalFrom(":1.66", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameOwnerChanged", "sss", fake.items);
    }
    _ = try p.im.poll(rec.cx(0));
    try testing.expectEqual(State.ready, p.im.state);
    try p.ownerChanged("org.fcitx.Fcitx5", ":1.5", "");
    try testing.expect(try p.im.poll(rec.cx(0)));
    try testing.expectEqualStrings("local 38\npreedit |null\n", rec.take());
    try testing.expectEqual(State.gone, p.im.state);
    try testing.expect(!try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    // Back under a new name: the IC made again, focus and caret again.
    try p.ownerChanged("org.fcitx.Fcitx5", "", ":1.8");
    _ = try p.im.poll(rec.cx(0));
    var c = try p.expectCall("CreateInputContext", fcitx.path);
    defer c.deinit(testing.allocator);
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.objectPath(ic_path);
    const ay = try w.beginArray('y');
    try w.endArray(ay);
    try p.replyFrom(":1.8", c.message, "oay", body.items);
    _ = try p.im.poll(rec.cx(0));
    try p.skipCall("SetCapability", ic_path);
    try p.skipCall("AddMatch", "/org/freedesktop/DBus");
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    try testing.expect(p.im.focused());
    try testing.expectEqualStrings(":1.8", p.im.owner());
}

test "dbus input method: strangers' signals and answers, other paths, interfaces and signatures change nothing" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try stringBody("evil", &body);
    try p.fcitxSignal(":1.66", "CommitString", "s", body.items);
    try p.signalFrom(":1.5", "/org/freedesktop/portal/inputcontext/8", fcitx.ic_interface, "CommitString", "s", body.items);
    try p.signalFrom(":1.5", ic_path, "org.example.Other", "CommitString", "s", body.items);
    try p.fcitxSignal(":1.5", "CommitString", "u", "\x01\x00\x00\x00");
    try p.fcitxSignal(":1.5", "UpdateFormattedPreedit", "s", body.items);
    try p.fcitxSignal(":1.5", "ForwardKey", "uuu", "\x01\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00");
    try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    var k = try p.takeKey(ic_path);
    // An answer from a stranger: still waiting.
    try p.replyFrom(":1.66", k.message, "b", "\x00\x00\x00\x00");
    // A malformed answer from the IM: the app's.
    try p.replyFrom(":1.5", k.message, "s", body.items);
    k.deinit(testing.allocator);
    try testing.expect(try p.im.poll(rec.cx(0)));
    try testing.expectEqualStrings("local 38\n", rec.take());
    try testing.expect(p.im.focused());
}

test "dbus input method: past max_held keys a key is dropped; a commit past max_commit cut" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    for (0..max_held) |_| try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    // One more: dropped, the held ones still the IM's.
    try testing.expect(try p.im.key(rec.cx(0), testKey(39, 's', false)));
    try testing.expectEqualStrings("", rec.take());
    try testing.expectEqual(@as(usize, max_held), p.im.keys_len);
    for (0..max_held) |_| {
        var k = try p.takeKey(ic_path);
        try p.answer(":1.5", &k, true);
    }
    _ = try p.im.poll(rec.cx(0));
    try testing.expectEqual(@as(usize, 0), p.im.keys_len);
    var big: [5000]u8 = @splat('x');
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try stringBody(&big, &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    _ = try p.im.poll(rec.cx(0));
    const text = rec.take();
    try testing.expectEqual(max_commit, std.mem.count(u8, text, "x") - std.mem.count(u8, text, "text "));
}

test "dbus input method: the bus hanging up: held keys the app's, gone, fd -1; before ready failed" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.im.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    p.bus.deinit();
    try testing.expect(try p.im.poll(rec.cx(0)));
    try testing.expectEqualStrings("local 38\n", rec.take());
    try testing.expectEqual(State.gone, p.im.state);
    try testing.expectEqual(-1, p.im.fd());
    try testing.expect(!try p.im.poll(rec.cx(0)));

    var q: Pair = try .init(testing.allocator, &fcitx);
    defer q.im.deinit();
    q.bus.deinit();
    _ = try q.im.poll(rec.cx(0));
    try testing.expect(q.im.failed());
}

test "dbus input method: garbage on the bus hangs up" {
    testing.log_level = .err;
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try test_bus.writeAll(p.bus.fd, "l\x04\x01\x01\xff\xff\xff\x7fgarbage garbage garbage!");
    _ = try p.im.poll(rec.cx(0));
    try testing.expect(p.im.failed());
    try testing.expectEqual(-1, p.im.fd());
}

test "dbus input method ibus: its own bus, evdev codes, the release bit, IBusText, Hide, ForwardKeyEvent" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &ibus);
    defer p.deinit();
    // No AddMatch on the daemon's own bus.
    var c = try p.expectCall("CreateInputContext", "/org/freedesktop/IBus");
    {
        defer c.deinit(testing.allocator);
        try testing.expectEqualStrings("org.freedesktop.IBus", c.message.header.fields.destination.?);
        try testing.expectEqualStrings("org.freedesktop.IBus", c.message.header.fields.interface.?);
        var r = c.message.reader();
        try testing.expectEqualStrings("app", try r.string());
        // From another client on its bus: not the daemon.
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.objectPath(ibus_ic);
        try p.replyFrom(":1.3", c.message, "o", body.items);
        _ = try p.im.poll(rec.cx(0));
        try testing.expectEqual(State.creating, p.im.state);
        try p.replyFrom(null, c.message, "o", body.items);
        _ = try p.im.poll(rec.cx(0));
        try testing.expectEqual(State.ready, p.im.state);
    }
    var cap = try p.expectCall("SetCapabilities", ibus_ic);
    {
        defer cap.deinit(testing.allocator);
        var r = cap.message.reader();
        try testing.expectEqual(ibus_capabilities, try r.uint32());
    }
    try p.focusIn(&rec, ibus_ic, "SetCursorLocation");
    try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', true)));
    var k = try p.takeKey(ibus_ic);
    var r = k.message.reader();
    try testing.expectEqualStrings("uuu", k.message.header.fields.signature);
    try testing.expectEqual(@as(u32, 'a'), try r.uint32());
    try testing.expectEqual(@as(u32, 30), try r.uint32());
    try testing.expectEqual(@as(u32, 1 | ibus_release), try r.uint32());
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try ime.writeIbusText(&w, "かな");
    try w.uint32(1);
    try w.boolean(true);
    try p.signalFrom("org.freedesktop.IBus", ibus_ic, ibus.ic_interface, "UpdatePreeditText", "vub", body.items);
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "HidePreeditText", "", "");
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try ime.writeIbusText(&w, "仮名");
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "CommitText", "v", body.items);
    // A stranger on the daemon's bus.
    try p.signalFrom(":1.3", ibus_ic, ibus.ic_interface, "CommitText", "v", body.items);
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.uint32(0xff08);
    try w.uint32(14);
    try w.uint32(ibus_release);
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "ForwardKeyEvent", "uuu", body.items);
    try p.answer("org.freedesktop.IBus", &k, false);
    try testing.expect(try p.im.poll(rec.cx(0)));
    try testing.expectEqualStrings("preedit かな|3\npreedit |null\ntext 仮名\nkey backspace 14 up\nlocal 38 up\n", rec.take());
}

test "dbus input method ibus portal: on the session bus, the portal's interface" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &ibus_portal);
    defer p.deinit();
    var add = try p.expectCall("AddMatch", "/org/freedesktop/DBus");
    {
        defer add.deinit(testing.allocator);
        var r = add.message.reader();
        try testing.expect(std.mem.endsWith(u8, try r.string(), "arg0='org.freedesktop.portal.IBus'"));
    }
    var c = try p.expectCall("CreateInputContext", "/org/freedesktop/IBus");
    defer c.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.IBus.Portal", c.message.header.fields.interface.?);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.objectPath(ibus_ic);
    // No sender, or a well-known name, on a session bus: not taken.
    try p.replyFrom(null, c.message, "o", body.items);
    try p.replyFrom("org.freedesktop.portal.IBus", c.message, "o", body.items);
    _ = try p.im.poll(rec.cx(0));
    try testing.expectEqual(State.creating, p.im.state);
    try p.replyFrom(":1.4", c.message, "o", body.items);
    _ = try p.im.poll(rec.cx(0));
    try testing.expectEqual(State.ready, p.im.state);
    try p.skipCall("SetCapabilities", ibus_ic);
    try p.skipCall("AddMatch", "/org/freedesktop/DBus");
    try p.focusIn(&rec, ibus_ic, "SetCursorLocation");
    // On the session bus the daemon's well-known name isn't the sender.
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try ime.writeIbusText(&w, "x");
    try p.signalFrom("org.freedesktop.IBus", ibus_ic, ibus.ic_interface, "CommitText", "v", body.items);
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "CommitText", "v", body.items);
    try p.signalFrom(":1.4", ibus_ic, ibus.ic_interface, "CommitText", "v", body.items);
    _ = try p.im.poll(rec.cx(0));
    try testing.expectEqualStrings("text x\n", rec.take());
}

test "dbus input method: windows taking turns: FocusOut, Reset, FocusIn; a closed window's keys dropped" {
    var a: Rec = .{};
    var b: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&a, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&a, ic_path, "SetCursorRect");
    try testing.expect(try p.im.key(a.cx(0), testKey(38, 'a', false)));
    var k = try p.takeKey(ic_path);
    // Keys from a window the IM isn't for are its own.
    try testing.expect(!try p.im.key(b.cx(0), testKey(39, 's', false)));
    // A's held key stays the IM's as A loses the keyboard.
    try p.im.want(a.cx(0), caret_area, false, .{ 0, 0 });
    try testing.expectEqualStrings("", a.take());
    try p.skipCall("FocusOut", ic_path);
    try p.im.want(b.cx(0), caret_area, true, .{ 0, 0 });
    var reset = try p.expectCall("Reset", ic_path);
    try testing.expect(!reset.message.header.flags.no_reply_expected);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    // A's late unfocus (another window losing what it lost) changes nothing.
    try p.im.want(a.cx(0), null, false, .{ 0, 0 });
    try testing.expect(p.im.focused());
    // Its answer settles it to A.
    try p.answer(":1.5", &k, false);
    try p.replyFrom(":1.5", reset.message, "", "");
    reset.deinit(testing.allocator);
    _ = try p.im.poll(b.cx(0));
    try testing.expectEqualStrings("local 38\n", a.take());
    try testing.expect(try p.im.key(b.cx(0), testKey(39, 's', false)));
    var k2 = try p.takeKey(ic_path);
    // B closes: its key dropped, the IM let go.
    try p.im.forget(b.cx(0));
    try p.skipCall("FocusOut", ic_path);
    try p.answer(":1.5", &k2, false);
    _ = try p.im.poll(a.cx(0));
    try testing.expectEqualStrings("", b.take());
    try testing.expect(p.im.target == null);
}

fn fcitxPreeditBody(out: *std.ArrayList(u8), text: []const u8) !void {
    var w: wire.Writer = .init(testing.allocator, out);
    const a = try w.beginArray('(');
    try w.structure();
    try w.string(text);
    try w.int32(0);
    try w.endArray(a);
    try w.int32(@intCast(text.len));
}

test "dbus input method: #937 review: a window switch: the old preedit cleared, the IM's answer to the old focus the old window's until Reset is answered" {
    var a: Rec = .{};
    var b: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&a, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&a, ic_path, "SetCursorRect");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try fcitxPreeditBody(&body, "ka");
    try p.fcitxSignal(":1.5", "UpdateFormattedPreedit", "a(si)i", body.items);
    _ = try p.im.poll(a.cx(0));
    try testing.expectEqualStrings("preedit ka|2\n", a.take());
    try p.im.want(b.cx(0), caret_area, true, .{ 0, 0 });
    try testing.expectEqualStrings("preedit |null\n", a.take());
    try p.skipCall("FocusOut", ic_path);
    var reset = try p.expectCall("Reset", ic_path);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    // The IM commits A's text as its focus goes; a preedit meanwhile
    // dropped; once Reset is answered, B's.
    body.clearRetainingCapacity();
    try stringBody("か", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    body.clearRetainingCapacity();
    try fcitxPreeditBody(&body, "x");
    try p.fcitxSignal(":1.5", "UpdateFormattedPreedit", "a(si)i", body.items);
    try p.replyFrom(":1.5", reset.message, "", "");
    reset.deinit(testing.allocator);
    body.clearRetainingCapacity();
    try stringBody("B", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    _ = try p.im.poll(b.cx(0));
    try testing.expectEqualStrings("text か\n", a.take());
    try testing.expectEqualStrings("text B\n", b.take());
    // Back to A, Reset never answered: B's until answer_ms, then A's.
    try p.im.want(a.cx(10), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ic_path);
    var r2 = try p.expectCall("Reset", ic_path);
    r2.deinit(testing.allocator);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    try testing.expectEqual(@as(?i64, answer_ms), p.im.timeout(10));
    _ = try p.im.tick(a.cx(10 + answer_ms));
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    _ = try p.im.poll(a.cx(10 + answer_ms));
    try testing.expectEqualStrings("text B\n", a.take());
    try testing.expectEqualStrings("", b.take());
    // A losing the keyboard: its preedit cleared.
    body.clearRetainingCapacity();
    try fcitxPreeditBody(&body, "ka");
    try p.fcitxSignal(":1.5", "UpdateFormattedPreedit", "a(si)i", body.items);
    _ = try p.im.poll(a.cx(0));
    _ = a.take();
    try p.im.want(a.cx(0), caret_area, false, .{ 0, 0 });
    try p.skipCall("FocusOut", ic_path);
    try testing.expectEqualStrings("preedit |null\n", a.take());
    // B takes it, then A closes before its Reset is answered: what
    // answers A's focus goes nowhere, not to B.
    try p.im.want(b.cx(0), caret_area, true, .{ 0, 0 });
    var r3 = try p.expectCall("Reset", ic_path);
    r3.deinit(testing.allocator);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    try p.im.forget(a.cx(0));
    body.clearRetainingCapacity();
    try stringBody("A", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    _ = try p.im.poll(b.cx(0));
    try testing.expectEqualStrings("", a.take());
    try testing.expectEqualStrings("", b.take());
}

test "dbus input method: #949 review: nothing taking text (a password field): a late commit, preedit or forwarded key dropped" {
    var a: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&a, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&a, ic_path, "SetCursorRect");
    // To a password field in the same window: no caret, FocusOut.
    try p.im.want(a.cx(0), null, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ic_path);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try stringBody("secret", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    body.clearRetainingCapacity();
    try fcitxPreeditBody(&body, "ka");
    try p.fcitxSignal(":1.5", "UpdateFormattedPreedit", "a(si)i", body.items);
    try p.fcitxSignal(":1.5", "ForwardKey", "uub", "\x78\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00");
    _ = try p.im.poll(a.cx(0));
    try testing.expectEqualStrings("", a.take());
    // Back to a field: the IM's again.
    try p.im.want(a.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    body.clearRetainingCapacity();
    try stringBody("ok", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    _ = try p.im.poll(a.cx(0));
    try testing.expectEqualStrings("text ok\n", a.take());
}

test "dbus input method: #949 review: A, B, C before the first Reset is answered: each Reset's commits its own window's" {
    var a: Rec = .{};
    var b: Rec = .{};
    var c: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&a, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&a, ic_path, "SetCursorRect");
    try p.im.want(b.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ic_path);
    var r1 = try p.expectCall("Reset", ic_path);
    defer r1.deinit(testing.allocator);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    try p.im.want(c.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ic_path);
    var r2 = try p.expectCall("Reset", ic_path);
    defer r2.deinit(testing.allocator);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for ([_][]const u8{ "A", "", "B", "", "C" }, 0..) |t, i| {
        body.clearRetainingCapacity();
        if (t.len == 0) {
            try p.replyFrom(":1.5", (if (i == 1) r1 else r2).message, "", "");
            continue;
        }
        try stringBody(t, &body);
        try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    }
    _ = try p.im.poll(c.cx(0));
    try testing.expectEqualStrings("text A\n", a.take());
    try testing.expectEqualStrings("text B\n", b.take());
    try testing.expectEqualStrings("text C\n", c.take());
    // C to A to B to C again, B closing meanwhile: what answers its
    // focus nowhere; a stale answer changes nothing.
    try p.im.want(a.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ic_path);
    var r3 = try p.expectCall("Reset", ic_path);
    defer r3.deinit(testing.allocator);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    try p.im.want(b.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ic_path);
    var r4 = try p.expectCall("Reset", ic_path);
    defer r4.deinit(testing.allocator);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    try p.im.want(c.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ic_path);
    var r5 = try p.expectCall("Reset", ic_path);
    r5.deinit(testing.allocator);
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    try p.im.forget(b.cx(0));
    try p.replyFrom(":1.5", r1.message, "", "");
    for ([_][]const u8{ "C", "", "A", "", "B" }, 0..) |t, i| {
        body.clearRetainingCapacity();
        if (t.len == 0) {
            try p.replyFrom(":1.5", (if (i == 1) r3 else r4).message, "", "");
            continue;
        }
        try stringBody(t, &body);
        try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    }
    _ = try p.im.poll(c.cx(0));
    try testing.expectEqualStrings("text C\n", c.take());
    try testing.expectEqualStrings("text A\n", a.take());
    try testing.expectEqualStrings("", b.take());
    // The last Reset never answered: past answer_ms, C's.
    _ = try p.im.tick(c.cx(answer_ms));
    body.clearRetainingCapacity();
    try stringBody("D", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    _ = try p.im.poll(c.cx(answer_ms));
    try testing.expectEqualStrings("text D\n", c.take());
}

test "dbus input method: #949 review: the focused window closing, another focused before the IM's last commit is read: that commit nowhere" {
    var a: Rec = .{};
    var b: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&a, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&a, ic_path, "SetCursorRect");
    try p.im.forget(a.cx(0));
    try p.skipCall("FocusOut", ic_path);
    var reset = try p.expectCall("Reset", ic_path);
    try p.im.want(b.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try stringBody("A", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    try p.replyFrom(":1.5", reset.message, "", "");
    reset.deinit(testing.allocator);
    body.clearRetainingCapacity();
    try stringBody("B", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    _ = try p.im.poll(b.cx(0));
    try testing.expectEqualStrings("", a.take());
    try testing.expectEqualStrings("text B\n", b.take());
}

test "dbus input method: #949 review: the bus hanging up while calls wait to go out: what it sent before read first" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.im.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    var k = try p.takeKey(ic_path);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try stringBody("x", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    try p.answer(":1.5", &k, true);
    p.bus.deinit();
    // A call still waiting to be sent: its write fails first.
    try p.im.conn.out.append(p.im.gpa, 0);
    try testing.expect(try p.im.poll(rec.cx(0)));
    try testing.expectEqualStrings("text x\n", rec.take());
    try testing.expectEqual(State.gone, p.im.state);
}

test "dbus input method: #937 review: the bus's error for a key settles it; the name handed straight to another makes the IC again" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    try testing.expect(try p.im.key(rec.cx(0), testKey(38, 'a', false)));
    var k = try p.takeKey(ic_path);
    try p.errorFrom("org.freedesktop.DBus", k.message, "org.freedesktop.DBus.Error.NoReply");
    k.deinit(testing.allocator);
    _ = try p.im.poll(rec.cx(0));
    try testing.expectEqualStrings("local 38\n", rec.take());
    try testing.expectEqual(@as(usize, 0), p.im.keys_len);
    try p.ownerChanged("org.fcitx.Fcitx5", ":1.5", ":1.8");
    _ = try p.im.poll(rec.cx(0));
    try testing.expect(!p.im.focused());
    var c = try p.expectCall("CreateInputContext", fcitx.path);
    defer c.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.objectPath(ic_path);
    const ay = try w.beginArray('y');
    try w.endArray(ay);
    try p.replyFrom(":1.8", c.message, "oay", body.items);
    _ = try p.im.poll(rec.cx(0));
    try p.skipCall("SetCapability", ic_path);
    try p.skipCall("AddMatch", "/org/freedesktop/DBus");
    try p.skipCall("FocusIn", ic_path);
    try p.skipCall("SetCursorRect", ic_path);
    try testing.expect(p.im.focused());
    try testing.expectEqualStrings(":1.8", p.im.owner());
}

fn ibusPreeditBody(out: *std.ArrayList(u8), text: []const u8, visible: bool) !void {
    var w: wire.Writer = .init(testing.allocator, out);
    try ime.writeIbusText(&w, text);
    try w.uint32(1);
    try w.boolean(visible);
}

test "dbus input method ibus: #937 review: a hidden preedit kept, ShowPreeditText shows it, Hide hides it" {
    var rec: Rec = .{};
    var p: Pair = try .init(testing.allocator, &ibus);
    defer p.deinit();
    try p.ibusReady(&rec, null);
    try p.focusIn(&rec, ibus_ic, "SetCursorLocation");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try ibusPreeditBody(&body, "かな", false);
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "UpdatePreeditText", "vub", body.items);
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "ShowPreeditText", "", "");
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "HidePreeditText", "", "");
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "ShowPreeditText", "", "");
    // Another signature: ignored.
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "HidePreeditText", "u", "\x01\x00\x00\x00");
    body.clearRetainingCapacity();
    try ibusPreeditBody(&body, "か", true);
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "UpdatePreeditText", "vub", body.items);
    _ = try p.im.poll(rec.cx(0));
    try testing.expectEqualStrings("preedit かな|3\npreedit |null\npreedit かな|3\npreedit か|3\n", rec.take());
    // Hidden, then another window takes the IC: what was hidden isn't
    // shown there.
    body.clearRetainingCapacity();
    try ibusPreeditBody(&body, "x", false);
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "UpdatePreeditText", "vub", body.items);
    _ = try p.im.poll(rec.cx(0));
    try testing.expectEqualStrings("preedit |null\n", rec.take());
    var other: Rec = .{};
    try p.im.want(other.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ibus_ic);
    var reset = try p.expectCall("Reset", ibus_ic);
    try p.replyFrom(null, reset.message, "", "");
    reset.deinit(testing.allocator);
    try p.skipCall("FocusIn", ibus_ic);
    try p.skipCall("SetCursorLocation", ibus_ic);
    try p.signalFrom(null, ibus_ic, ibus.ic_interface, "ShowPreeditText", "", "");
    _ = try p.im.poll(other.cx(0));
    try testing.expectEqualStrings("", other.take());
}

/// Accepts one client on `listener` and plays the bus until it hangs up.
fn serveOnce(listener: linux.fd_t) void {
    const sock = test_bus.accept(listener) catch return;
    var bus = test_bus.serve(testing.allocator, sock, true) catch return;
    defer bus.deinit();
    while (true) {
        var m = test_bus.waitMessage(&bus) catch return;
        m.deinit(testing.allocator);
    }
}

test "dbus input method ibus: #937 review: its own bus only when the peer is this user and the guid the address's" {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "zui-ibus-test-{d}", .{linux.getpid()});
    const listener = try test_bus.listenAbstract(name);
    defer _ = linux.close(listener);
    var addr_buf: [160]u8 = undefined;
    const ours = try std.fmt.bufPrint(&addr_buf, "unix:abstract={s},guid=" ++ test_bus.guid, .{name});
    {
        const t = try std.Thread.spawn(.{}, serveOnce, .{listener});
        defer t.join();
        var c = (try openOwnBus(testing.allocator, ours, linux.getuid())) orelse return error.TestExpectedConnection;
        c.deinit();
    }
    // A server whose guid isn't the address's (another bus at the name).
    var other_buf: [160]u8 = undefined;
    const other = try std.fmt.bufPrint(&other_buf, "unix:abstract={s},guid=ffffffffffffffffffffffffffffffff", .{name});
    {
        const t = try std.Thread.spawn(.{}, serveOnce, .{listener});
        defer t.join();
        if (try openOwnBus(testing.allocator, other, linux.getuid())) |c| {
            var x = c;
            x.deinit();
            return error.TestUnexpectedConnection;
        }
    }
    // Another user's (root's is taken: as root this can't be told).
    if (linux.getuid() != 0) {
        const t = try std.Thread.spawn(.{}, serveOnce, .{listener});
        defer t.join();
        if (try openOwnBus(testing.allocator, ours, linux.getuid() + 1)) |c| {
            var x = c;
            x.deinit();
            return error.TestUnexpectedConnection;
        }
    }
}

test "dbus input method ibus: #937 review: its address from IBUS_ADDRESS, else the file, a dead daemon's ignored" {
    const gpa = testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("IBUS_ADDRESS", "unix:abstract=/tmp/ibus-x");
    {
        const a = (try ibusAddress(gpa, &env)).?;
        defer gpa.free(a);
        try testing.expectEqualStrings("unix:abstract=/tmp/ibus-x", a);
    }
    _ = env.swapRemove("IBUS_ADDRESS");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    try env.put("IBUS_ADDRESS_FILE", try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path}));
    var text_buf: [256]u8 = undefined;
    for ([_]struct { []const u8, bool }{
        .{ "", true }, // no pid line: taken
        .{ "IBUS_DAEMON_PID=self", true },
        .{ "IBUS_DAEMON_PID=2147483646", false }, // no such process
        .{ "IBUS_DAEMON_PID=0", false },
        .{ "IBUS_DAEMON_PID=-1", false },
    }) |c| {
        const pid_line, const taken = c;
        var own: [32]u8 = undefined;
        const line = if (std.mem.eql(u8, pid_line, "IBUS_DAEMON_PID=self")) try std.fmt.bufPrint(&own, "IBUS_DAEMON_PID={d}", .{linux.getpid()}) else pid_line;
        const text = try std.fmt.bufPrint(&text_buf, "# ibus\nIBUS_ADDRESS=unix:abstract=/tmp/ibus-y,guid=01\n{s}\n", .{line});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "bus", .data = text });
        const a = try ibusAddress(gpa, &env);
        defer if (a) |x| gpa.free(x);
        if (taken) try testing.expectEqualStrings("unix:abstract=/tmp/ibus-y,guid=01", a.?) else try testing.expectEqual(null, a);
    }
    // No file there: none.
    try env.put("IBUS_ADDRESS_FILE", "/nonexistent-zui/ibus-bus");
    try testing.expectEqual(null, try ibusAddress(gpa, &env));
}

test "dbus input method: open with none named, or no bus, is null" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(null, try open(testing.allocator, &env, 0));
    try env.put("XMODIFIERS", "@im=fcitx");
    try env.put("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent-zui/bus");
    try testing.expectEqual(null, try open(testing.allocator, &env, 0));
    try env.put("GTK_IM_MODULE", "ibus");
    try env.put("IBUS_ADDRESS", "unix:path=/nonexistent-zui/ibus");
    try testing.expectEqual(null, try open(testing.allocator, &env, 0));
}

fn oomScenario(gpa: std.mem.Allocator) !void {
    var rec: Rec = .{};
    var p: Pair = try .init(gpa, &fcitx);
    defer p.deinit();
    try p.fcitxReady(&rec, "org.fcitx.Fcitx5", ":1.5");
    try p.focusIn(&rec, ic_path, "SetCursorRect");
    _ = try p.im.key(rec.cx(0), testKey(38, 'a', false));
    var k = try p.takeKey(ic_path);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try stringBody("字", &body);
    try p.fcitxSignal(":1.5", "CommitString", "s", body.items);
    try p.answer(":1.5", &k, false);
    _ = try p.im.poll(rec.cx(0));
    try p.ownerChanged("org.fcitx.Fcitx5", ":1.5", "");
    _ = try p.im.poll(rec.cx(0));
}

test "dbus input method: out of memory anywhere leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, oomScenario, .{});
}

fn oomIbus(gpa: std.mem.Allocator, service: *const Service) !void {
    var a: Rec = .{};
    var b: Rec = .{};
    var p: Pair = try .init(gpa, service);
    defer p.deinit();
    const sender: ?[]const u8 = if (service.own_bus) null else ":1.4";
    try p.ibusReady(&a, sender);
    try p.focusIn(&a, ibus_ic, "SetCursorLocation");
    _ = try p.im.key(a.cx(0), testKey(38, 'a', false));
    var k = try p.takeKey(ibus_ic);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try ibusPreeditBody(&body, "字", false);
    try p.signalFrom(sender, ibus_ic, ibus.ic_interface, "UpdatePreeditText", "vub", body.items);
    try p.signalFrom(sender, ibus_ic, ibus.ic_interface, "ShowPreeditText", "", "");
    body.clearRetainingCapacity();
    var w: wire.Writer = .init(testing.allocator, &body);
    try ime.writeIbusText(&w, "字");
    try p.signalFrom(sender, ibus_ic, ibus.ic_interface, "CommitText", "v", body.items);
    try p.answer(sender, &k, false);
    _ = try p.im.poll(a.cx(0));
    // Another window takes it: Reset with its answer.
    try p.im.want(b.cx(0), caret_area, true, .{ 0, 0 });
    try p.skipCall("FocusOut", ibus_ic);
    var reset = try p.expectCall("Reset", ibus_ic);
    defer reset.deinit(testing.allocator);
    try p.replyFrom(sender, reset.message, "", "");
    _ = try p.im.poll(b.cx(0));
}

test "dbus input method ibus: #937 review: out of memory on its own bus or the portal leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, oomIbus, .{&ibus});
    try testing.checkAllAllocationFailures(testing.allocator, oomIbus, .{&ibus_portal});
}
