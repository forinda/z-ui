// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The app's line to the desktop portals (xdg-desktop-portal): one
//! session bus connection, owned by `Ui` (`Ui.desktop`) and polled by
//! `Ui.run`, that every portal zui talks to goes over (`call` sends to
//! the portal's object). It carries the Settings portal (the desktop's
//! color scheme, accent, contrast, reduced motion, caret blink and
//! double-click time, read once and then followed as they change), the
//! OpenURI portal (`openUri`, `openFile`, `openDirectory`) and the
//! Inhibit portal (`inhibit`: the screen kept on, sleep held off).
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
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Settings.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Inhibit.html;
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
    return false;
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
