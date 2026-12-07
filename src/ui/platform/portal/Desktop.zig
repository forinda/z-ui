// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The app's line to the desktop portals (xdg-desktop-portal): one
//! session bus connection, owned by `Ui` (`Ui.desktop`) and polled by
//! `Ui.run`, that every portal zui talks to goes over (`call` sends to
//! the portal's object). Today it carries the Settings portal: the
//! desktop's color scheme, accent, contrast, reduced motion, caret blink
//! and double-click time, read once and then followed as they change.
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
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Settings.html;
//! https://dbus.freedesktop.org/doc/dbus-specification.html (match rules).
//!
//! Linux only (the D-Bus client is).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("../dbus/Connection.zig");
const wire = @import("../dbus/wire.zig");
const settings = @import("settings.zig");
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

/// The portal's bus name.
pub const bus_name = "org.freedesktop.portal.Desktop";
/// The object every portal interface is on.
pub const object_path = "/org/freedesktop/portal/desktop";
const settings_iface = "org.freedesktop.portal.Settings";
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
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var w: wire.Writer = .init(gpa, &body);
    try w.string(match_rule);
    _ = try d.conn.call(.{
        .destination = "org.freedesktop.DBus",
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = "AddMatch",
    }, .{ .signature = "s", .bytes = body.items });
    body.clearRetainingCapacity();
    w = .init(gpa, &body);
    const names = try w.beginArray('s');
    for (settings.namespaces) |n| try w.string(n);
    try w.endArray(names);
    d.settings_serial = try d.call(settings_iface, "ReadAll", .{ .signature = "as", .bytes = body.items });
    return d;
}

/// Hangs up and frees everything.
pub fn deinit(d: *Desktop) void {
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
            if (d.settings_serial == 0 or f.reply_serial != d.settings_serial) return; // AddMatch's, or not ours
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
        var sp: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp)) != .SUCCESS) return error.TestSocket;
        const desktop = try start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
        return .{ .desktop = desktop, .bus = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') } };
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
