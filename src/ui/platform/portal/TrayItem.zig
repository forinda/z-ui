// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The tray icon on the bus: a StatusNotifierItem and its dbusmenu
//! (tray.zig), exported on the desktop's session bus connection
//! (`Desktop.tray`) and registered with the StatusNotifierWatcher.
//!
//! The app says what its tray shows each frame (`Frame.tray`); `set`
//! keeps a copy and tells the host what changed (`NewTitle`, `NewIcon`,
//! `NewToolTip`, `NewStatus`, `LayoutUpdated`). The first time it asks
//! the bus for a name of its own (`org.kde.StatusNotifierItem-<pid>-1`)
//! and registers that with the watcher; a frame without a tray releases
//! the name, which takes the icon away (the watcher follows the name's
//! owner). Nothing waits: the watcher's answer comes through `take`.
//!
//! No watcher is a normal state: stock GNOME has none (the AppIndicator
//! extension brings one). Registering then gets an error reply, logged
//! at info, and the tray isn't `shown`. The bus's `NameOwnerChanged`
//! for the watcher's name is followed, so a watcher that starts later,
//! or restarts (a panel crashing), gets the item registered again.
//!
//! Spec: https://www.freedesktop.org/wiki/Specifications/StatusNotifierItem/StatusNotifierWatcher/;
//! https://dbus.freedesktop.org/doc/dbus-specification.html
//! (RequestName, ReleaseName, NameOwnerChanged).
//!
//! Linux only (the D-Bus client is).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("../dbus/Connection.zig");
const wire = @import("../dbus/wire.zig");
const tray = @import("tray.zig");
const log = std.log.scoped(.portal);

const TrayItem = @This();

gpa: std.mem.Allocator,
/// What the host was told of, in `arena`; null while the app has no
/// tray.
item: ?tray.Item = null,
arena: std.heap.ArenaAllocator.State = .init,
/// The hashes of `item`'s parts, to tell what changed.
parts: tray.Parts = .{},
/// The menu's layout revision, bumped with each new menu.
revision: u32 = 1,
/// Whether a watcher took the item.
phase: Phase = .off,
/// The RegisterStatusNotifierItem call on its way; 0 when none is.
register_serial: u32 = 0,
/// The AddMatch for the watcher's `NameOwnerChanged` was sent.
watching: bool = false,
/// The item's bus name was asked for (and not released since).
named: bool = false,
name_buf: [64]u8 = undefined,
name_len: u8 = 0,
/// What the user did, oldest first, for the next frame
/// (`Frame.tray_events` takes them); at most `tray.max_events`.
events: std.ArrayList(tray.Event) = .empty,

/// Where the item stands with the tray.
pub const Phase = enum {
    /// No tray asked for.
    off,
    /// Registered with the watcher, its answer on its way.
    registering,
    /// The watcher took it: the tray shows it.
    shown,
    /// No watcher (or it refused): nothing shows it until one comes.
    no_watcher,
};

/// The watcher's bus name, interface and object.
pub const watcher_name = "org.kde.StatusNotifierWatcher";
const watcher_path = "/StatusNotifierWatcher";
const bus_name = "org.freedesktop.DBus";
const watcher_match = "type='signal',sender='" ++ bus_name ++ "',interface='" ++ bus_name ++ "',member='NameOwnerChanged',arg0='" ++ watcher_name ++ "'";

/// Frees the copy and the events; the connection is the caller's.
pub fn deinit(t: *TrayItem) void {
    t.arena.promote(t.gpa).deinit();
    t.events.deinit(t.gpa);
    t.* = undefined;
}

/// Whether a tray shows the item: a watcher took it.
pub fn shown(t: *const TrayItem) bool {
    return t.phase == .shown;
}

/// Forgets the events (`Frame.tray_events` copied them).
pub fn clearEvents(t: *TrayItem) void {
    t.events.clearRetainingCapacity();
}

