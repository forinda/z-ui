// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The app's line to the desktop portals (xdg-desktop-portal): one
//! session bus connection, owned by `Ui` (`Ui.desktop`) and polled by
//! `Ui.run`, that every portal zui talks to goes over (`call` sends to
//! the portal's object). It carries the Settings portal (the desktop's
//! color scheme, accent, contrast, reduced motion, caret blink and
//! double-click time, read once and then followed as they change), the
//! OpenURI portal (`openUri`, `openFile`, `openDirectory`), the
//! Inhibit portal (`inhibit`: the screen kept on, sleep held off) and
//! notifications (`notify`, `withdraw`): through the Notification portal
//! in a Flatpak, else the notification server itself
//! (`org.freedesktop.Notifications`; notification.zig says why).
//!
//! Nothing blocks the frame loop. `open` connects and sends AddMatch
//! (for `SettingChanged`) then `ReadAll`, in that order so no change
//! falls between them, and waits a short while for the settings so the
//! first frame already has them; a reply that comes later is taken by
//! `poll` like any message. Signals are taken only from the portal that
//! answered `ReadAll` (its unique name): the bus routes our match rule
//! only from the portal's name, but anyone may send us a signal
//! directly. No bus, no portal, or a bus that hangs up or sends garbage
//! is a normal state (logged at info): the settings stay as they were.
//!
//! Inhibiting: one `Inhibit` call for what the app wants held, whose
//! Request object is closed (`Request.Close`) when that changes; a
//! Request whose call is still on its way is closed as soon as its reply
//! names it. Nothing outlives the connection: the portal drops every
//! inhibition of a caller that leaves the bus.
//!
//! Notifications: the app's id for each is kept with the server's (a
//! number, from Notify's reply) and the action a click reports; an
//! action or a close is taken only from the service that answered our
//! last notification (its unique name), for a notification we sent and
//! haven't withdrawn. One withdrawn before the server numbered it is
//! closed when the number comes.
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Settings.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Inhibit.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Notification.html;
//! https://specifications.freedesktop.org/notification-spec/latest/;
//! https://dbus.freedesktop.org/doc/dbus-specification.html (match rules).
//!
//! Linux only (the D-Bus client is).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("../dbus/Connection.zig");
const wire = @import("../dbus/wire.zig");
const settings = @import("settings.zig");
const open_uri = @import("open_uri.zig");
const Inhibit = @import("inhibit.zig").Inhibit;
const notification = @import("notification.zig");
const System = settings.System;
const log = std.log.scoped(.portal);

const Desktop = @This();

gpa: std.mem.Allocator,
conn: Connection,
/// The serial of the `ReadAll` call; 0 once it was answered.
settings_serial: u32 = 0,
/// The portal's unique name, from its `ReadAll` reply: the only sender
/// whose `SettingChanged` counts. Empty on a peer-to-peer connection
/// (tests), where messages carry no sender.
portal_buf: [255]u8 = undefined,
portal_len: u8 = 0,
/// `ReadAll` was answered with settings: signals count from now on.
has_settings: bool = false,
/// The bus hung up or sent what can't be trusted: `fd` is -1, polls do
/// nothing.
gone: bool = false,
/// Opens sent and not yet answered (`openUri`, `openFile`,
/// `openDirectory`).
opens: std.ArrayList(Open) = .empty,
/// Opens answered, oldest first, for the next frame (`Frame.opened`
/// takes them).
opened: std.ArrayList(open_uri.Opened) = .empty,
/// The id the next open gets; never 0.
next_id: u32 = 1,
/// The AddMatch for `Request.Response` was sent (with the first open).
watching_requests: bool = false,
/// What the app last asked to hold off (`inhibit`).
awake: Inhibit = .{},
/// Inhibit calls whose Request is (or will be) open: at most one live,
/// the last; the others `stale`, closed once their reply names them.
inhibits: std.ArrayList(Inhibitor) = .empty,

/// Where `notify` sends; `open` picks it.
notifier: Notifier = .server,
/// Notifications sent and not withdrawn or closed, oldest first, at most
/// `max_notes`.
notes: std.ArrayList(Note) = .empty,
/// Actions picked on them, oldest first, for the next frame
/// (`Frame.notification_actions` takes them); at most `max_actions`.
actions: std.ArrayList(notification.Action) = .empty,
/// The AddMatch for the notifier's signals was sent (with the first
/// notification).
watching_notes: bool = false,
/// The unique name of the service that last answered a notification:
/// the only sender whose signals count. Empty on a peer-to-peer
/// connection (tests).
notifier_buf: [255]u8 = undefined,
notifier_len: u8 = 0,
/// A notification answered: signals count from now on.
has_notifier: bool = false,

/// Which service notifications go to: the Notification portal (a
/// sandboxed app) or the notification server (an app on the host).
pub const Notifier = enum { portal, server };

/// A notification sent: the app's id for it, the action a click on it
/// reports, and the notification server's id for it.
const Note = struct {
    /// Owned.
    id: []u8,
    /// Owned; empty for none.
    default_action: []u8,
    /// The Notify or AddNotification call on its way; 0 once answered.
    serial: u32,
    /// The notification server's id; 0 until it says.
    server_id: u32 = 0,
    /// Withdrawn or replaced before the server answered: closed once its
    /// id comes.
    stale: bool = false,
};

/// An Inhibit call: its serial until the portal answers with its Request
/// object (`handle`).
const Inhibitor = struct {
    serial: u32,
    /// Owned; empty until the call's reply.
    handle: []u8 = &.{},
    /// No longer wanted: closed as soon as `handle` is known.
    stale: bool = false,
};

/// An open on its way: the call's serial until the portal answers with
/// its Request object (`handle`), then that object's `Response`, which
/// only the portal that answered (`sender`) may send.
const Open = struct {
    id: u32,
    serial: u32,
    /// Owned; empty until the call's reply.
    handle: []u8 = &.{},
    /// Owned; empty until the call's reply.
    sender: []u8 = &.{},
};

/// The portal's bus name.
pub const bus_name = "org.freedesktop.portal.Desktop";
/// The object every portal interface is on.
pub const object_path = "/org/freedesktop/portal/desktop";
const settings_iface = "org.freedesktop.portal.Settings";
const open_uri_iface = "org.freedesktop.portal.OpenURI";
const inhibit_iface = "org.freedesktop.portal.Inhibit";
const request_iface = "org.freedesktop.portal.Request";
const notification_iface = "org.freedesktop.portal.Notification";
const portal_notification_match = "type='signal',sender='" ++ bus_name ++ "',path='" ++ object_path ++ "',interface='" ++ notification_iface ++ "',member='ActionInvoked'";
/// The notification server (an app on the host talks to it).
const server_name = "org.freedesktop.Notifications";
const server_path = "/org/freedesktop/Notifications";
const server_iface = "org.freedesktop.Notifications";
const server_match = "type='signal',sender='" ++ server_name ++ "',path='" ++ server_path ++ "',interface='" ++ server_iface ++ "'";
/// The most notifications kept (their actions heard); past it the
/// oldest is forgotten.
// ponytail: an app with more live notifications than this loses the
// actions of the oldest; a hash map by id if one needs more.
const max_notes = 32;
/// The most actions kept between frames; more are dropped.
const max_actions = 32;
const request_match = "type='signal',sender='" ++ bus_name ++ "',interface='" ++ request_iface ++ "',member='Response'";
const match_rule = "type='signal',sender='" ++ bus_name ++ "',path='" ++ object_path ++ "',interface='" ++ settings_iface ++ "',member='SettingChanged'";
/// How long `open` waits to connect to the session bus (handshake and
/// Hello).
const connect_timeout_ms = 2000;
/// How long `open` waits for the settings before the first frame.
// ponytail: a portal started on demand (D-Bus activation) may take
// longer; then the first frames have the app's theme and the desktop's
// follow when the reply comes. Wait longer if that flash shows.
const settings_wait_ms = 1000;

