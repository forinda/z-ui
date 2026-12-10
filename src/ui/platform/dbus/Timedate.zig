// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The system's time zone followed on the system bus: systemd's
//! `org.freedesktop.timedate1` emits `PropertiesChanged` for `Timezone`
//! when the zone is set (GNOME Settings, `timedatectl set-timezone`, an
//! automatic zone on travel), and `Ui.run` then reads the local zone
//! again (`Ui.loadLocalZone`). GNOME Clocks follows it the same way.
//!
//! Nothing blocks the frame loop: `start` sends two AddMatch calls and
//! `GetNameOwner` without waiting, and `poll` takes what came. The
//! signal's value isn't used: the zone is read from `/etc/localtime`
//! again, as glibc would, which timedated has already pointed at the
//! new zone. Signals count only from timedated itself: its unique name,
//! from `GetNameOwner` and then `NameOwnerChanged` (it is started on
//! demand and exits when idle, taking a new name each time), which only
//! the bus (`org.freedesktop.DBus`) sends. Anyone on the system bus may
//! send us a signal directly; those are logged at info and change
//! nothing. No system bus (no systemd, a container), a bus that hangs
//! up or sends what can't be trusted: logged at info, and `Ui.run`
//! checks `/etc/localtime` every few minutes instead.
//!
//! Spec: https://www.freedesktop.org/software/systemd/man/latest/org.freedesktop.timedate1.html,
//! https://dbus.freedesktop.org/doc/dbus-specification.html
//! ("org.freedesktop.DBus.Properties", "Message Bus Specification":
//! match rules, GetNameOwner, NameOwnerChanged). Linux only.

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");
const log = std.log.scoped(.dbus);

const Timedate = @This();

gpa: std.mem.Allocator,
conn: Connection,
/// The bus hung up, or we did: `fd` is -1 and polls do nothing.
gone: bool = false,
/// timedated's unique name (`:1.42`), the only sender whose
/// `PropertiesChanged` counts; empty while it isn't running.
owner_buf: [255]u8 = undefined,
owner_len: u8 = 0,
/// `GetNameOwner`'s serial until its answer came; 0 after.
owner_serial: u32 = 0,
/// A stray signal was logged: the rest aren't (any local user may send
/// them).
warned: bool = false,

/// timedated's bus name.
pub const bus_name = "org.freedesktop.timedate1";
/// Its object.
pub const object_path = "/org/freedesktop/timedate1";
/// How long connecting and saying Hello may take, before the first
/// frame: the system bus is local and answers in a few ms.
pub const connect_timeout_ms = 500;

const owner_match = "type='signal',sender='org.freedesktop.DBus',path='/org/freedesktop/DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ bus_name ++ "'";
const changed_match = "type='signal',sender='" ++ bus_name ++ "',path='" ++ object_path ++ "',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='" ++ bus_name ++ "'";

/// Connects to the system bus (`env`'s `DBUS_SYSTEM_BUS_ADDRESS`, else
/// the well-known socket) and starts following timedate1 (`start`).
/// Null when there's no system bus (logged at info). Blocks at most
/// `connect_timeout_ms`, while connecting and saying Hello.
// ponytail: the connect and Hello block (before the first frame, at
// most `connect_timeout_ms`); a handshake run from the frame loop's
// poll would remove even that.
pub fn open(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!?Timedate {
    const conn = Connection.openSystem(gpa, env, connect_timeout_ms) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        log.info("no system bus ({t}): the time zone is checked every few minutes", .{e});
        return null;
    };
    return start(gpa, conn) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        log.info("the system bus didn't take our calls ({t}): the time zone is checked every few minutes", .{e});
        return null;
    };
}

/// Takes `conn`, connected to a bus: sends the AddMatch for
/// `NameOwnerChanged`, then for `PropertiesChanged`, then
/// `GetNameOwner`, in that order so no change of owner falls between;
/// `poll` takes the answers. Closes `conn` on failure.
pub fn start(gpa: std.mem.Allocator, conn: Connection) Connection.Error!Timedate {
    var t: Timedate = .{ .gpa = gpa, .conn = conn };
    errdefer t.conn.deinit();
    _ = try t.busCall("AddMatch", owner_match);
    _ = try t.busCall("AddMatch", changed_match);
    t.owner_serial = try t.busCall("GetNameOwner", bus_name);
    return t;
}