/// Shows `item` in the tray, or takes the icon away (null), over
/// `conn`. The first item registers; later ones send what changed; the
/// same as last time sends nothing. Borrows `item` for the call.
pub fn set(t: *TrayItem, conn: *Connection, item: ?tray.Item) Connection.Error!void {
    const it = item orelse {
        if (t.item == null) return;
        if (t.named) try t.busCall(conn, "ReleaseName", t.busName());
        t.named = false;
        t.forget();
        return;
    };
    const parts: tray.Parts = .of(it);
    if (t.item != null and std.meta.eql(parts, t.parts)) return;
    var next: std.heap.ArenaAllocator = .init(t.gpa);
    const kept = tray.copy(next.allocator(), it) catch |e| {
        next.deinit();
        return e;
    };
    // Kept before anything is sent: the host reads it when it hears.
    t.arena.promote(t.gpa).deinit();
    t.arena = next.state;
    const had = t.item != null;
    const was = t.parts;
    t.item = kept;
    t.parts = parts;
    // What didn't go out goes with the next set: it sees the same change.
    errdefer t.parts = if (had) was else .{};
    if (!had or parts.once != was.once) {
        if (!t.watching) {
            try t.busCall(conn, "AddMatch", watcher_match);
            t.watching = true;
        }
        if (!t.named) {
            try t.requestName(conn);
            t.named = true;
        }
        try t.register(conn);
        // A new id: what else changed is signalled too, as a watcher
        // that has the item may take this as a repeat (KDE's does).
        if (!had) return;
    }
    if (parts.title != was.title) try conn.signal(tray.item_path, tray.item_interface, "NewTitle", .{});
    if (parts.icon != was.icon) try conn.signal(tray.item_path, tray.item_interface, "NewIcon", .{});
    if (parts.tooltip != was.tooltip) try conn.signal(tray.item_path, tray.item_interface, "NewToolTip", .{});
    if (parts.status != was.status) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(t.gpa);
        var w: wire.Writer = .init(t.gpa, &body);
        try writeOrInvalid(w.string(kept.status.name()));
        try conn.signal(tray.item_path, tray.item_interface, "NewStatus", .{ .signature = "s", .bytes = body.items });
    }
    if (parts.menu != was.menu) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(t.gpa);
        var w: wire.Writer = .init(t.gpa, &body);
        const revision = t.revision +% 1;
        try writeOrInvalid(w.uint32(revision));
        try writeOrInvalid(w.int32(0));
        try conn.signal(tray.menu_path, tray.menu_interface, "LayoutUpdated", .{ .signature = "ui", .bytes = body.items });
        t.revision = revision;
    }
}

/// Takes `m` when it's the tray's: the watcher's answer, its name
/// changing hands, or a call on the item's or the menu's path while
/// there's a tray (answered here). False for anything else.
pub fn take(t: *TrayItem, conn: *Connection, m: wire.Message) Connection.Error!bool {
    const h = m.header;
    const f = h.fields;
    switch (h.kind) {
        .method_return, .@"error" => {
            if (t.register_serial == 0 or f.reply_serial != t.register_serial) return false;
            t.register_serial = 0;
            if (h.kind == .@"error") {
                log.info("tray: no StatusNotifierWatcher ({s}): the tray icon isn't shown", .{f.error_name orelse "?"});
                t.phase = .no_watcher;
            } else t.phase = .shown;
            return true;
        },
        .signal => {
            if (!std.mem.eql(u8, f.member orelse "", "NameOwnerChanged") or
                !std.mem.eql(u8, f.interface orelse "", bus_name) or
                !std.mem.eql(u8, f.path orelse "", "/org/freedesktop/DBus")) return false;
            // The bus's own (no sender on a peer-to-peer connection).
            if (f.sender) |from| if (!std.mem.eql(u8, from, bus_name)) return false;
            if (!std.mem.eql(u8, f.signature, "sss")) return false;
            var r = m.reader();
            const name_changed = r.string() catch return false;
            _ = r.string() catch return false;
            const owner = r.string() catch return false;
            if (!std.mem.eql(u8, name_changed, watcher_name)) return false;
            if (t.item == null) return true;
            if (owner.len == 0) {
                log.info("tray: the StatusNotifierWatcher left: the tray icon isn't shown until one comes", .{});
                t.phase = .no_watcher;
                t.register_serial = 0;
            } else try t.register(conn);
            return true;
        },
        .method_call => {
            const kept = &(t.item orelse return false);
            const path = f.path orelse return false;
            if (!std.mem.eql(u8, path, tray.item_path) and !std.mem.eql(u8, path, tray.menu_path)) return false;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(t.gpa);
            switch (try tray.answer(t.gpa, kept, t.revision, m, &out, &t.events)) {
                .reply => |signature| try conn.reply(m, .{ .signature = signature, .bytes = out.items }),
                .refuse => |e| {
                    log.info("tray: a call of {s} refused ({s}), from {s}", .{ f.member orelse "?", e.text, f.sender orelse "?" });
                    try conn.replyError(m, e.name, e.text);
                },
                .other => try conn.replyDefault(m),
            }
            return true;
        },
        _ => return false,
    }
}