/// Connects to the session bus (`env`: `DBUS_SESSION_BUS_ADDRESS`, else
/// `$XDG_RUNTIME_DIR/bus`), asks the Settings portal for the desktop's
/// settings and to hear their changes, and waits up to
/// `settings_wait_ms` for them, read into `system`. Null when there's
/// no session bus (logged at info): the app runs on its own settings.
/// Blocks at most `connect_timeout_ms` + `settings_wait_ms`. Caller
/// `deinit`s (`Ui.connectDesktop` does it all).
pub fn open(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, system: *System) error{OutOfMemory}!?Desktop {
    const conn = Connection.openSession(gpa, env, connect_timeout_ms) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        log.info("no session bus ({t}): the desktop's settings aren't followed", .{e});
        return null;
    };
    var d = start(gpa, conn) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        log.info("the session bus didn't take our calls ({t}): the desktop's settings aren't followed", .{e});
        return null;
    };
    errdefer d.deinit();
    if (sandboxed()) d.notifier = .portal;
    const deadline = nowMs() + settings_wait_ms;
    while (d.settings_serial != 0 and !d.gone) {
        _ = try d.poll(system);
        const left = deadline - nowMs();
        if (d.settings_serial == 0 or left <= 0) break;
        var fds = [_]linux.pollfd{.{ .fd = d.conn.fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, @intCast(left));
    }
    return d;
}

/// Takes `conn`, connected to a bus, and sends the AddMatch for
/// `SettingChanged`, then `ReadAll`; `poll` takes their answers. Closes
/// `conn` on failure.
pub fn start(gpa: std.mem.Allocator, conn: Connection) Connection.Error!Desktop {
    var d: Desktop = .{ .gpa = gpa, .conn = conn };
    errdefer d.deinit();
    try d.sendAddMatch(match_rule);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var w: wire.Writer = .init(gpa, &body);
    const names = try w.beginArray('s');
    for (settings.namespaces) |n| try w.string(n);
    try w.endArray(names);
    d.settings_serial = try d.call(settings_iface, "ReadAll", .{ .signature = "as", .bytes = body.items });
    return d;
}

/// Hangs up and frees everything.
pub fn deinit(d: *Desktop) void {
    for (d.opens.items) |o| d.freeOpen(o);
    d.opens.deinit(d.gpa);
    for (d.inhibits.items) |i| d.gpa.free(i.handle);
    d.inhibits.deinit(d.gpa);
    d.opened.deinit(d.gpa);
    for (d.notes.items) |n| d.freeNote(n);
    d.notes.deinit(d.gpa);
    d.actions.deinit(d.gpa);
    d.conn.deinit();
    d.* = undefined;
}

/// The fd a frame loop waits on: readable when a message came. -1 once
/// the bus is gone.
pub fn fd(d: *const Desktop) linux.fd_t {
    return if (d.gone) -1 else d.conn.fd;
}

/// Calls `member` of `interface` on the portal's object with `body`;
/// returns the call's serial, which its reply names. For the portals
/// zui talks to.
pub fn call(d: *Desktop, interface: []const u8, member: []const u8, body: Connection.Body) Connection.Error!u32 {
    return d.conn.call(.{ .destination = bus_name, .path = object_path, .interface = interface, .member = member }, body);
}

/// What opening a link or a file fails with before it is sent.
pub const OpenError = open_uri.Error;

/// Asks the portal to open `uri` in the app the user picked for its
/// kind (`OpenURI`); a `file:` URI opens as the file it names
/// (`openFile`). Returns at once with the open's id; how it went comes
/// later in `opened` (`Frame.opened`). `UnsafeUri` for a scheme
/// `open_uri.check` refuses: nothing is sent.
pub fn openUri(d: *Desktop, uri: []const u8) OpenError!u32 {
    if (try open_uri.check(uri) == .file) {
        var buf: [linux.PATH_MAX]u8 = undefined;
        const path = open_uri.filePath(uri, &buf) orelse return error.CantOpenFile; // another host, a bad escape
        return d.openFile(path);
    }
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    writeOpen(&w, uri) catch |e| return if (e == error.Invalid) error.UnsafeUri else error.OutOfMemory; // UTF-8 without NULs: check said so
    return d.request("OpenURI", .{ .signature = "ssa{sv}", .bytes = body.items });
}

/// Asks the portal to open the file at `path` (relative to the working
/// directory) in the app the user picked for its type (`OpenFile`): the
/// portal gets an fd for it, not the path. Returns at once with the
/// open's id; how it went comes in `opened`. `CantOpenFile` when it
/// can't be opened here (logged at info).
pub fn openFile(d: *Desktop, path: []const u8) OpenError!u32 {
    return d.requestFd("OpenFile", path);
}

/// Asks the portal to show the folder holding `path` in the file
/// manager, `path` selected (`OpenDirectory`, portal version 3; an
/// older one answers with an error: `failed`). As `openFile`.
pub fn openDirectory(d: *Desktop, path: []const u8) OpenError!u32 {
    return d.requestFd("OpenDirectory", path);
}

/// Shows `n` outside the window (`Frame.notify`), through the
/// notification server or the portal (`notifier`). The same id again
/// replaces it. Returns once sent; actions picked on it come in
/// `actions`. `InvalidNotification` when `notification.check` refuses
/// it: nothing is sent. A service that refuses it is logged at info.
pub fn notify(d: *Desktop, n: notification.Notification) notification.Error!void {
    try notification.check(n);
    if (d.gone) return error.NoPortal;
    try d.watchNotes();
    // A notification already sent under this id is updated in place: the
    // portal by its id, the server by its own (once it said it).
    var reuse = d.findNote(n.id);
    if (reuse) |i| if (d.notifier == .server and d.notes.items[i].serial != 0) {
        d.notes.items[i].stale = true; // its id is on its way: closed when it comes
        reuse = null;
    };
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    const replaces = if (reuse) |i| d.notes.items[i].server_id else 0;
    (switch (d.notifier) {
        .portal => notification.writePortal(&w, n),
        .server => notification.writeFdo(&w, n, replaces),
    }) catch |e| return if (e == error.Invalid) error.InvalidNotification else error.OutOfMemory; // check said so
    const default_action = try d.gpa.dupe(u8, n.default_action);
    errdefer d.gpa.free(default_action);
    if (reuse == null) try d.notes.ensureUnusedCapacity(d.gpa, 1);
    const id: []u8 = if (reuse == null) try d.gpa.dupe(u8, n.id) else &.{};
    errdefer d.gpa.free(id);
    const serial = (switch (d.notifier) {
        .portal => d.call(notification_iface, "AddNotification", .{ .signature = "sa{sv}", .bytes = body.items }),
        .server => d.callServer("Notify", .{ .signature = "susssasa{sv}i", .bytes = body.items }),
    }) catch |e| return d.notifyFailed(e);
    if (reuse) |i| {
        const note = &d.notes.items[i];
        d.gpa.free(note.default_action);
        note.default_action = default_action;
        note.serial = serial;
        return;
    }
    if (d.notes.items.len == max_notes) d.freeNote(d.notes.orderedRemove(0));
    d.notes.appendAssumeCapacity(.{ .id = id, .default_action = default_action, .serial = serial });
}