/// Hangs up.
pub fn deinit(t: *Timedate) void {
    t.conn.deinit();
    t.* = undefined;
}

/// The fd a frame loop waits on: readable when a message came. -1 once
/// the bus is gone.
pub fn fd(t: *const Timedate) linux.fd_t {
    return if (t.gone) -1 else t.conn.fd;
}

/// Whether calls wait to be sent: `poll` sends them, so poll again soon.
pub fn wantsWrite(t: *const Timedate) bool {
    return !t.gone and t.conn.wantsWrite();
}

/// timedated's unique name, as last heard; empty while it isn't running.
pub fn owner(t: *const Timedate) []const u8 {
    return t.owner_buf[0..t.owner_len];
}

/// Reads what came, without blocking. True when timedated said the time
/// zone changed: read it again.
pub fn poll(t: *Timedate) error{OutOfMemory}!bool {
    if (t.gone) return false;
    var hung_up = false;
    t.conn.receive() catch |e| switch (e) {
        error.Disconnected => hung_up = true, // whole messages read before it still count
        else => return t.lose(e),
    };
    if (t.conn.wantsWrite()) t.conn.flush() catch |e| return t.lose(e);
    var changed = false;
    while (true) {
        var m = (t.conn.next() catch |e| return t.lose(e)) orelse break;
        defer m.deinit(t.gpa);
        changed = t.take(m.message) or changed;
    }
    if (hung_up) _ = try t.lose(error.Disconnected);
    return changed;
}

/// One message: `GetNameOwner`'s answer, a change of owner, or a
/// change of properties. True when the zone changed.
fn take(t: *Timedate, m: wire.Message) bool {
    const h = m.header;
    const f = h.fields;
    switch (h.kind) {
        .method_return, .@"error" => {
            if (t.owner_serial == 0 or f.reply_serial != t.owner_serial) return false; // AddMatch's
            // From the bus (none on a peer-to-peer link: tests).
            if (f.sender) |from| if (!std.mem.eql(u8, from, "org.freedesktop.DBus")) return false;
            t.owner_serial = 0;
            // An error: NameHasNoOwner, timedated not started yet.
            if (h.kind == .method_return) {
                var r = m.reader();
                if (!std.mem.eql(u8, f.signature, "s")) return false;
                t.setOwner(r.string() catch return false);
            }
            return false;
        },
        .signal => {
            const sender = f.sender orelse "";
            if (std.mem.eql(u8, f.member orelse "", "NameOwnerChanged") and std.mem.eql(u8, f.interface orelse "", "org.freedesktop.DBus")) {
                // Only the bus sends it; it can't be another's name.
                if (!std.mem.eql(u8, sender, "org.freedesktop.DBus") or !std.mem.eql(u8, f.signature, "sss")) return false;
                var r = m.reader();
                const name = r.string() catch return false;
                _ = r.string() catch return false;
                const new = r.string() catch return false;
                if (std.mem.eql(u8, name, bus_name)) t.setOwner(new);
                return false;
            }
            if (!std.mem.eql(u8, f.member orelse "", "PropertiesChanged") or
                !std.mem.eql(u8, f.interface orelse "", "org.freedesktop.DBus.Properties") or
                !std.mem.eql(u8, f.path orelse "", object_path)) return false;
            if (t.owner_len == 0 or !std.mem.eql(u8, sender, t.owner())) {
                // Once: anyone on the system bus may send these.
                if (!t.warned) log.info("a PropertiesChanged for timedate1 not from timedated (from {s}): ignored, and any more", .{if (sender.len > 0) sender else "?"});
                t.warned = true;
                return false;
            }
            return timezoneChanged(m) catch {
                log.info("a PropertiesChanged from timedated that isn't (sa{{sv}}as): ignored", .{});
                return false;
            };
        },
        else => return false,
    }
}

/// Whether a `PropertiesChanged` (`sa{sv}as`) of timedate1's interface
/// names `Timezone`, changed or invalidated.
fn timezoneChanged(m: wire.Message) wire.Error!bool {
    if (!std.mem.eql(u8, m.header.fields.signature, "sa{sv}as")) return error.Malformed;
    var r = m.reader();
    const iface = try r.string();
    var found = false;
    var changed = try r.array();
    while (changed.peek() != null) {
        var entry = try changed.structure();
        found = std.mem.eql(u8, try entry.string(), "Timezone") or found;
        try entry.skip();
    }
    var invalidated = try r.array();
    while (invalidated.peek() != null) found = std.mem.eql(u8, try invalidated.string(), "Timezone") or found;
    return found and std.mem.eql(u8, iface, bus_name);
}