/// The bus is gone: the item with it (the bus dropped its name). The
/// events stay for the next frame.
pub fn lose(t: *TrayItem) void {
    t.forget();
    t.watching = false;
    t.named = false;
}

fn forget(t: *TrayItem) void {
    t.arena.promote(t.gpa).deinit();
    t.arena = .init;
    t.item = null;
    t.parts = .{};
    t.phase = .off;
    t.register_serial = 0;
}

/// The item's bus name: unique to the process.
// ponytail: one tray per process (one `Desktop`); a counter in the
// name if an app ever needs two.
fn busName(t: *TrayItem) []const u8 {
    if (t.name_len == 0) {
        const n = std.fmt.bufPrint(&t.name_buf, "org.kde.StatusNotifierItem-{d}-1", .{linux.getpid()}) catch unreachable; // fits: 27 + 10 + 2 bytes
        t.name_len = @intCast(n.len);
    }
    return t.name_buf[0..t.name_len];
}

fn register(t: *TrayItem, conn: *Connection) Connection.Error!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(t.gpa);
    var w: wire.Writer = .init(t.gpa, &body);
    try writeOrInvalid(w.string(t.busName()));
    t.register_serial = try conn.call(.{ .destination = watcher_name, .path = watcher_path, .interface = watcher_name, .member = "RegisterStatusNotifierItem" }, .{ .signature = "s", .bytes = body.items });
    t.phase = .registering;
}

fn requestName(t: *TrayItem, conn: *Connection) Connection.Error!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(t.gpa);
    var w: wire.Writer = .init(t.gpa, &body);
    try writeOrInvalid(w.string(t.busName()));
    try writeOrInvalid(w.uint32(@bitCast(Connection.NameFlags{ .do_not_queue = true })));
    _ = try conn.call(busMethod("RequestName"), .{ .signature = "su", .bytes = body.items });
}

/// Calls the bus's `member` with one string; its reply is ignored.
fn busCall(t: *TrayItem, conn: *Connection, member: []const u8, arg: []const u8) Connection.Error!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(t.gpa);
    var w: wire.Writer = .init(t.gpa, &body);
    try writeOrInvalid(w.string(arg));
    _ = try conn.call(busMethod(member), .{ .signature = "s", .bytes = body.items });
}

fn busMethod(member: []const u8) Connection.Method {
    return .{ .destination = bus_name, .path = "/org/freedesktop/DBus", .interface = bus_name, .member = member };
}

fn writeOrInvalid(r: wire.Writer.Error!void) Connection.Error!void {
    r catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => error.Invalid,
    };
}

const testing = std.testing;

/// The next message on `c` within 2 s; `TestTimeout` when none comes
/// (an item that never sends fails the test instead of hanging it).
fn waitFor(c: *Connection) !Connection.Received {
    var waited: u32 = 0;
    while (waited < 2000) : (waited += 10) {
        if (try c.next()) |m| return m;
        var fds = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 10);
        try c.receive();
    }
    return error.TestTimeout;
}

const test_menu = [_]tray.Entry{
    .{ .label = "Open", .action = "app.open", .item = 0 },
    .{ .label = "Quit", .action = "app.quit", .item = 1 },
};
const test_item: tray.Item = .{ .id = "zui-test", .title = "Test", .icon_name = "mail-unread", .menu = &test_menu };