/// Takes the notification `id` away (`Frame.withdraw`); its actions are
/// no longer heard. One the server hasn't numbered yet is closed when
/// it does. `InvalidNotification` for an id `notification.check` would
/// refuse.
pub fn withdraw(d: *Desktop, id: []const u8) notification.Error!void {
    notification.check(.{ .id = id, .title = "" }) catch return error.InvalidNotification;
    if (d.gone) return error.NoPortal;
    if (d.notifier == .portal) {
        // Sent whatever we know: a sandboxed app's notifications outlive it.
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(d.gpa);
        var w: wire.Writer = .init(d.gpa, &body);
        w.string(id) catch return error.OutOfMemory; // check said it's a string
        _ = d.call(notification_iface, "RemoveNotification", .{ .signature = "s", .bytes = body.items }) catch |e| return d.notifyFailed(e);
        if (d.findNote(id)) |i| d.freeNote(d.notes.orderedRemove(i));
        return;
    }
    const i = d.findNote(id) orelse return;
    const note = &d.notes.items[i];
    if (note.server_id != 0) d.closeServer(note.server_id) catch |e| return d.notifyFailed(e);
    if (note.serial != 0) note.stale = true else d.freeNote(d.notes.orderedRemove(i));
}

/// The live (not stale) note for `id`.
fn findNote(d: *const Desktop, id: []const u8) ?usize {
    for (d.notes.items, 0..) |note, i| if (!note.stale and std.mem.eql(u8, note.id, id)) return i;
    return null;
}

fn freeNote(d: *Desktop, note: Note) void {
    d.gpa.free(note.id);
    d.gpa.free(note.default_action);
}

/// Sends the AddMatch for the notifier's signals, once.
fn watchNotes(d: *Desktop) notification.Error!void {
    if (d.watching_notes) return;
    d.sendAddMatch(switch (d.notifier) {
        .portal => portal_notification_match,
        .server => server_match,
    }) catch |e| return d.notifyFailed(e);
    d.watching_notes = true;
}

/// Calls `member` on the notification server.
fn callServer(d: *Desktop, member: []const u8, body: Connection.Body) Connection.Error!u32 {
    return d.conn.call(.{ .destination = server_name, .path = server_path, .interface = server_iface, .member = member }, body);
}

/// Asks the notification server to close its notification `id`.
fn closeServer(d: *Desktop, id: u32) Connection.Error!void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, id, .little); // the connection writes little-endian
    _ = try d.callServer("CloseNotification", .{ .signature = "u", .bytes = &buf });
}

fn notifyFailed(d: *Desktop, e: Connection.Error) notification.Error {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    _ = try d.lose(e);
    return error.NoPortal;
}

/// The answer to a Notify or AddNotification: the server's id for it
/// (closed at once if withdrawn meanwhile), or a refusal (logged at
/// info, forgotten). False if `m` isn't one.
fn takeNotifyReply(d: *Desktop, m: wire.Message) Connection.Error!bool {
    const h = m.header;
    const i = for (d.notes.items, 0..) |note, i| {
        if (note.serial != 0 and note.serial == h.fields.reply_serial) break i;
    } else return false;
    if (h.kind == .@"error") {
        log.info("the notification wasn't shown ({s})", .{h.fields.error_name orelse "?"});
        d.freeNote(d.notes.orderedRemove(i));
        return true;
    }
    const sender = h.fields.sender orelse "";
    @memcpy(d.notifier_buf[0..sender.len], sender); // a bus name: at most 255 bytes (decode checks)
    d.notifier_len = @intCast(sender.len);
    d.has_notifier = true;
    const note = &d.notes.items[i];
    note.serial = 0;
    if (d.notifier == .server) {
        var r = m.reader();
        note.server_id = r.uint32() catch {
            log.info("the notification server's reply isn't (u)", .{});
            d.freeNote(d.notes.orderedRemove(i));
            return true;
        };
        if (note.stale) {
            try d.closeServer(note.server_id);
            d.freeNote(d.notes.orderedRemove(i));
        }
    }
    return true;
}

/// A signal from the notifier: an action picked (the portal's
/// `ActionInvoked(s id, s action, av)`, the server's
/// `ActionInvoked(u id, s action)`, "default" for a click on the
/// notification) or the server's `NotificationClosed(u id, u reason)`.
/// Only from the service that answered our notifications, on its path.
/// False if `m` isn't one.
fn takeNoteSignal(d: *Desktop, m: wire.Message) Connection.Error!bool {
    const f = m.header.fields;
    const iface = f.interface orelse "";
    const member = f.member orelse "";
    const portal = std.mem.eql(u8, iface, notification_iface);
    if (!portal and !std.mem.eql(u8, iface, server_iface)) return false;
    if (!d.has_notifier or !std.mem.eql(u8, f.sender orelse "", d.notifier_buf[0..d.notifier_len])) return true;
    if (!std.mem.eql(u8, f.path orelse "", if (portal) object_path else server_path)) return true;
    if (portal != (d.notifier == .portal)) return true;
    var r = m.reader();
    if (portal) {
        if (!std.mem.eql(u8, member, "ActionInvoked")) return true;
        const id = r.string() catch return true;
        const action = r.string() catch return true;
        if (d.findNote(id) != null) try d.addAction(id, action);
        return true;
    }
    const server_id = r.uint32() catch return true;
    const i = for (d.notes.items, 0..) |note, i| {
        if (!note.stale and note.server_id != 0 and note.server_id == server_id) break i;
    } else return true;
    const note = &d.notes.items[i];
    if (std.mem.eql(u8, member, "ActionInvoked")) {
        const action = r.string() catch return true;
        try d.addAction(note.id, if (std.mem.eql(u8, action, notification.fdo_default)) note.default_action else action);
    } else if (std.mem.eql(u8, member, "NotificationClosed")) {
        // Gone from the screen: a later notify makes a new one.
        if (note.serial != 0) note.server_id = 0 else d.freeNote(d.notes.orderedRemove(i));
    }
    return true;
}

/// Keeps a picked action for the next frame; an empty name (a click with
/// no default action), one too long, or past `max_actions` is dropped.
fn addAction(d: *Desktop, id: []const u8, name: []const u8) error{OutOfMemory}!void {
    if (d.actions.items.len >= max_actions) return;
    const a = notification.Action.init(id, name) orelse return;
    try d.actions.append(d.gpa, a);
}

/// The window the portal's dialogs (an app chooser) belong to: none.
// ponytail: the app chooser isn't tied to our window, so it may open
// behind it or elsewhere; export the surface with xdg-foreign
// (`zxdg_exporter_v2`) and pass "wayland:<handle>" to fix that, and an
// xdg-activation token (`activation_token`) so the opened app gets
// focus.
const parent_window = "";

/// `member` with an fd for `path` (opened `O_PATH`: the portal reads
/// where it points, never our access to it).
fn requestFd(d: *Desktop, member: []const u8, path: []const u8) OpenError!u32 {
    var buf: [linux.PATH_MAX]u8 = undefined;
    if (path.len >= buf.len or std.mem.indexOfScalar(u8, path, 0) != null) return error.CantOpenFile;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const rc = linux.open(buf[0..path.len :0], .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) {
        log.info("can't open {s} to show it ({t})", .{ path, linux.errno(rc) });
        return error.CantOpenFile;
    }
    const file: linux.fd_t = @intCast(rc);
    defer _ = linux.close(file); // the connection sends a copy
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    writeOpen(&w, null) catch |e| return if (e == error.Invalid) error.UnsafeUri else error.OutOfMemory;
    return d.request(member, .{ .signature = "sha{sv}", .bytes = body.items, .fds = &.{file} });
}