/// Keeps `name` as timedated's: a unique name, else none.
fn setOwner(t: *Timedate, name: []const u8) void {
    if (name.len == 0 or name[0] != ':' or name.len > t.owner_buf.len or !wire.validBusName(name)) {
        t.owner_len = 0;
        return;
    }
    @memcpy(t.owner_buf[0..name.len], name);
    t.owner_len = @intCast(name.len);
}

/// Calls `member` of the bus itself with one string argument.
fn busCall(t: *Timedate, member: []const u8, arg: []const u8) Connection.Error!u32 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(t.gpa);
    var w: wire.Writer = .init(t.gpa, &body);
    w.string(arg) catch |e| return if (e == error.Invalid) error.Invalid else error.OutOfMemory;
    return t.conn.call(.{
        .destination = "org.freedesktop.DBus",
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = member,
    }, .{ .signature = "s", .bytes = body.items });
}

/// The bus is gone or can't be trusted: hang up (logged at info).
fn lose(t: *Timedate, e: Connection.Error) error{OutOfMemory}!bool {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    log.info("the system bus is gone ({t}): the time zone is checked every few minutes", .{e});
    t.gone = true;
    t.conn.deinit();
    t.conn = .{ .gpa = t.gpa, .fd = -1, .unix_fds = false, .guid = @splat('0') };
    return false;
}

const testing = std.testing;
const test_bus = @import("test_bus.zig");

/// timedate1 on one end of a socket pair, the bus on the other: the
/// test plays the bus and timedated, setting senders as the bus does.
const Pair = struct {
    t: Timedate,
    bus: Connection,
    serial: u32 = 100,

    fn init() !Pair {
        var sp: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp)) != .SUCCESS) return error.TestSocket;
        const t = try start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
        return .{ .t = t, .bus = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') } };
    }

    fn deinit(p: *Pair) void {
        p.t.deinit();
        p.bus.deinit();
    }

    /// Takes the two AddMatch calls and GetNameOwner, answering it with
    /// `name` (null: NameHasNoOwner).
    fn takeCalls(p: *Pair, name: ?[]const u8) !void {
        for ([_][]const u8{ owner_match, changed_match }) |rule| {
            var add = try test_bus.waitMessage(&p.bus);
            defer add.deinit(testing.allocator);
            try testing.expectEqualStrings("AddMatch", add.message.header.fields.member.?);
            var r = add.message.reader();
            try testing.expectEqualStrings(rule, try r.string());
            try p.bus.reply(add.message, .{});
        }
        var get = try test_bus.waitMessage(&p.bus);
        defer get.deinit(testing.allocator);
        try testing.expectEqualStrings("GetNameOwner", get.message.header.fields.member.?);
        var r = get.message.reader();
        try testing.expectEqualStrings(bus_name, try r.string());
        if (name) |n| {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.string(n);
            try p.bus.reply(get.message, .{ .signature = "s", .bytes = body.items });
        } else try p.bus.replyError(get.message, "org.freedesktop.DBus.Error.NameHasNoOwner", "not running");
    }

    /// Sends a signal from `sender`, as the bus relays it.
    fn signalFrom(p: *Pair, sender: []const u8, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, body: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        p.serial += 1;
        try wire.encode(testing.allocator, &out, .{
            .header = .{ .kind = .signal, .serial = p.serial, .fields = .{ .path = path, .interface = iface, .member = member, .sender = sender, .signature = sig } },
            .body = body,
        });
        try test_bus.writeAll(p.bus.fd, out.items);
    }

    /// The bus says timedated's name moved from `old` to `new`.
    fn ownerChanged(p: *Pair, old: []const u8, new: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.string(bus_name);
        try w.string(old);
        try w.string(new);
        try p.signalFrom("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameOwnerChanged", "sss", body.items);
    }

    /// `sender` says timedate1's `Timezone` changed to `zone` (`iface`
    /// the interface named in the body).
    fn zoneChanged(p: *Pair, sender: []const u8, iface: []const u8, key: []const u8, zone: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.string(iface);
        const a = try w.beginArray('{');
        try w.structure();
        try w.string(key);
        try w.variant("s");
        try w.string(zone);
        try w.endArray(a);
        const inv = try w.beginArray('s');
        try w.endArray(inv);
        try p.signalFrom(sender, object_path, "org.freedesktop.DBus.Properties", "PropertiesChanged", "sa{sv}as", body.items);
    }
};