/// The item on one end of a socket pair and the bus on the other, both
/// peer-to-peer: the test plays the bus, the watcher and the host.
const Pair = struct {
    t: TrayItem,
    conn: Connection,
    bus: Connection,

    fn init(gpa: std.mem.Allocator) !Pair {
        var sp: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp)) != .SUCCESS) return error.TestSocket;
        return .{
            .t = .{ .gpa = gpa },
            .conn = .{ .gpa = gpa, .fd = sp[0], .unix_fds = false, .guid = @splat('0') },
            .bus = .{ .gpa = gpa, .fd = sp[1], .unix_fds = false, .guid = @splat('0') },
        };
    }

    fn deinit(p: *Pair) void {
        p.t.deinit();
        p.conn.deinit();
        p.bus.deinit();
    }

    /// The item's side reads what came and answers it, as `Desktop.poll`
    /// does.
    fn pump(p: *Pair) !void {
        try p.conn.receive();
        while (try p.conn.next()) |got| {
            var m = got;
            defer m.deinit(p.conn.gpa);
            if (!try p.t.take(&p.conn, m.message)) try p.conn.replyDefault(m.message);
        }
        if (p.conn.wantsWrite()) try p.conn.flush();
    }

    /// Reads a call of `member` on `interface` at `path`. Caller frees.
    fn takeCall(p: *Pair, path: []const u8, interface: []const u8, member: []const u8) !Connection.Received {
        var m = try waitFor(&p.bus);
        errdefer m.deinit(p.bus.gpa);
        const f = m.message.header.fields;
        try testing.expectEqualStrings(path, f.path.?);
        try testing.expectEqualStrings(interface, f.interface.?);
        try testing.expectEqualStrings(member, f.member.?);
        return m;
    }

    /// Reads the calls the first item sends: AddMatch for the watcher's
    /// name, RequestName, RegisterStatusNotifierItem (returned,
    /// unanswered). `match`: whether the AddMatch is expected.
    fn takeRegistration(p: *Pair, match: bool) !Connection.Received {
        if (match) {
            var add = try p.takeCall("/org/freedesktop/DBus", bus_name, "AddMatch");
            defer add.deinit(p.bus.gpa);
            var r = add.message.reader();
            try testing.expectEqualStrings(watcher_match, try r.string());
        }
        var name = try p.takeCall("/org/freedesktop/DBus", bus_name, "RequestName");
        defer name.deinit(p.bus.gpa);
        var r = name.message.reader();
        const asked = try r.string();
        try testing.expect(std.mem.startsWith(u8, asked, "org.kde.StatusNotifierItem-"));
        try testing.expect(std.mem.endsWith(u8, asked, "-1"));
        try testing.expectEqual(4, try r.uint32()); // do not queue
        return p.takeRegister(asked);
    }

    /// Reads RegisterStatusNotifierItem with the item's name. Caller frees.
    fn takeRegister(p: *Pair, name: ?[]const u8) !Connection.Received {
        const reg = try p.takeCall(watcher_path, watcher_name, "RegisterStatusNotifierItem");
        try testing.expectEqualStrings(watcher_name, reg.message.header.fields.destination.?);
        var r = reg.message.reader();
        const said = try r.string();
        if (name) |n| try testing.expectEqualStrings(n, said);
        try testing.expectEqualStrings(p.t.name_buf[0..p.t.name_len], said);
        return reg;
    }

    /// The bus says the watcher's name went from `old` to `new`.
    fn ownerChanged(p: *Pair, name: []const u8, old: []const u8, new: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(p.bus.gpa);
        var w: wire.Writer = .init(p.bus.gpa, &body);
        try w.string(name);
        try w.string(old);
        try w.string(new);
        try p.bus.signal("/org/freedesktop/DBus", bus_name, "NameOwnerChanged", .{ .signature = "sss", .bytes = body.items });
    }

    /// Nothing more came from the item.
    fn expectQuiet(p: *Pair) !void {
        try p.bus.receive();
        if (try p.bus.next()) |got| {
            var m = got;
            defer m.deinit(p.bus.gpa);
            std.debug.print("unexpected {?s}\n", .{m.message.header.fields.member});
            return error.TestUnexpectedMessage;
        }
    }

    /// The test registers the item and the watcher takes it.
    fn showItem(p: *Pair, item: tray.Item) !void {
        const first = !p.t.watching;
        try p.t.set(&p.conn, item);
        var reg = try p.takeRegistration(first);
        defer reg.deinit(p.bus.gpa);
        try p.bus.reply(reg.message, .{});
        try p.pump();
        try testing.expect(p.t.shown());
    }
};

test "the first item: AddMatch for the watcher, a name of its own, registered; shown once the watcher takes it" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try testing.expect(!p.t.shown());
    try p.t.set(&p.conn, test_item);
    var reg = try p.takeRegistration(true);
    defer reg.deinit(testing.allocator);
    try p.pump();
    try testing.expect(!p.t.shown()); // the watcher hasn't answered
    try p.bus.reply(reg.message, .{});
    try p.pump();
    try testing.expect(p.t.shown());
    // The same item again sends nothing.
    try p.t.set(&p.conn, test_item);
    try p.expectQuiet();
}