/// Sends an open to the OpenURI portal, after the AddMatch for the
/// `Response` its Request will send (the bus applies a connection's
/// messages in order, so the rule is in place before the portal sees
/// the call). Returns the open's id.
fn request(d: *Desktop, member: []const u8, body: Connection.Body) OpenError!u32 {
    if (d.gone) return error.NoPortal;
    if (!d.watching_requests) {
        d.sendAddMatch(request_match) catch |e| return d.sendFailed(e);
        d.watching_requests = true;
    }
    try d.opens.ensureUnusedCapacity(d.gpa, 1);
    const serial = d.call(open_uri_iface, member, body) catch |e| return d.sendFailed(e);
    const id = d.next_id;
    d.next_id +%= 1;
    if (d.next_id == 0) d.next_id = 1;
    d.opens.appendAssumeCapacity(.{ .id = id, .serial = serial });
    return id;
}

/// Asks the bus to route us what `rule` matches; its reply is ignored.
fn sendAddMatch(d: *Desktop, rule: []const u8) Connection.Error!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    w.string(rule) catch |e| return if (e == error.Invalid) error.Invalid else error.OutOfMemory;
    _ = try d.conn.call(.{
        .destination = "org.freedesktop.DBus",
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = "AddMatch",
    }, .{ .signature = "s", .bytes = body.items });
}

/// Holds off what `what` says (`Inhibit`: idle, sleep, logout, user
/// switch) for `reason` (shown to the user; one that isn't a D-Bus
/// string is left out), releasing what was held before; none releases
/// it all. The same as last time sends nothing, whatever the reason.
/// The portal answers later (`poll`); a refusal is logged at info.
// ponytail: a new reason alone isn't sent; send it again if apps show
// progress in it.
pub fn inhibit(d: *Desktop, what: Inhibit, reason: []const u8) error{OutOfMemory}!void {
    if (what == d.awake) return;
    d.awake = what;
    if (d.gone) return;
    var i: usize = 0;
    while (i < d.inhibits.items.len) {
        const held = &d.inhibits.items[i];
        if (held.handle.len == 0) {
            held.stale = true;
            i += 1;
        } else if (!try d.release(i)) return;
    }
    if (what.none()) return;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    writeInhibit(&w, what, reason) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            body.clearRetainingCapacity();
            writeInhibit(&w, what, "") catch return error.OutOfMemory;
        },
    };
    try d.inhibits.ensureUnusedCapacity(d.gpa, 1);
    const serial = d.call(inhibit_iface, "Inhibit", .{ .signature = "sua{sv}", .bytes = body.items }) catch |e| {
        _ = try d.lose(e);
        return;
    };
    d.inhibits.appendAssumeCapacity(.{ .serial = serial });
}

/// Inhibit's body: the parent window, the flags, the reason.
fn writeInhibit(w: *wire.Writer, what: Inhibit, reason: []const u8) wire.Writer.Error!void {
    try w.string(parent_window);
    try w.uint32(what.bits());
    const options = try w.beginArray('{');
    try w.structure();
    try w.string("reason");
    try w.variant("s");
    try w.string(reason);
    try w.endArray(options);
}

/// Closes inhibition `i`'s Request and forgets it. False when the bus
/// went (`lose` forgot them all).
fn release(d: *Desktop, i: usize) error{OutOfMemory}!bool {
    const held = d.inhibits.swapRemove(i);
    defer d.gpa.free(held.handle);
    _ = d.conn.call(.{ .destination = bus_name, .path = held.handle, .interface = request_iface, .member = "Close" }, .{}) catch |e| {
        _ = try d.lose(e);
        return false;
    };
    return true;
}

/// The Inhibit portal's answer to a call: its Request object (closed at
/// once if no longer wanted), or an error. False if `m` isn't one.
fn takeInhibitReply(d: *Desktop, m: wire.Message) Connection.Error!bool {
    const h = m.header;
    const i = for (d.inhibits.items, 0..) |held, i| {
        if (held.handle.len == 0 and held.serial == h.fields.reply_serial) break i;
    } else return false;
    if (h.kind == .@"error") {
        log.info("the Inhibit portal refused ({s}): the session may sleep or go idle", .{h.fields.error_name orelse "?"});
        _ = d.inhibits.swapRemove(i);
        return true;
    }
    var r = m.reader();
    const handle = r.objectPath() catch {
        log.info("the Inhibit portal's reply isn't (o)", .{});
        _ = d.inhibits.swapRemove(i);
        return true;
    };
    d.inhibits.items[i].handle = try d.gpa.dupe(u8, handle);
    if (d.inhibits.items[i].stale) _ = try d.release(i);
    return true;
}

/// An open's body: the parent window, `uri` or else fd 0, no options.
fn writeOpen(w: *wire.Writer, uri: ?[]const u8) wire.Writer.Error!void {
    try w.string(parent_window);
    if (uri) |u| try w.string(u) else try w.unixFd(0);
    try w.endArray(try w.beginArray('{'));
}

fn sendFailed(d: *Desktop, e: Connection.Error) OpenError {
    switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // This bus can't pass fds (every session bus can): the rest still works.
        error.NoFdPassing, error.Invalid => log.info("the session bus can't take this open ({t})", .{e}),
        else => _ = try d.lose(e),
    }
    return error.NoPortal;
}

/// The OpenURI portal's answer to an open: its Request object, or an
/// error (failed).
fn takeOpenReply(d: *Desktop, m: wire.Message) Connection.Error!void {
    const h = m.header;
    const i = for (d.opens.items, 0..) |o, i| {
        if (o.serial != 0 and o.serial == h.fields.reply_serial) break i;
    } else return; // AddMatch's, or not ours
    if (h.kind == .@"error") {
        log.info("the OpenURI portal refused an open ({s})", .{h.fields.error_name orelse "?"});
        return d.finish(i, .failed);
    }
    var r = m.reader();
    const handle = r.objectPath() catch {
        log.info("the OpenURI portal's reply isn't (o)", .{});
        return d.finish(i, .failed);
    };
    const o = &d.opens.items[i];
    o.handle = try d.gpa.dupe(u8, handle);
    o.sender = try d.gpa.dupe(u8, h.fields.sender orelse "");
    o.serial = 0;
}

/// A Request's `Response(u response, a{sv} results)`: 0 opened, 1 the
/// user cancelled, anything else failed. Only from the portal that made
/// the Request, on its path; it comes after the call's reply (one
/// sender's messages keep their order).
fn takeResponse(d: *Desktop, m: wire.Message) Connection.Error!void {
    const f = m.header.fields;
    const i = for (d.opens.items, 0..) |o, i| {
        if (o.serial == 0 and std.mem.eql(u8, o.handle, f.path orelse "") and std.mem.eql(u8, o.sender, f.sender orelse "")) break i;
    } else return;
    var r = m.reader();
    const response = r.uint32() catch 2;
    try d.finish(i, switch (response) {
        0 => .opened,
        1 => .cancelled,
        else => .failed,
    });
}

/// Open `i` is answered: its result goes to `opened`.
fn finish(d: *Desktop, i: usize, result: open_uri.Result) error{OutOfMemory}!void {
    const o = d.opens.swapRemove(i);
    d.freeOpen(o);
    try d.opened.append(d.gpa, .{ .id = o.id, .result = result });
}