test "a Timezone change from timedated says the zone changed, once" {
    var p: Pair = try .init();
    defer p.deinit();
    try p.takeCalls(":1.7");
    try testing.expect(!try p.t.poll());
    try testing.expectEqualStrings(":1.7", p.t.owner());
    try p.zoneChanged(":1.7", bus_name, "Timezone", "America/New_York");
    try testing.expect(try p.t.poll());
    try testing.expect(!try p.t.poll());
    // Another property (NTP): nothing to read again.
    try p.zoneChanged(":1.7", bus_name, "NTP", "x");
    try testing.expect(!try p.t.poll());
    // Invalidated rather than sent: counts too.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.string(bus_name);
    const a = try w.beginArray('{');
    try w.endArray(a);
    const inv = try w.beginArray('s');
    try w.string("Timezone");
    try w.endArray(inv);
    try p.signalFrom(":1.7", object_path, "org.freedesktop.DBus.Properties", "PropertiesChanged", "sa{sv}as", body.items);
    try testing.expect(try p.t.poll());
}

test "timedated started on demand: its new name from NameOwnerChanged; it leaving takes it away" {
    var p: Pair = try .init();
    defer p.deinit();
    try p.takeCalls(null); // not running
    try testing.expect(!try p.t.poll());
    try testing.expectEqualStrings("", p.t.owner());
    try p.ownerChanged("", ":1.99");
    try p.zoneChanged(":1.99", bus_name, "Timezone", "Asia/Kolkata");
    try testing.expect(try p.t.poll());
    try p.ownerChanged(":1.99", "");
    try p.zoneChanged(":1.99", bus_name, "Timezone", "Asia/Kolkata");
    try testing.expect(!try p.t.poll());
}

test "signals from others, a NameOwnerChanged not from the bus, and malformed bodies change nothing" {
    var p: Pair = try .init();
    defer p.deinit();
    try p.takeCalls(":1.7");
    _ = try p.t.poll();
    // Another sender, sent to us directly.
    try p.zoneChanged(":1.66", bus_name, "Timezone", "Etc/GMT+12");
    try testing.expect(!try p.t.poll());
    // A peer claiming to be the bus can't: the bus sets the sender.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.string(bus_name);
    try w.string(":1.7");
    try w.string(":1.66");
    try p.signalFrom(":1.66", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameOwnerChanged", "sss", body.items);
    try testing.expect(!try p.t.poll());
    try testing.expectEqualStrings(":1.7", p.t.owner());
    // Another interface named in the body.
    try p.zoneChanged(":1.7", "org.example.Other", "Timezone", "UTC");
    try testing.expect(!try p.t.poll());
    // The wrong signature.
    try p.signalFrom(":1.7", object_path, "org.freedesktop.DBus.Properties", "PropertiesChanged", "s", "\x05\x00\x00\x00hello\x00");
    try testing.expect(!try p.t.poll());
    // Still following: a real change counts.
    try p.zoneChanged(":1.7", bus_name, "Timezone", "Europe/Paris");
    try testing.expect(try p.t.poll());
    try testing.expect(!p.t.gone);
}

test "a bus that hangs up ends it quietly: fd -1, polls do nothing" {
    var p: Pair = try .init();
    defer p.t.deinit();
    p.bus.deinit();
    try testing.expect(!try p.t.poll());
    try testing.expect(p.t.gone);
    try testing.expectEqual(-1, p.t.fd());
    try testing.expect(!try p.t.poll());
}

test "bytes that aren't a message: hung up on, nothing changed" {
    testing.log_level = .err; // its warnings are expected (#606)
    var p: Pair = try .init();
    defer p.deinit();
    try test_bus.writeAll(p.bus.fd, "l\x04\x01\x01\xff\xff\xff\x7fgarbage garbage garbage!");
    try testing.expect(!try p.t.poll());
    try testing.expect(p.t.gone);
}

test "no system bus: nothing followed (logged at info)" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/nonexistent-zui/system_bus_socket");
    try testing.expectEqual(null, try open(testing.allocator, &env));
}