test "no watcher: the error reply leaves it unshown; a watcher that comes later gets it registered" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.t.set(&p.conn, test_item);
    var reg = try p.takeRegistration(true);
    defer reg.deinit(testing.allocator);
    try p.bus.replyError(reg.message, "org.freedesktop.DBus.Error.ServiceUnknown", "no watcher");
    try p.pump();
    try testing.expect(!p.t.shown());
    try testing.expectEqual(.no_watcher, p.t.phase);
    // Another name's owner changing is nothing to us.
    try p.ownerChanged("org.example.Other", "", ":1.3");
    try p.pump();
    try p.expectQuiet();
    try p.ownerChanged(watcher_name, "", ":1.7");
    try p.pump();
    var again = try p.takeRegister(null);
    defer again.deinit(testing.allocator);
    try p.bus.reply(again.message, .{});
    try p.pump();
    try testing.expect(p.t.shown());
}

test "the watcher restarting: unshown while it's gone, registered again with the new one" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.showItem(test_item);
    try p.ownerChanged(watcher_name, ":1.7", "");
    try p.pump();
    try testing.expect(!p.t.shown());
    try p.expectQuiet();
    try p.ownerChanged(watcher_name, "", ":1.8");
    try p.pump();
    var again = try p.takeRegister(null);
    defer again.deinit(testing.allocator);
    try p.bus.reply(again.message, .{});
    try p.pump();
    try testing.expect(p.t.shown());
    // Handed straight from one owner to another: registered again too.
    try p.ownerChanged(watcher_name, ":1.8", ":1.9");
    try p.pump();
    var third = try p.takeRegister(null);
    third.deinit(testing.allocator);
}

test "a host's calls are answered on the bus: the layout, a click heard with its action" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.showItem(test_item);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.int32(2);
    try w.string("clicked");
    try w.variant("s");
    try w.string("");
    try w.uint32(0);
    const serial = try p.bus.call(.{ .path = tray.menu_path, .interface = tray.menu_interface, .member = "Event" }, .{ .signature = "isvu", .bytes = body.items });
    try p.pump();
    var reply = try waitFor(&p.bus);
    defer reply.deinit(testing.allocator);
    try testing.expectEqual(.method_return, reply.message.header.kind);
    try testing.expectEqual(serial, reply.message.header.fields.reply_serial.?);
    try testing.expectEqual(1, p.t.events.items.len);
    try testing.expectEqualStrings("app.quit", p.t.events.items[0].chosen.action());
    // A call the tray refuses is an error reply, and nothing heard.
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.string("10");
    _ = try p.bus.call(.{ .path = tray.item_path, .interface = tray.item_interface, .member = "Activate" }, .{ .signature = "s", .bytes = body.items });
    try p.pump();
    var refused = try waitFor(&p.bus);
    defer refused.deinit(testing.allocator);
    try testing.expectEqual(.@"error", refused.message.header.kind);
    try testing.expectEqual(1, p.t.events.items.len);
    p.t.clearEvents();
    try testing.expectEqual(0, p.t.events.items.len);
}

/// Reads a signal `member` on `path`. Caller frees.
fn takeSignal(p: *Pair, path: []const u8, interface: []const u8, member: []const u8) !Connection.Received {
    const m = try p.takeCall(path, interface, member);
    try testing.expectEqual(.signal, m.message.header.kind);
    return m;
}

test "changes between frames send their signals: title, icon, tooltip, status, a new layout revision" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.showItem(test_item);
    var it = test_item;
    it.title = "Other";
    try p.t.set(&p.conn, it);
    var title = try takeSignal(&p, tray.item_path, tray.item_interface, "NewTitle");
    title.deinit(testing.allocator);
    try p.expectQuiet();

    it.icon_name = "mail-read";
    it.tooltip = "nothing new";
    it.status = .needs_attention;
    try p.t.set(&p.conn, it);
    var icon = try takeSignal(&p, tray.item_path, tray.item_interface, "NewIcon");
    icon.deinit(testing.allocator);
    var tip = try takeSignal(&p, tray.item_path, tray.item_interface, "NewToolTip");
    tip.deinit(testing.allocator);
    var status = try takeSignal(&p, tray.item_path, tray.item_interface, "NewStatus");
    defer status.deinit(testing.allocator);
    var r = status.message.reader();
    try testing.expectEqualStrings("NeedsAttention", try r.string());
    try p.expectQuiet();

    const rev = p.t.revision;
    var menu2 = test_menu;
    menu2[1].enabled = false;
    it.menu = &menu2;
    try p.t.set(&p.conn, it);
    var layout = try takeSignal(&p, tray.menu_path, tray.menu_interface, "LayoutUpdated");
    defer layout.deinit(testing.allocator);
    r = layout.message.reader();
    try testing.expectEqual(rev + 1, try r.uint32());
    try testing.expectEqual(0, try r.int32());
    try testing.expectEqual(rev + 1, p.t.revision);
    try p.expectQuiet();

    // A new id is read only at registration: registered again.
    it.id = "zui-test-2";
    try p.t.set(&p.conn, it);
    var reg = try p.takeRegister(null);
    reg.deinit(testing.allocator);
}