fn freeOpen(d: *Desktop, o: Open) void {
    d.gpa.free(o.handle);
    d.gpa.free(o.sender);
}

/// Reads what came, without blocking: the settings (`ReadAll`'s reply)
/// and their changes, into `system`. Returns whether `system` changed.
/// A bus that hangs up or can't be trusted ends it (logged at info):
/// `fd` is -1 and polls do nothing.
pub fn poll(d: *Desktop, system: *System) error{OutOfMemory}!bool {
    if (d.gone) return false;
    const before = system.*;
    var hung_up = false;
    d.conn.receive() catch |e| switch (e) {
        error.Disconnected => hung_up = true, // whole messages read before it still count
        else => return d.lose(e),
    };
    if (d.conn.wantsWrite()) d.conn.flush() catch |e| return d.lose(e);
    while (true) {
        var m = (d.conn.next() catch |e| return d.lose(e)) orelse break;
        defer m.deinit(d.gpa);
        d.take(m.message, system) catch |e| return d.lose(e);
    }
    if (hung_up) _ = try d.lose(error.Disconnected);
    return !std.meta.eql(before, system.*);
}

/// One message: the settings, a change, or a call we don't serve.
fn take(d: *Desktop, m: wire.Message, system: *System) Connection.Error!void {
    const h = m.header;
    const f = h.fields;
    switch (h.kind) {
        .method_return, .@"error" => {
            if (d.settings_serial == 0 or f.reply_serial != d.settings_serial) {
                if (try d.takeInhibitReply(m)) return;
                if (try d.takeNotifyReply(m)) return;
                return d.takeOpenReply(m);
            }
            d.settings_serial = 0;
            if (h.kind == .@"error") {
                log.info("no Settings portal ({s}): the desktop's settings aren't followed", .{f.error_name orelse "?"});
                return;
            }
            const sender = f.sender orelse "";
            @memcpy(d.portal_buf[0..sender.len], sender); // a bus name: at most 255 bytes (decode checks)
            d.portal_len = @intCast(sender.len);
            d.has_settings = true;
            var r = m.reader();
            settings.readAll(system, &r) catch log.info("the Settings portal's reply isn't a{{sa{{sv}}}}: read as far as it goes", .{});
        },
        .signal => {
            if (std.mem.eql(u8, f.interface orelse "", request_iface) and std.mem.eql(u8, f.member orelse "", "Response")) return d.takeResponse(m);
            if (try d.takeNoteSignal(m)) return;
            if (!d.has_settings or !std.mem.eql(u8, f.sender orelse "", d.portal_buf[0..d.portal_len])) return;
            if (!std.mem.eql(u8, f.path orelse "", object_path) or
                !std.mem.eql(u8, f.interface orelse "", settings_iface) or
                !std.mem.eql(u8, f.member orelse "", "SettingChanged")) return;
            var r = m.reader();
            _ = settings.readChange(system, &r) catch log.info("a SettingChanged that isn't (ssv): ignored", .{});
        },
        .method_call => try d.conn.replyDefault(m),
        _ => {},
    }
}

fn lose(d: *Desktop, e: Connection.Error) error{OutOfMemory}!bool {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    log.info("the session bus is gone ({t}): the desktop's settings aren't followed", .{e});
    d.gone = true;
    // Opens on their way won't hear back.
    while (d.opens.items.len > 0) try d.finish(d.opens.items.len - 1, .failed);
    // The portal drops a caller's inhibitions when it leaves the bus.
    for (d.inhibits.items) |i| d.gpa.free(i.handle);
    d.inhibits.clearRetainingCapacity();
    // Notifications stay on the screen; their actions aren't heard.
    for (d.notes.items) |n| d.freeNote(n);
    d.notes.clearRetainingCapacity();
    return false;
}

/// Whether the app runs in a Flatpak sandbox (the file Flatpak puts at
/// the root): its notifications go through the portal.
// ponytail: Flatpak only; a Snap talks to the notification server, which
// its `desktop` plug allows.
fn sandboxed() bool {
    return linux.errno(linux.access("/.flatpak-info", linux.F_OK)) == .SUCCESS;
}

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

const testing = std.testing;
const test_bus = @import("../dbus/test_bus.zig");

/// A desktop on one end of a socket pair and the bus on the other, both
/// peer-to-peer (no handshake): the test plays the bus and the portal.
const Pair = struct {
    desktop: Desktop,
    bus: Connection,

    fn init() !Pair {
        return initFds(false);
    }

    /// As `init`; `fds`: whether fds may be passed.
    fn initFds(fds: bool) !Pair {
        var sp: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp)) != .SUCCESS) return error.TestSocket;
        const desktop = try start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = fds, .guid = @splat('0') });
        return .{ .desktop = desktop, .bus = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = fds, .guid = @splat('0') } };
    }

    /// Answers the AddMatch for `Request.Response` the first open sends.
    fn takeRequestMatch(p: *Pair) !void {
        var add = try test_bus.waitMessage(&p.bus);
        defer add.deinit(testing.allocator);
        try testing.expectEqualStrings("AddMatch", add.message.header.fields.member.?);
        var r = add.message.reader();
        try testing.expectEqualStrings(request_match, try r.string());
        try p.bus.reply(add.message, .{});
    }

    /// Reads an open: a call of `member` on the OpenURI portal, with an
    /// empty parent window and no options. Caller frees.
    fn takeOpen(p: *Pair, member: []const u8) !Connection.Received {
        const m = try test_bus.waitMessage(&p.bus);
        const f = m.message.header.fields;
        try testing.expectEqualStrings(bus_name, f.destination.?);
        try testing.expectEqualStrings(object_path, f.path.?);
        try testing.expectEqualStrings(open_uri_iface, f.interface.?);
        try testing.expectEqualStrings(member, f.member.?);
        var r = m.message.reader();
        try testing.expectEqualStrings("", try r.string());
        return m;
    }

    /// Answers an open with its Request object, `handle`.
    fn answerOpen(p: *Pair, m: wire.Message, handle: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.objectPath(handle);
        try p.bus.reply(m, .{ .signature = "o", .bytes = body.items });
    }

    /// The portal says how the open on `handle` went (`Response`).
    fn respond(p: *Pair, handle: []const u8, response: u32) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.uint32(response);
        const a = try w.beginArray('{');
        try w.endArray(a);
        try p.bus.signal(handle, request_iface, "Response", .{ .signature = "ua{sv}", .bytes = body.items });
    }

    /// Polls once and expects `want` among the answered opens, taking them.
    fn expectOpened(p: *Pair, want: []const open_uri.Opened) !void {
        var s: System = .{};
        _ = try p.desktop.poll(&s);
        try testing.expectEqualSlices(open_uri.Opened, want, p.desktop.opened.items);
        p.desktop.opened.clearRetainingCapacity();
    }

    fn deinit(p: *Pair) void {
        p.desktop.deinit();
        p.bus.deinit();
    }

    /// Reads the AddMatch (answered) and the ReadAll (returned, unanswered).
    fn takeCalls(p: *Pair) !Connection.Received {
        var add = try test_bus.waitMessage(&p.bus);
        defer add.deinit(testing.allocator);
        try testing.expectEqualStrings("AddMatch", add.message.header.fields.member.?);
        var r = add.message.reader();
        try testing.expectEqualStrings(match_rule, try r.string());
        try p.bus.reply(add.message, .{});
        const read = try test_bus.waitMessage(&p.bus);
        const f = read.message.header.fields;
        try testing.expectEqualStrings(bus_name, f.destination.?);
        try testing.expectEqualStrings(object_path, f.path.?);
        try testing.expectEqualStrings(settings_iface, f.interface.?);
        try testing.expectEqualStrings("ReadAll", f.member.?);
        return read;
    }

    /// Answers `call` with color-scheme `scheme` (`ReadAll`'s reply).
    fn answer(p: *Pair, read: wire.Message, scheme: u32) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        const outer = try w.beginArray('{');
        try w.structure();
        try w.string("org.freedesktop.appearance");
        const inner = try w.beginArray('{');
        try w.structure();
        try w.string("color-scheme");
        try w.variant("u");
        try w.uint32(scheme);
        try w.endArray(inner);
        try w.endArray(outer);
        try p.bus.reply(read, .{ .signature = "a{sa{sv}}", .bytes = body.items });
    }

    /// Sends `SettingChanged` for color-scheme.
    fn change(p: *Pair, scheme: u32) !void {
        try p.bus.signal(object_path, settings_iface, "SettingChanged", try schemeBody(scheme));
    }
};

var change_buf: [128]u8 = undefined;

fn schemeBody(scheme: u32) !Connection.Body {
    var list: std.ArrayList(u8) = .initBuffer(&change_buf);
    var w: wire.Writer = .init(std.testing.failing_allocator, &list);
    try w.string("org.freedesktop.appearance");
    try w.string("color-scheme");
    try w.variant("u");
    try w.uint32(scheme);
    return .{ .signature = "ssv", .bytes = list.items };
}

test "the settings come from ReadAll, then follow SettingChanged" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var s: System = .{};
    try testing.expect(!try p.desktop.poll(&s)); // nothing answered yet
    try p.answer(read.message, 2);
    try testing.expect(try p.desktop.poll(&s));
    try testing.expectEqual(.light, s.color_scheme.?);
    try p.change(1);
    try testing.expect(try p.desktop.poll(&s));
    try testing.expectEqual(.dark, s.color_scheme.?);
    try testing.expect(p.desktop.fd() >= 0);
}

test "a SettingChanged before the settings came, or from another path, is ignored" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var s: System = .{};
    try p.change(1); // not from a portal that answered yet
    try testing.expect(!try p.desktop.poll(&s));
    try testing.expectEqual(null, s.color_scheme);
    try p.answer(read.message, 2);
    try p.bus.signal("/elsewhere", settings_iface, "SettingChanged", try schemeBody(1));
    try testing.expect(try p.desktop.poll(&s));
    try testing.expectEqual(.light, s.color_scheme.?);
}

test "no Settings portal: an error reply leaves the settings alone" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try p.bus.replyError(read.message, "org.freedesktop.DBus.Error.ServiceUnknown", "no portal");
    var s: System = .{};
    try testing.expect(!try p.desktop.poll(&s));
    try testing.expectEqual(System{}, s);
    try testing.expectEqual(0, p.desktop.settings_serial);
    try testing.expect(!p.desktop.gone);
}

test "a bus that hangs up ends it quietly: fd -1, polls do nothing" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    p.bus.deinit();
    var s: System = .{};
    try testing.expect(!try p.desktop.poll(&s));
    try testing.expect(p.desktop.gone);
    try testing.expectEqual(-1, p.desktop.fd());
    try testing.expect(!try p.desktop.poll(&s));
}

const handle_a = "/org/freedesktop/portal/desktop/request/1_42/a";
const handle_b = "/org/freedesktop/portal/desktop/request/1_42/b";

test "a link goes to OpenURI; the Response on its Request says it opened" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const id = try p.desktop.openUri("https://example.org/?q=1");
    try p.takeRequestMatch(); // before the call, so no Response is missed
    var m = try p.takeOpen("OpenURI");
    defer m.deinit(testing.allocator);
    try testing.expectEqualStrings("ssa{sv}", m.message.header.fields.signature);
    var r = m.message.reader();
    _ = try r.string();
    try testing.expectEqualStrings("https://example.org/?q=1", try r.string());
    var options = try r.array();
    try testing.expect(options.peek() == null);
    try p.expectOpened(&.{}); // nothing answered yet
    try p.answerOpen(m.message, handle_a);
    try p.expectOpened(&.{});
    try p.respond(handle_a, 0);
    try p.expectOpened(&.{.{ .id = id, .result = .opened }});
    try testing.expectEqual(0, p.desktop.opens.items.len);
}

test "cancelled, failed, an error reply: each open hears its own" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const a = try p.desktop.openUri("mailto:someone@example.org");
    try p.takeRequestMatch();
    var ma = try p.takeOpen("OpenURI");
    defer ma.deinit(testing.allocator);
    const b = try p.desktop.openUri("http://example.org");
    var mb = try p.takeOpen("OpenURI"); // one AddMatch for all opens
    defer mb.deinit(testing.allocator);
    const c = try p.desktop.openUri("https://example.org");
    var mc = try p.takeOpen("OpenURI");
    defer mc.deinit(testing.allocator);
    try testing.expect(a != b and b != c and a != 0);
    try p.answerOpen(ma.message, handle_a);
    try p.answerOpen(mb.message, handle_b);
    try p.bus.replyError(mc.message, "org.freedesktop.DBus.Error.UnknownMethod", "no OpenURI");
    try p.expectOpened(&.{.{ .id = c, .result = .failed }});
    try p.respond(handle_b, 1);
    try p.respond("/org/freedesktop/portal/desktop/request/1_42/other", 0); // not ours
    try p.respond(handle_a, 2);
    try p.expectOpened(&.{ .{ .id = b, .result = .cancelled }, .{ .id = a, .result = .failed } });
}

test "a link with another scheme is refused and nothing is sent" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try testing.expectError(error.UnsafeUri, p.desktop.openUri("javascript:alert(1)"));
    try testing.expectError(error.CantOpenFile, p.desktop.openFile("/nonexistent/zui-test"));
    _ = try p.desktop.openUri("https://example.org");
    try p.takeRequestMatch();
    var m = try p.takeOpen("OpenURI"); // the first thing sent
    m.deinit(testing.allocator);
}

test "a file goes to OpenFile as an fd, a folder to OpenDirectory; file: links are files" {
    var p: Pair = try .initFds(true);
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const cases = [_]struct { member: []const u8, path: []const u8 }{
        .{ .member = "OpenFile", .path = "/dev/null" },
        .{ .member = "OpenFile", .path = "/dev/null" },
        .{ .member = "OpenDirectory", .path = "/dev/null" },
    };
    for (cases, 0..) |case, i| {
        const id = switch (i) {
            0 => try p.desktop.openFile(case.path),
            1 => try p.desktop.openUri("file:///dev/n%75ll"),
            else => try p.desktop.openDirectory(case.path),
        };
        if (i == 0) try p.takeRequestMatch();
        var m = try p.takeOpen(case.member);
        defer m.deinit(testing.allocator);
        try testing.expectEqualStrings("sha{sv}", m.message.header.fields.signature);
        var r = m.message.reader();
        _ = try r.string();
        const got = m.takeFd(try r.unixFd()) orelse return error.TestNoFd;
        defer _ = linux.close(got);
        var proc: [32]u8 = undefined;
        var link: [64]u8 = undefined;
        const n = linux.readlink(try std.fmt.bufPrintSentinel(&proc, "/proc/self/fd/{d}", .{got}, 0), &link, link.len);
        try testing.expectEqualStrings(case.path, link[0..n]);
        try p.answerOpen(m.message, handle_a);
        try p.respond(handle_a, 0);
        try p.expectOpened(&.{.{ .id = id, .result = .opened }});
    }
}