test "review of #548: a new id with a new menu and title: registered again, and the menu and title still signalled" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.showItem(test_item);
    const rev = p.t.revision;
    var it = test_item;
    var menu2 = test_menu;
    menu2[1].enabled = false;
    it.menu = &menu2;
    it.title = "Other";
    it.id = "zui-test-2";
    try p.t.set(&p.conn, it);
    var reg = try p.takeRegister(null);
    reg.deinit(testing.allocator);
    // A watcher that has the item already may take the registration as
    // a repeat: the host still hears what else changed.
    var title = try takeSignal(&p, tray.item_path, tray.item_interface, "NewTitle");
    title.deinit(testing.allocator);
    var layout = try takeSignal(&p, tray.menu_path, tray.menu_interface, "LayoutUpdated");
    layout.deinit(testing.allocator);
    try testing.expectEqual(rev + 1, p.t.revision);
    try p.expectQuiet();
}

test "no tray: the name released, calls on its paths unknown; a tray again registers again" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.t.set(&p.conn, null); // none yet: nothing sent
    try p.expectQuiet();
    try p.t.set(&p.conn, test_item);
    var reg = try p.takeRegistration(true);
    defer reg.deinit(testing.allocator);
    try p.t.set(&p.conn, null);
    var release = try p.takeCall("/org/freedesktop/DBus", bus_name, "ReleaseName");
    defer release.deinit(testing.allocator);
    var r = release.message.reader();
    try testing.expectEqualStrings(p.t.name_buf[0..p.t.name_len], try r.string());
    // The watcher's answer to the old registration comes late: not shown.
    try p.bus.reply(reg.message, .{});
    try p.pump();
    try testing.expect(!p.t.shown());
    try testing.expectEqual(.off, p.t.phase);
    _ = try p.bus.call(.{ .path = tray.item_path, .interface = tray.item_interface, .member = "Activate" }, .{});
    try p.pump();
    var unknown = try waitFor(&p.bus);
    defer unknown.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.UnknownMethod", unknown.message.header.fields.error_name.?);
    // A watcher coming and going while there's no tray: nothing sent.
    try p.ownerChanged(watcher_name, "", ":1.4");
    try p.pump();
    try p.expectQuiet();
    // Back: the name asked for again, no second AddMatch.
    try p.t.set(&p.conn, test_item);
    var again = try p.takeRegistration(false);
    defer again.deinit(testing.allocator);
}

test "the bus gone: the item forgotten, nothing shown" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.showItem(test_item);
    p.t.lose();
    try testing.expect(!p.t.shown());
    try testing.expectEqual(null, p.t.item);
}

fn setTwice(gpa: std.mem.Allocator) !void {
    var p: Pair = try .init(gpa);
    defer p.deinit();
    try p.t.set(&p.conn, test_item);
    var it = test_item;
    it.title = "Other";
    var menu2 = test_menu;
    menu2[0].label = "Open…";
    it.menu = &menu2;
    try p.t.set(&p.conn, it);
    try p.t.set(&p.conn, null);
}

test "out of memory at any allocation: nothing leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, setTwice, .{});
}

test "out of memory partway through a change: what didn't go out goes with the next set" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.showItem(test_item);
    p.conn.out.clearAndFree(testing.allocator); // the next send allocates
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.conn.gpa = failing.allocator();
    var it = test_item;
    it.title = "Other";
    try testing.expectError(error.OutOfMemory, p.t.set(&p.conn, it));
    p.conn.gpa = testing.allocator;
    try p.t.set(&p.conn, it);
    var title = try takeSignal(&p, tray.item_path, tray.item_interface, "NewTitle");
    title.deinit(testing.allocator);
}