test "the bus gone with opens on their way: they failed, and no more are sent" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    const id = try p.desktop.openUri("https://example.org");
    p.bus.deinit();
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqualSlices(open_uri.Opened, &.{.{ .id = id, .result = .failed }}, p.desktop.opened.items);
    try testing.expectError(error.NoPortal, p.desktop.openUri("https://example.org"));
}

/// Reads an Inhibit call: no parent window, `flags`, the options with
/// `reason`. Caller frees.
fn takeInhibit(p: *Pair, flags: u32, reason: []const u8) !Connection.Received {
    var m = try test_bus.waitMessage(&p.bus);
    errdefer m.deinit(testing.allocator);
    const f = m.message.header.fields;
    try testing.expectEqualStrings(bus_name, f.destination.?);
    try testing.expectEqualStrings(object_path, f.path.?);
    try testing.expectEqualStrings(inhibit_iface, f.interface.?);
    try testing.expectEqualStrings("Inhibit", f.member.?);
    try testing.expectEqualStrings("sua{sv}", f.signature);
    var r = m.message.reader();
    try testing.expectEqualStrings("", try r.string());
    try testing.expectEqual(flags, try r.uint32());
    var options = try r.array();
    var entry = try options.structure();
    try testing.expectEqualStrings("reason", try entry.string());
    var v = try entry.variant();
    try testing.expectEqualStrings(reason, try v.string());
    try testing.expect(options.peek() == null);
    return m;
}

/// Reads a `Close` on the Request `handle`, answered.
fn takeClose(p: *Pair, handle: []const u8) !void {
    var m = try test_bus.waitMessage(&p.bus);
    defer m.deinit(testing.allocator);
    const f = m.message.header.fields;
    try testing.expectEqualStrings(handle, f.path.?);
    try testing.expectEqualStrings(request_iface, f.interface.?);
    try testing.expectEqualStrings("Close", f.member.?);
    try p.bus.reply(m.message, .{});
}

/// Nothing more was sent to the bus.
fn expectQuiet(p: *Pair) !void {
    try p.bus.receive();
    var m = try p.bus.next();
    if (m) |*got| {
        defer got.deinit(testing.allocator);
        std.debug.print("unexpected {?s}\n", .{got.message.header.fields.member});
        return error.TestUnexpectedMessage;
    }
}

test "keeping awake: Inhibit with the flags and reason; a change closes the old Request; none closes it" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try p.desktop.inhibit(.{ .idle = true, .sleep = true }, "Exporting");
    var a = try takeInhibit(&p, 12, "Exporting");
    defer a.deinit(testing.allocator);
    try p.answerOpen(a.message, handle_a);
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try p.desktop.inhibit(.{ .idle = true, .sleep = true }, "Exporting"); // the same: nothing sent
    try expectQuiet(&p);
    try p.desktop.inhibit(.{ .idle = true }, "Playing");
    try takeClose(&p, handle_a);
    var b = try takeInhibit(&p, 8, "Playing");
    defer b.deinit(testing.allocator);
    try p.answerOpen(b.message, handle_b);
    _ = try p.desktop.poll(&s);
    try p.desktop.inhibit(.{}, "");
    try takeClose(&p, handle_b);
    try expectQuiet(&p);
    _ = try p.desktop.poll(&s); // the Closes' replies: nothing to do
    try testing.expectEqual(0, p.desktop.inhibits.items.len);
    try testing.expectEqual(0, p.desktop.opened.items.len);
}

test "released before the portal answered: the Request is closed when it comes" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try p.desktop.inhibit(.{ .sleep = true }, "Building");
    var a = try takeInhibit(&p, 4, "Building");
    defer a.deinit(testing.allocator);
    try p.desktop.inhibit(.{}, "");
    try expectQuiet(&p); // no Request to close yet
    try p.answerOpen(a.message, handle_a);
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try takeClose(&p, handle_a);
    try testing.expectEqual(0, p.desktop.inhibits.items.len);
}

test "the portal refuses an Inhibit: nothing held, not asked again for the same" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try p.desktop.inhibit(.{ .idle = true }, "bad \x00 reason"); // not a D-Bus string: sent without
    var a = try takeInhibit(&p, 8, "");
    defer a.deinit(testing.allocator);
    try p.bus.replyError(a.message, "org.freedesktop.DBus.Error.UnknownMethod", "no Inhibit");
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqual(0, p.desktop.inhibits.items.len);
    try p.desktop.inhibit(.{ .idle = true }, "bad \x00 reason");
    try expectQuiet(&p);
    try testing.expect(!p.desktop.gone);
}

test "the bus gone while holding: nothing kept, nothing sent" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    try p.desktop.inhibit(.{ .idle = true }, "x");
    p.bus.deinit();
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqual(0, p.desktop.inhibits.items.len);
    try p.desktop.inhibit(.{ .sleep = true }, "y");
    try testing.expectEqual(0, p.desktop.inhibits.items.len);
}

/// Reads the AddMatch the first notification sends, for `rule`; answered.
fn takeMatch(p: *Pair, rule: []const u8) !void {
    var add = try test_bus.waitMessage(&p.bus);
    defer add.deinit(testing.allocator);
    try testing.expectEqualStrings("AddMatch", add.message.header.fields.member.?);
    var r = add.message.reader();
    try testing.expectEqualStrings(rule, try r.string());
    try p.bus.reply(add.message, .{});
}

/// Reads a call of `member` on `interface` at `path`. Caller frees.
fn takeCall(p: *Pair, path: []const u8, interface: []const u8, member: []const u8) !Connection.Received {
    var m = try test_bus.waitMessage(&p.bus);
    errdefer m.deinit(testing.allocator);
    const f = m.message.header.fields;
    try testing.expectEqualStrings(path, f.path.?);
    try testing.expectEqualStrings(interface, f.interface.?);
    try testing.expectEqualStrings(member, f.member.?);
    return m;
}

/// Polls once and expects `want` (id, action) among the picked actions,
/// taking them.
fn expectActions(p: *Pair, want: []const [2][]const u8) !void {
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    const got = p.desktop.actions.items;
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, *g| {
        try testing.expectEqualStrings(w[0], g.id());
        try testing.expectEqualStrings(w[1], g.name());
    }
    p.desktop.actions.clearRetainingCapacity();
}

/// The portal's `ActionInvoked(s id, s action, av parameter)`.
fn portalAction(p: *Pair, id: []const u8, action: []const u8) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.string(id);
    try w.string(action);
    try w.endArray(try w.beginArray('v'));
    try p.bus.signal(object_path, notification_iface, "ActionInvoked", .{ .signature = "ssav", .bytes = body.items });
}

/// The notification server's `ActionInvoked(u id, s action)`, or
/// `NotificationClosed(u id, u reason)` when `action` is null.
fn serverSignal(p: *Pair, id: u32, action: ?[]const u8) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.uint32(id);
    if (action) |a| try w.string(a) else try w.uint32(2);
    if (action != null)
        try p.bus.signal(server_path, server_iface, "ActionInvoked", .{ .signature = "us", .bytes = body.items })
    else
        try p.bus.signal(server_path, server_iface, "NotificationClosed", .{ .signature = "uu", .bytes = body.items });
}

/// Answers a Notify with the server's id for it.
fn answerNotify(p: *Pair, m: wire.Message, id: u32) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.uint32(id);
    try p.bus.reply(m, .{ .signature = "u", .bytes = body.items });
}

const build_done: notification.Notification = .{
    .id = "build-done",
    .title = "zui test",
    .body = "Build done",
    .default_action = "show",
    .buttons = &.{.{ .label = "Open", .action = "open" }},
};

test "portal: AddNotification with the id, then the actions picked on it come back once" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    p.desktop.notifier = .portal;
    try p.desktop.notify(build_done);
    try takeMatch(&p, portal_notification_match);
    var m = try takeCall(&p, object_path, notification_iface, "AddNotification");
    defer m.deinit(testing.allocator);
    try testing.expectEqualStrings("sa{sv}", m.message.header.fields.signature);
    var r = m.message.reader();
    try testing.expectEqualStrings("build-done", try r.string());
    try p.bus.reply(m.message, .{});
    try p.expectOpened(&.{});
    try portalAction(&p, "build-done", "open");
    try portalAction(&p, "someone-else", "open"); // not ours
    try portalAction(&p, "build-done", "show");
    try expectActions(&p, &.{ .{ "build-done", "open" }, .{ "build-done", "show" } });
    try expectActions(&p, &.{});
    try p.desktop.withdraw("build-done");
    var rm = try takeCall(&p, object_path, notification_iface, "RemoveNotification");
    defer rm.deinit(testing.allocator);
    var rr = rm.message.reader();
    try testing.expectEqualStrings("build-done", try rr.string());
    try portalAction(&p, "build-done", "open"); // withdrawn: no longer ours
    try expectActions(&p, &.{});
}

test "a signal from anyone but the service that answered is ignored" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    p.desktop.notifier = .portal;
    try p.desktop.notify(build_done);
    try portalAction(&p, "build-done", "open"); // before the portal answered
    try expectActions(&p, &.{});
    try takeMatch(&p, portal_notification_match);
    var m = try takeCall(&p, object_path, notification_iface, "AddNotification");
    defer m.deinit(testing.allocator);
    try p.bus.reply(m.message, .{});
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    // The portal answered as ":1.7"; this test's bus sends no sender.
    @memcpy(p.desktop.notifier_buf[0..4], ":1.7");
    p.desktop.notifier_len = 4;
    try portalAction(&p, "build-done", "open");
    try expectActions(&p, &.{});
}

test "server: Notify, its id kept; the default action, buttons, replace and close" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try testing.expectEqual(.server, p.desktop.notifier); // a host app
    try p.desktop.notify(build_done);
    try takeMatch(&p, server_match);
    var m = try takeCall(&p, server_path, server_iface, "Notify");
    defer m.deinit(testing.allocator);
    try testing.expectEqualStrings(server_name, m.message.header.fields.destination.?);
    try testing.expectEqualStrings("susssasa{sv}i", m.message.header.fields.signature);
    try answerNotify(&p, m.message, 41);
    try serverSignal(&p, 41, "default");
    try serverSignal(&p, 41, "open");
    try serverSignal(&p, 40, "open"); // not ours
    try expectActions(&p, &.{ .{ "build-done", "show" }, .{ "build-done", "open" } });
    // The same id again replaces it.
    try p.desktop.notify(build_done);
    var again = try takeCall(&p, server_path, server_iface, "Notify");
    defer again.deinit(testing.allocator);
    var r = again.message.reader();
    _ = try r.string();
    try testing.expectEqual(41, try r.uint32());
    try answerNotify(&p, again.message, 41);
    try p.desktop.withdraw("build-done");
    var close = try takeCall(&p, server_path, server_iface, "CloseNotification");
    defer close.deinit(testing.allocator);
    var cr = close.message.reader();
    try testing.expectEqual(41, try cr.uint32());
    try serverSignal(&p, 41, "open");
    try expectActions(&p, &.{});
    try testing.expectEqual(0, p.desktop.notes.items.len);
}

test "server: closed by the user, then the same id is a new notification" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try p.desktop.notify(build_done);
    try takeMatch(&p, server_match);
    var m = try takeCall(&p, server_path, server_iface, "Notify");
    defer m.deinit(testing.allocator);
    try answerNotify(&p, m.message, 5);
    try serverSignal(&p, 5, null);
    try expectActions(&p, &.{});
    try testing.expectEqual(0, p.desktop.notes.items.len);
    try p.desktop.notify(build_done);
    var again = try takeCall(&p, server_path, server_iface, "Notify");
    defer again.deinit(testing.allocator);
    var r = again.message.reader();
    _ = try r.string();
    try testing.expectEqual(0, try r.uint32());
}

test "server: withdrawn before the server answered: closed when its id comes" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try p.desktop.notify(build_done);
    try p.desktop.withdraw("build-done");
    try takeMatch(&p, server_match);
    var m = try takeCall(&p, server_path, server_iface, "Notify");
    defer m.deinit(testing.allocator);
    try expectQuiet(&p);
    try answerNotify(&p, m.message, 9);
    try expectActions(&p, &.{});
    var close = try takeCall(&p, server_path, server_iface, "CloseNotification");
    defer close.deinit(testing.allocator);
    var cr = close.message.reader();
    try testing.expectEqual(9, try cr.uint32());
    try testing.expectEqual(0, p.desktop.notes.items.len);
}

test "notifying: refused ones send nothing; an error reply forgets it; no bus is NoPortal" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var bad = build_done;
    bad.buttons = &.{ bad.buttons[0], bad.buttons[0], bad.buttons[0], bad.buttons[0] };
    try testing.expectError(error.InvalidNotification, p.desktop.notify(bad));
    try testing.expectError(error.InvalidNotification, p.desktop.withdraw(""));
    try expectQuiet(&p);
    try p.desktop.notify(build_done);
    try takeMatch(&p, server_match);
    var m = try takeCall(&p, server_path, server_iface, "Notify");
    defer m.deinit(testing.allocator);
    try p.bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "no server");
    try expectActions(&p, &.{});
    try testing.expectEqual(0, p.desktop.notes.items.len);
    p.bus.deinit();
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectError(error.NoPortal, p.desktop.notify(build_done));
}

test "live: one test-labelled notification, shown and withdrawn at once (ZUI_NOTIFY_LIVE=1)" {
    if (testing.environ.getPosix("ZUI_NOTIFY_LIVE") == null) return error.SkipZigTest;
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var s: System = .{};
    var d = (try open(testing.allocator, &env, &s)) orelse return error.SkipZigTest;
    defer d.deinit();
    try d.notify(.{ .id = "zui-live", .title = "zui test", .body = "zui test notification, withdrawn at once", .app_name = "zui test", .buttons = &.{.{ .label = "zui test", .action = "test" }} });
    const deadline = nowMs() + 2000;
    while (d.notes.items.len > 0 and d.notes.items[0].serial != 0 and nowMs() < deadline) {
        var fds = [_]linux.pollfd{.{ .fd = d.fd(), .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 100);
        _ = try d.poll(&s);
    }
    std.debug.print("\nnotify live: via {t}, server id {d}, from {s}\n", .{ d.notifier, if (d.notes.items.len > 0) d.notes.items[0].server_id else 0, d.notifier_buf[0..d.notifier_len] });
    try testing.expect(d.notes.items.len == 1 and d.notes.items[0].serial == 0);
    try d.withdraw("zui-live");
    // Stay a moment, for the NotificationClosed (a bus monitor shows it).
    const until = nowMs() + 500;
    while (nowMs() < until) {
        var fds = [_]linux.pollfd{.{ .fd = d.fd(), .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 100);
        _ = try d.poll(&s);
    }
}
