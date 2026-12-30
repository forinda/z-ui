// SPDX-License-Identifier: MIT

//! Global shortcuts through the GlobalShortcuts portal: keys that reach
//! the app while another window has the keyboard (`Frame.globalShortcuts`,
//! `Desktop.shortcuts`).
//!
//! The app names the actions whose shortcuts it wants system wide; `set`
//! opens a session (`CreateSession`), and once its Request's `Response`
//! names the session, binds them (`BindShortcuts`), each with its
//! shortcut as the preferred trigger (`trigger`: the XDG shortcuts
//! spec's "CTRL+SHIFT+s"). The desktop may show the user a dialog and
//! pick other keys; what it bound comes back as the shortcut's id. Each
//! `Activated` on our session, from the portal that made it, is kept in
//! `activated` for the next frame, where `action.dispatch` fires the
//! action of that name. Nothing waits: answers come through `take`.
//!
//! No portal, or one without GlobalShortcuts (GNOME before 48, a bus
//! without xdg-desktop-portal): an error reply, logged at info, and
//! nothing is bound. One that never answers binds nothing either.
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.GlobalShortcuts.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Request.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Session.html;
//! triggers: https://specifications.freedesktop.org/shortcuts-spec/latest/
//!
//! Linux only (the D-Bus client is).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("../dbus/Connection.zig");
const wire = @import("../dbus/wire.zig");
const keys = @import("../key.zig");
const log = std.log.scoped(.portal);

const GlobalShortcuts = @This();

gpa: std.mem.Allocator,
/// Where the session stands.
phase: Phase = .off,
/// When the call we wait on (CreateSession, BindShortcuts) went out, on
/// the monotonic clock, and whether its silence was logged
/// (`checkAnswer`).
asked_ms: i64 = 0,
silence_logged: bool = false,
/// The portal closed our session: a frame should bind the list again.
/// Set by `take`, cleared by `Ui.run`.
news: bool = false,
/// Presses heard, oldest first, for the next frame
/// (`Frame.global_shortcuts` takes them); at most `max_events`.
activated: std.ArrayList(Pressed) = .empty,
/// The list last asked for (`set`), copied into `arena`; `hash` tells a
/// new one from it.
list: []const Shortcut = &.{},
arena: std.heap.ArenaAllocator.State = .init,
hash: u64 = 0,
/// `set` has been given a list (an empty one too).
has_list: bool = false,
/// The AddMatches for Request.Response and our signals were sent.
matched: bool = false,
/// The call (CreateSession or BindShortcuts) whose reply names its
/// Request; 0 when none is on its way.
serial: u32 = 0,
/// The Request object the portal named, whose Response we wait for.
handle: Name = .{},
/// The unique name of the portal that answered: only its signals count.
portal: Name = .{},
/// `portal` is set: this session's first reply came.
known: bool = false,
/// The session the portal made (CreateSession's Response).
session: Name = .{},
/// Numbers the handle tokens.
tokens: u32 = 0,
/// Responses on our Request's path that came before the reply named the
/// portal, with their senders: the one from the reply's sender is ours.
held: [4]Held = undefined,
held_len: u8 = 0,

/// A shortcut to bind: its id (an action's name), what it does (shown
/// by the desktop) and the keys asked for (`trigger`); #1062: the key and
/// modifiers too, as Windows' `RegisterHotKey` takes them (null: none).
pub const Shortcut = struct {
    id: []const u8,
    description: []const u8,
    trigger: []const u8,
    key: ?keys.Key = null,
    mods: keys.Mods = .{},
};

/// Where the session stands with the portal.
pub const Phase = enum {
    /// No shortcuts asked for.
    off,
    /// CreateSession sent, the session not named yet.
    creating,
    /// BindShortcuts sent, its answer on its way.
    binding,
    /// Bound: presses are heard.
    bound,
    /// No portal, or it refused: nothing bound until the list changes.
    none,
};

/// A press of a bound shortcut: its id, in a fixed buffer.
pub const Pressed = struct {
    buf: [max_id]u8 = undefined,
    len: u8 = 0,

    pub fn id(p: *const Pressed) []const u8 {
        return p.buf[0..p.len];
    }
};

/// The most shortcuts bound; past it the rest are left out.
pub const max_shortcuts = 64;
/// The longest id kept; longer ones aren't bound.
pub const max_id = 64;
/// The most presses kept between frames; more are dropped.
pub const max_events = 32;
/// The longest trigger written.
pub const max_trigger = 64;

const bus_name = "org.freedesktop.portal.Desktop";
const object_path = "/org/freedesktop/portal/desktop";
const iface = "org.freedesktop.portal.GlobalShortcuts";

/// An object path or bus name kept in place (both at most 255 bytes, as
/// `wire.decode` checks; longer ones aren't kept).
const Name = struct {
    buf: [255]u8 = undefined,
    len: u8 = 0,

    fn get(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }

    fn put(n: *Name, v: []const u8) bool {
        if (v.len > n.buf.len) return false;
        @memcpy(n.buf[0..v.len], v);
        n.len = @intCast(v.len);
        return true;
    }
};

const request_iface = "org.freedesktop.portal.Request";
const session_iface = "org.freedesktop.portal.Session";
const response_match = "type='signal',sender='" ++ bus_name ++ "',interface='" ++ request_iface ++ "',member='Response'";
const signal_match = "type='signal',sender='" ++ bus_name ++ "',path='" ++ object_path ++ "',interface='" ++ iface ++ "'";
const closed_match = "type='signal',sender='" ++ bus_name ++ "',interface='" ++ session_iface ++ "',member='Closed'";

pub fn deinit(g: *GlobalShortcuts) void {
    g.activated.deinit(g.gpa);
    g.arena.promote(g.gpa).deinit();
    g.* = undefined;
}

/// Forgets the presses (`Frame.global_shortcuts` copied them).
pub fn clearActivated(g: *GlobalShortcuts) void {
    g.activated.clearRetainingCapacity();
}

/// Asks for `list` to be bound, or for none (empty). The same list as
/// last time sends nothing, whatever came of it (a portal that refused
/// isn't asked again until the list changes). A new list closes the
/// session and opens another, as a session's shortcuts are bound once.
/// At most `max_shortcuts`; ids over `max_id` bytes are left out.
/// Out of memory leaves the last list in place, so the next call asks
/// again.
pub fn set(g: *GlobalShortcuts, conn: *Connection, list: []const Shortcut) Connection.Error!void {
    const kept = list[0..@min(list.len, max_shortcuts)];
    const h = hashOf(kept);
    if (g.has_list and h == g.hash) return;
    var arena: std.heap.ArenaAllocator = .init(g.gpa);
    errdefer arena.deinit();
    // Only what a D-Bus string can carry: an id that isn't one (or is
    // empty, or over `max_id`) is left out, a description that isn't
    // one is sent as none, so a bad label never breaks the message.
    var copy: std.ArrayList(Shortcut) = .empty;
    for (kept) |s| {
        if (s.id.len == 0 or s.id.len > max_id or !wire.validString(s.id)) continue;
        try copy.append(arena.allocator(), .{
            .id = try arena.allocator().dupe(u8, s.id),
            .description = if (wire.validString(s.description)) try arena.allocator().dupe(u8, s.description) else "",
            .trigger = try arena.allocator().dupe(u8, s.trigger),
        });
    }
    // The old list is no longer bound from here: a failure below leaves
    // none, so the same list asks again.
    g.has_list = false;
    if (g.session.len > 0) {
        _ = try conn.call(.{ .destination = bus_name, .path = g.session.get(), .interface = session_iface, .member = "Close" }, .{});
        g.session.len = 0;
    }
    // A CreateSession still on its way: its Request closed, so no
    // session is made for a list that's gone.
    // ponytail: one the portal made before the Close reached it stays
    // until we leave the bus (its handle never read).
    if (g.phase == .creating and g.handle.len > 0) {
        _ = try conn.call(.{ .destination = bus_name, .path = g.handle.get(), .interface = request_iface, .member = "Close" }, .{});
    }
    g.serial = 0;
    g.handle.len = 0;
    g.held_len = 0;
    // Each session's portal is the one whose reply says so.
    g.known = false;
    g.phase = .off;
    if (copy.items.len > 0) {
        if (!g.matched) {
            try busCall(g, conn, response_match);
            try busCall(g, conn, signal_match);
            try busCall(g, conn, closed_match);
            g.matched = true;
        }
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(g.gpa);
        var w: wire.Writer = .init(g.gpa, &body);
        const a = try w.beginArray('{');
        var tok: [16]u8 = undefined;
        try entry(&w, "handle_token", g.token(&tok));
        g.expect(conn, tok[0..std.mem.indexOfScalar(u8, &tok, 0).?]);
        var tok2: [16]u8 = undefined;
        try entry(&w, "session_handle_token", g.token(&tok2));
        try w.endArray(a);
        g.serial = try conn.call(.{ .destination = bus_name, .path = object_path, .interface = iface, .member = "CreateSession" }, .{ .signature = "a{sv}", .bytes = body.items });
        g.phase = .creating;
        g.asked(monotonicMs());
    }
    g.arena.promote(g.gpa).deinit();
    g.arena = arena.state;
    g.list = copy.items;
    g.hash = h;
    g.has_list = true;
}

/// Takes `m` if it is ours: a reply to our call, our Request's
/// Response, or a shortcut pressed on our session. True when taken.
pub fn take(g: *GlobalShortcuts, conn: *Connection, m: wire.Message) Connection.Error!bool {
    const h = m.header;
    const f = h.fields;
    switch (h.kind) {
        .method_return, .@"error" => {
            if (g.serial == 0 or f.reply_serial != g.serial) return false;
            g.serial = 0;
            if (h.kind == .@"error") return g.refuse("no GlobalShortcuts portal ({s}): no shortcuts bound system wide", f.error_name orelse "?");
            var r = m.reader();
            const path = if (std.mem.eql(u8, f.signature, "o")) r.objectPath() catch "" else "";
            // BindShortcuts' Response already taken on the predicted
            // path (CreateSession's would have sent BindShortcuts, a new
            // serial): nothing more to do.
            if (g.phase == .bound) return true;
            if (path.len == 0 or !g.handle.put(path) or !g.portal.put(f.sender orelse "")) return g.refuse("the GlobalShortcuts portal's reply names no Request ({s}): nothing bound", f.signature);
            g.known = true;
            // A Response held from the name that answered: ours now.
            const held = for (g.held[0..g.held_len]) |*x| {
                if (std.mem.eql(u8, x.from.get(), g.portal.get())) break x.*;
            } else null;
            g.held_len = 0;
            if (held) |x| {
                g.handle.len = 0;
                return g.answer(conn, x.answer);
            }
            return true;
        },
        .signal => {
            const member = f.member orelse "";
            if (g.handle.len > 0 and std.mem.eql(u8, f.path orelse "", g.handle.get()) and
                std.mem.eql(u8, f.interface orelse "", request_iface) and std.mem.eql(u8, member, "Response"))
            {
                // Before the reply, the portal's name isn't known: anyone
                // can send us a signal (unicast signals pass match rules),
                // so it's held with its sender until the reply, whose
                // sender the bus vouches for, says whose it is.
                if (!g.known) {
                    if (g.serial == 0) return false;
                    var x: Held = .{ .answer = readAnswer(m) };
                    if (!x.from.put(f.sender orelse "")) return true;
                    if (g.held_len == g.held.len) {
                        std.mem.copyForwards(Held, g.held[0 .. g.held.len - 1], g.held[1..]);
                        g.held_len -= 1;
                    }
                    g.held[g.held_len] = x;
                    g.held_len += 1;
                    return true;
                }
                if (!std.mem.eql(u8, f.sender orelse "", g.portal.get())) return false;
                g.handle.len = 0;
                return g.answer(conn, readAnswer(m));
            }
            if (!std.mem.eql(u8, f.sender orelse "", g.portal.get())) return false;
            if (g.session.len > 0 and std.mem.eql(u8, f.path orelse "", g.session.get()) and
                std.mem.eql(u8, f.interface orelse "", session_iface) and std.mem.eql(u8, member, "Closed"))
            {
                log.info("the portal closed our shortcuts' session: bound again with the next list", .{});
                g.session.len = 0;
                g.phase = .off;
                g.has_list = false;
                g.news = true;
                return true;
            }
            if (!std.mem.eql(u8, f.path orelse "", object_path) or !std.mem.eql(u8, f.interface orelse "", iface)) return false;
            if (!std.mem.eql(u8, member, "Activated")) return true; // Deactivated, ShortcutsChanged
            if (g.phase != .bound or !std.mem.eql(u8, f.signature, "osta{sv}")) return true;
            var r = m.reader();
            const session = r.objectPath() catch return true;
            const id = r.string() catch return true;
            if (!std.mem.eql(u8, session, g.session.get())) return true;
            for (g.list) |s| if (std.mem.eql(u8, s.id, id)) {
                if (g.activated.items.len >= max_events) return true;
                var p: Pressed = .{ .len = @intCast(id.len) };
                @memcpy(p.buf[0..id.len], id);
                try g.activated.append(g.gpa, p);
                return true;
            };
            return true;
        },
        else => return false,
    }
}

/// Our Request's Response: CreateSession's names the session, which the
/// shortcuts are bound to; BindShortcuts' says whether they were.
fn answer(g: *GlobalShortcuts, conn: *Connection, a: Answer) Connection.Error!bool {
    if (a.response != 0) return g.refuse("the GlobalShortcuts portal said no ({s}): nothing bound", if (a.response == 1) "cancelled" else "failed");
    switch (g.phase) {
        .creating => {
            if (a.session.len == 0) return g.refuse("the GlobalShortcuts session isn't named ({s}): nothing bound", "no session_handle");
            g.session = a.session;
            g.bind(conn) catch |e| {
                // Asked again by the next `set`.
                g.has_list = false;
                return e;
            };
        },
        .binding => g.phase = .bound,
        else => {},
    }
    return true;
}

/// A Request's Response: its code and, for CreateSession, the session.
const Answer = struct { response: u32, session: Name = .{} };

/// A Response that came before the reply, and who sent it.
const Held = struct { from: Name = .{}, answer: Answer };

/// `m`, a Response, read: a code of 2 (failed) when it doesn't read; no
/// session when it names none, or one too long.
fn readAnswer(m: wire.Message) Answer {
    var r = m.reader();
    if (!std.mem.eql(u8, m.header.fields.signature, "ua{sv}")) return .{ .response = 2 };
    var a: Answer = .{ .response = r.uint32() catch 2 };
    if (sessionOf(&r)) |path| _ = a.session.put(path);
    return a;
}

/// Sends BindShortcuts for the list on the session.
fn bind(g: *GlobalShortcuts, conn: *Connection) Connection.Error!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(g.gpa);
    var w: wire.Writer = .init(g.gpa, &body);
    try w.objectPath(g.session.get());
    const list = try w.beginArray('(');
    for (g.list) |s| {
        try w.structure();
        try w.string(s.id);
        const d = try w.beginArray('{');
        if (s.description.len > 0) try entry(&w, "description", s.description);
        var buf: [max_trigger]u8 = undefined;
        const t = trigger(&buf, s.trigger);
        if (t.len > 0) try entry(&w, "preferred_trigger", t);
        try w.endArray(d);
    }
    try w.endArray(list);
    try w.string(""); // ponytail: no parent window; the portal's dialog isn't tied to ours
    const o = try w.beginArray('{');
    var tok: [16]u8 = undefined;
    try entry(&w, "handle_token", g.token(&tok));
    g.expect(conn, tok[0..std.mem.indexOfScalar(u8, &tok, 0).?]);
    try w.endArray(o);
    g.serial = try conn.call(.{ .destination = bus_name, .path = object_path, .interface = iface, .member = "BindShortcuts" }, .{ .signature = "oa(sa{sv})sa{sv}", .bytes = body.items });
    g.phase = .binding;
    g.asked(monotonicMs());
}

/// The `session_handle` of CreateSession's results, an object path
/// (some portals send it as a string).
fn sessionOf(r: *wire.Reader) ?[]const u8 {
    var dict = r.array() catch return null;
    while (dict.peek() != null) {
        var e = dict.structure() catch return null;
        const k = e.string() catch return null;
        var v = e.variant() catch return null;
        if (!std.mem.eql(u8, k, "session_handle")) continue;
        const path = switch (v.peek() orelse 0) {
            'o' => v.objectPath() catch return null,
            's' => v.string() catch return null,
            else => return null,
        };
        return if (wire.validObjectPath(path)) path else null;
    }
    return null;
}

fn refuse(g: *GlobalShortcuts, comptime fmt: []const u8, why: []const u8) bool {
    log.info(fmt, .{why});
    g.phase = .none;
    g.handle.len = 0;
    g.serial = 0;
    return true;
}

/// The bus went: nothing is bound any more.
pub fn lose(g: *GlobalShortcuts) void {
    g.phase = .none;
    g.serial = 0;
    g.handle.len = 0;
    g.session.len = 0;
    g.matched = false;
    g.known = false;
    g.held_len = 0;
}

/// A new handle token in `buf`, NUL after it.
/// How long a call may go unanswered before it's logged.
pub const answer_ms = 10_000;

fn asked(g: *GlobalShortcuts, now_ms: i64) void {
    g.asked_ms = now_ms;
    g.silence_logged = false;
}

/// Logs once (info) a CreateSession or BindShortcuts the portal hasn't
/// answered `answer_ms` after it went out; nothing waited for. Called by
/// `Desktop.poll`.
pub fn checkAnswer(g: *GlobalShortcuts, now_ms: i64) void {
    if (g.silence_logged or (g.phase != .creating and g.phase != .binding)) return;
    if (now_ms - g.asked_ms < answer_ms) return;
    g.silence_logged = true;
    log.info("global shortcuts: the portal hasn't answered {t} in {d} s", .{ g.phase, answer_ms / 1000 });
}

/// When `checkAnswer` will log the call waiting, on its clock; null when
/// none waits or it was logged.
pub fn answerDeadline(g: *const GlobalShortcuts) ?i64 {
    if (g.silence_logged or (g.phase != .creating and g.phase != .binding)) return null;
    return g.asked_ms + answer_ms;
}

fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

fn token(g: *GlobalShortcuts, buf: *[16]u8) []const u8 {
    g.tokens +%= 1;
    const t = std.fmt.bufPrint(buf[0..15], "zui_gs{d}", .{g.tokens}) catch unreachable;
    buf[t.len] = 0;
    return t;
}

/// The Request path the portal will use for `tok` (Request spec:
/// `/org/freedesktop/portal/desktop/request/SENDER/TOKEN`, our unique
/// name without its ':' and with '.' as '_'), so a Response that comes
/// before the method's reply is still ours. Without a unique name (a
/// peer connection) the reply names it.
fn expect(g: *GlobalShortcuts, conn: *const Connection, tok: []const u8) void {
    g.handle.len = 0;
    const me = conn.uniqueName();
    if (me.len < 2 or me[0] != ':') return;
    var w: std.Io.Writer = .fixed(&g.handle.buf);
    w.writeAll("/org/freedesktop/portal/desktop/request/") catch return;
    for (me[1..]) |c| w.writeByte(if (c == '.') '_' else c) catch return;
    w.print("/{s}", .{tok}) catch return;
    g.handle.len = @intCast(w.buffered().len);
}

fn entry(w: *wire.Writer, key: []const u8, value: []const u8) Connection.Error!void {
    try w.structure();
    try w.string(key);
    try w.variant("s");
    try w.string(value);
}

fn busCall(g: *GlobalShortcuts, conn: *Connection, rule: []const u8) Connection.Error!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(g.gpa);
    var w: wire.Writer = .init(g.gpa, &body);
    try w.string(rule);
    _ = try conn.call(.{ .destination = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "AddMatch" }, .{ .signature = "s", .bytes = body.items });
}

fn hashOf(list: []const Shortcut) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (list) |s| for ([_][]const u8{ s.id, s.description, s.trigger }) |part| {
        h.update(std.mem.asBytes(&part.len));
        h.update(part);
    };
    h.update(std.mem.asBytes(&list.len));
    return h.final();
}

/// A shortcut as menus show it (`action.Shortcut.format`: "Ctrl+Shift+S")
/// as the XDG shortcuts spec writes a trigger ("CTRL+SHIFT+s"):
/// modifiers in capitals (Super is LOGO), the key by its keysym name.
/// Empty when it doesn't fit `buf`.
pub fn trigger(buf: *[max_trigger]u8, shortcut: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var rest = shortcut;
    const mods = [_][2][]const u8{ .{ "Ctrl+", "CTRL+" }, .{ "Shift+", "SHIFT+" }, .{ "Alt+", "ALT+" }, .{ "Super+", "LOGO+" } };
    outer: while (true) {
        for (mods) |m| if (rest.len > m[0].len and std.mem.startsWith(u8, rest, m[0])) {
            w.writeAll(m[1]) catch return "";
            rest = rest[m[0].len..];
            continue :outer;
        };
        break;
    }
    const key = if (rest.len == 1 and std.ascii.isAlphabetic(rest[0]))
        &[1]u8{std.ascii.toLower(rest[0])}
    else for (keys.shortcut_keysyms) |k| {
        if (std.mem.eql(u8, rest, k[0])) break k[1];
    } else rest;
    w.writeAll(key) catch return "";
    return w.buffered();
}

const testing = std.testing;
const test_bus = @import("../dbus/test_bus.zig");

const portal_name = ":1.7";
const create_handle = "/org/freedesktop/portal/desktop/request/1_2/zui_gs1";
const bind_handle = "/org/freedesktop/portal/desktop/request/1_2/zui_gs2";
const session_path = "/org/freedesktop/portal/desktop/session/1_2/zui_gs1";

const quit_and_find = [_]Shortcut{
    .{ .id = "app.quit", .description = "Quit", .trigger = "CTRL+q" },
    .{ .id = "app.find", .description = "Find", .trigger = "CTRL+SHIFT+f" },
};

/// The shortcuts on one end of a socket pair and the bus on the other:
/// the test plays the bus and the portal, with senders as the bus sets.
const Pair = struct {
    g: GlobalShortcuts,
    conn: Connection,
    bus: Connection,
    serial: u32 = 100,

    fn init(gpa: std.mem.Allocator) !Pair {
        var sp: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp)) != .SUCCESS) return error.TestSocket;
        return .{
            .g = .{ .gpa = gpa },
            .conn = .{ .gpa = gpa, .fd = sp[0], .unix_fds = false, .guid = @splat('0') },
            .bus = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') },
        };
    }

    fn deinit(p: *Pair) void {
        p.g.deinit();
        p.conn.deinit();
        p.bus.deinit();
    }

    /// The app's side reads what came, as `Desktop.poll` does.
    fn pump(p: *Pair) !void {
        var waited: u32 = 0;
        while (waited < 200) : (waited += 10) {
            var fds = [_]linux.pollfd{.{ .fd = p.conn.fd, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&fds, 1, 10) > 0) break;
        }
        try p.conn.receive();
        while (try p.conn.next()) |got| {
            var m = got;
            defer m.deinit(p.conn.gpa);
            _ = try p.g.take(&p.conn, m.message);
        }
        if (p.conn.wantsWrite()) try p.conn.flush();
    }

    /// The next call on the bus: `member`. Caller frees.
    fn takeCall(p: *Pair, member: []const u8) !Connection.Received {
        var m = try test_bus.waitMessage(&p.bus);
        errdefer m.deinit(p.bus.gpa);
        const f = m.message.header.fields;
        if (!std.mem.eql(u8, member, f.member orelse "")) std.debug.print("got {?s}, want {s}\n", .{ f.member, member });
        try testing.expectEqualStrings(member, f.member.?);
        return m;
    }

    /// The AddMatches `set` sends first; their replies don't matter.
    fn takeMatches(p: *Pair) !void {
        for (0..3) |_| {
            var m = try p.takeCall("AddMatch");
            m.deinit(p.bus.gpa);
        }
    }

    fn sendFrom(p: *Pair, header: wire.Header, body: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        p.serial += 1;
        var h = header;
        h.serial = p.serial;
        try wire.encode(testing.allocator, &out, .{ .header = h, .body = body });
        try test_bus.writeAll(p.bus.fd, out.items);
    }

    /// The portal answers `call` with its Request object `handle`.
    fn answer(p: *Pair, call: wire.Message, handle: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.objectPath(handle);
        try p.sendFrom(.{ .kind = .method_return, .serial = 0, .fields = .{ .reply_serial = call.header.serial, .sender = portal_name, .signature = "o" } }, body.items);
    }

    /// The Request `handle` ends with `response`; `session`, when
    /// given, under `session_handle` as a variant of `sig`.
    fn respond(p: *Pair, from: []const u8, handle: []const u8, response: u32, sig: []const u8, session: ?[]const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.uint32(response);
        const a = try w.beginArray('{');
        if (session) |s| {
            try w.structure();
            try w.string("session_handle");
            try w.variant(sig);
            if (sig[0] == 'o') try w.objectPath(s) else if (sig[0] == 's') try w.string(s) else try w.uint32(1);
        }
        try w.endArray(a);
        try p.sendFrom(.{ .kind = .signal, .serial = 0, .fields = .{ .path = handle, .interface = "org.freedesktop.portal.Request", .member = "Response", .sender = from, .signature = "ua{sv}" } }, body.items);
    }

    /// The portal says shortcut `id` of `session` was pressed.
    fn activate(p: *Pair, from: []const u8, member: []const u8, session: []const u8, id: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.objectPath(session);
        try w.string(id);
        try w.uint64(5);
        const a = try w.beginArray('{');
        try w.endArray(a);
        try p.sendFrom(.{ .kind = .signal, .serial = 0, .fields = .{ .path = object_path, .interface = iface, .member = member, .sender = from, .signature = "osta{sv}" } }, body.items);
    }

    /// Through CreateSession and BindShortcuts to a bound session.
    fn bind(p: *Pair, list: []const Shortcut) !void {
        try p.g.set(&p.conn, list);
        if (p.conn.wantsWrite()) try p.conn.flush();
        try p.takeMatches();
        var create = try p.takeCall("CreateSession");
        defer create.deinit(p.bus.gpa);
        try p.answer(create.message, create_handle);
        try p.respond(portal_name, create_handle, 0, "o", session_path);
        try p.pump();
        var bind_call = try p.takeCall("BindShortcuts");
        defer bind_call.deinit(p.bus.gpa);
        try p.answer(bind_call.message, bind_handle);
        try p.respond(portal_name, bind_handle, 0, "o", null);
        try p.pump();
    }

    fn expectQuiet(p: *Pair) !void {
        try p.bus.receive();
        if (try p.bus.next()) |got| {
            var m = got;
            defer m.deinit(p.bus.gpa);
            std.debug.print("unexpected {?s}\n", .{m.message.header.fields.member});
            return error.TestUnexpectedMessage;
        }
    }
};

/// The a{sv}'s string (or object path) at `key`; null when it's not there.
fn option(r: *wire.Reader, key: []const u8) !?[]const u8 {
    var dict = try r.array();
    var found: ?[]const u8 = null;
    while (dict.peek() != null) {
        var e = try dict.structure();
        const k = try e.string();
        var v = try e.variant();
        if (std.mem.eql(u8, k, key)) found = if (v.peek() == 'o') try v.objectPath() else try v.string() else try v.skip();
    }
    return found;
}

test "#809: CreateSession, then BindShortcuts on the session its Response named, each with its trigger; an Activated on it heard once" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.takeMatches(); // before the call, so no Response is missed
    var create = try p.takeCall("CreateSession");
    defer create.deinit(p.bus.gpa);
    const cf = create.message.header.fields;
    try testing.expectEqualStrings(bus_name, cf.destination.?);
    try testing.expectEqualStrings(object_path, cf.path.?);
    try testing.expectEqualStrings(iface, cf.interface.?);
    try testing.expectEqualStrings("a{sv}", cf.signature);
    var cr = create.message.reader();
    try testing.expect((try option(&cr, "session_handle_token")) != null);
    var cr2 = create.message.reader();
    try testing.expect((try option(&cr2, "handle_token")) != null);
    try testing.expectEqual(.creating, p.g.phase);
    try p.answer(create.message, create_handle);
    // Another sender's Response on our path: not the portal's, ignored.
    try p.respond(":1.9", create_handle, 0, "o", "/elsewhere");
    try p.respond(portal_name, create_handle, 0, "o", session_path);
    try p.pump();
    var bind_call = try p.takeCall("BindShortcuts");
    defer bind_call.deinit(p.bus.gpa);
    try testing.expectEqualStrings("oa(sa{sv})sa{sv}", bind_call.message.header.fields.signature);
    var br = bind_call.message.reader();
    try testing.expectEqualStrings(session_path, try br.objectPath());
    var list = try br.array();
    for (quit_and_find) |s| {
        var e = try list.structure();
        try testing.expectEqualStrings(s.id, try e.string());
        var e2 = e;
        try testing.expectEqualStrings(s.description, (try option(&e, "description")).?);
        try testing.expectEqualStrings(s.trigger, (try option(&e2, "preferred_trigger")).?);
    }
    try testing.expect(list.peek() == null);
    try testing.expectEqualStrings("", try br.string()); // no parent window
    try testing.expect((try option(&br, "handle_token")) != null);
    try p.answer(bind_call.message, bind_handle);
    try p.respond(portal_name, bind_handle, 0, "o", null);
    try p.pump();
    try testing.expectEqual(.bound, p.g.phase);
    // The portal's on our session: heard. Another sender's, another
    // session's, an id we never bound, a release: not.
    try p.activate(":1.9", "Activated", session_path, "app.quit");
    try p.activate(portal_name, "Activated", "/org/freedesktop/portal/desktop/session/1_2/other", "app.quit");
    try p.activate(portal_name, "Activated", session_path, "app.nope");
    try p.activate(portal_name, "Deactivated", session_path, "app.quit");
    try p.activate(portal_name, "Activated", session_path, "app.find");
    try p.pump();
    try testing.expectEqual(1, p.g.activated.items.len);
    try testing.expectEqualStrings("app.find", p.g.activated.items[0].id());
    p.g.clearActivated();
    try testing.expectEqual(0, p.g.activated.items.len);
    // The same list again sends nothing.
    try p.g.set(&p.conn, &quit_and_find);
    try p.expectQuiet();
}

test "#809: no portal: an error answering CreateSession binds nothing, the same list isn't asked again; a refused BindShortcuts neither" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.takeMatches();
    var create = try p.takeCall("CreateSession");
    defer create.deinit(p.bus.gpa);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.string("no such interface");
    try p.sendFrom(.{ .kind = .@"error", .serial = 0, .fields = .{ .reply_serial = create.message.header.serial, .error_name = "org.freedesktop.DBus.Error.UnknownMethod", .sender = portal_name, .signature = "s" } }, body.items);
    try p.pump();
    try testing.expectEqual(.none, p.g.phase);
    try p.g.set(&p.conn, &quit_and_find);
    try p.expectQuiet();

    // Another portal that refuses the binding (the user said no).
    var q: Pair = try .init(testing.allocator);
    defer q.deinit();
    try q.g.set(&q.conn, &quit_and_find);
    if (q.conn.wantsWrite()) try q.conn.flush();
    try q.takeMatches();
    var c2 = try q.takeCall("CreateSession");
    defer c2.deinit(q.bus.gpa);
    try q.answer(c2.message, create_handle);
    try q.respond(portal_name, create_handle, 0, "o", session_path);
    try q.pump();
    var b2 = try q.takeCall("BindShortcuts");
    defer b2.deinit(q.bus.gpa);
    try q.answer(b2.message, bind_handle);
    try q.respond(portal_name, bind_handle, 1, "o", null);
    try q.pump();
    try testing.expectEqual(.none, q.g.phase);
    try q.activate(portal_name, "Activated", session_path, "app.quit");
    try q.pump();
    try testing.expectEqual(0, q.g.activated.items.len);
}

test "#809: a changed list closes the session and opens another; none closes it; a session handle that isn't a path binds nothing" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.bind(&quit_and_find);
    try p.g.set(&p.conn, quit_and_find[0..1]);
    if (p.conn.wantsWrite()) try p.conn.flush();
    var close = try p.takeCall("Close");
    try testing.expectEqualStrings(session_path, close.message.header.fields.path.?);
    try testing.expectEqualStrings("org.freedesktop.portal.Session", close.message.header.fields.interface.?);
    close.deinit(p.bus.gpa);
    var create = try p.takeCall("CreateSession");
    create.deinit(p.bus.gpa);
    // The old session's presses are no longer heard.
    try p.activate(portal_name, "Activated", session_path, "app.quit");
    try p.pump();
    try testing.expectEqual(0, p.g.activated.items.len);
    try p.g.set(&p.conn, &.{});
    if (p.conn.wantsWrite()) try p.conn.flush();
    try testing.expectEqual(.off, p.g.phase);
    try p.expectQuiet(); // no session yet: nothing to close

    // A Response whose session handle is a number: nothing bound.
    var q: Pair = try .init(testing.allocator);
    defer q.deinit();
    try q.g.set(&q.conn, &quit_and_find);
    if (q.conn.wantsWrite()) try q.conn.flush();
    try q.takeMatches();
    var c2 = try q.takeCall("CreateSession");
    defer c2.deinit(q.bus.gpa);
    try q.answer(c2.message, create_handle);
    try q.respond(portal_name, create_handle, 0, "u", "x");
    try q.pump();
    try testing.expectEqual(.none, q.g.phase);
    try q.expectQuiet();
}

test "#809: an Activated that doesn't read (wrong signature, cut short) is ignored; past max_events the oldest stay" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.bind(&quit_and_find);
    try p.sendFrom(.{ .kind = .signal, .serial = 0, .fields = .{ .path = object_path, .interface = iface, .member = "Activated", .sender = portal_name, .signature = "s" } }, "\x03\x00\x00\x00abc\x00");
    try p.pump();
    try testing.expectEqual(0, p.g.activated.items.len);
    for (0..max_events + 3) |_| try p.activate(portal_name, "Activated", session_path, "app.quit");
    try p.pump();
    try testing.expectEqual(max_events, p.g.activated.items.len);
}

test "#809: out of memory in set leaves nothing half sent: the next set asks again" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.g.gpa = failing.allocator();
    p.conn.gpa = failing.allocator();
    try testing.expectError(error.OutOfMemory, p.g.set(&p.conn, &quit_and_find));
    p.g.gpa = testing.allocator;
    p.conn.gpa = testing.allocator;
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.takeMatches();
    var create = try p.takeCall("CreateSession");
    create.deinit(p.bus.gpa);
}

test "#922 review: out of memory after the old session's Close: the same list asks again, never left unbound" {
    const other = [_]Shortcut{.{ .id = "app.other", .description = "Other", .trigger = "CTRL+o" }};
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        var p: Pair = try .init(testing.allocator);
        defer p.deinit();
        try p.bind(&quit_and_find);
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        p.g.gpa = failing.allocator();
        p.conn.gpa = failing.allocator();
        const got = p.g.set(&p.conn, &other);
        p.g.gpa = testing.allocator;
        p.conn.gpa = testing.allocator;
        got catch {
            // Whatever failed: a session gone means the old list asks again.
            if (p.g.session.len == 0) try testing.expect(!p.g.has_list);
            continue;
        };
        break;
    } else return error.TestNeverSucceeded;
}

test "#922 review: a list changed while CreateSession is on its way closes that Request; silence logged once after answer_ms" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    const me = ":1.2";
    @memcpy(p.conn.name_buf[0..me.len], me);
    p.conn.name_len = me.len;
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.takeMatches();
    var c1 = try p.takeCall("CreateSession");
    c1.deinit(p.bus.gpa);
    const handle = p.g.handle.get();
    try testing.expect(handle.len > 0);
    var held: [128]u8 = undefined;
    @memcpy(held[0..handle.len], handle);
    const first = held[0..handle.len];
    // Not answered: logged once, after answer_ms; the loop's wait knows when.
    try testing.expectEqual(p.g.asked_ms + answer_ms, p.g.answerDeadline().?);
    p.g.checkAnswer(p.g.asked_ms + answer_ms - 1);
    try testing.expect(!p.g.silence_logged);
    p.g.checkAnswer(p.g.asked_ms + answer_ms);
    try testing.expect(p.g.silence_logged);
    try testing.expectEqual(null, p.g.answerDeadline());
    try p.g.set(&p.conn, quit_and_find[0..1]);
    if (p.conn.wantsWrite()) try p.conn.flush();
    var close = try p.takeCall("Close");
    defer close.deinit(p.bus.gpa);
    try testing.expectEqualStrings(request_iface, close.message.header.fields.interface.?);
    try testing.expectEqualStrings(first, close.message.header.fields.path.?);
    var c2 = try p.takeCall("CreateSession");
    c2.deinit(p.bus.gpa);
    try testing.expect(!p.g.silence_logged); // a new call, a new wait
}

test "#809: trigger: shortcuts as the XDG shortcuts spec writes them" {
    var buf: [max_trigger]u8 = undefined;
    try testing.expectEqualStrings("CTRL+SHIFT+s", trigger(&buf, "Ctrl+Shift+S"));
    try testing.expectEqualStrings("LOGO+ALT+Page_Down", trigger(&buf, "Super+Alt+Page Down"));
    try testing.expectEqualStrings("F3", trigger(&buf, "F3"));
    try testing.expectEqualStrings("CTRL+plus", trigger(&buf, "Ctrl++"));
}

test "#809 review: an id too long to bind or empty isn't kept: an Activated naming it adds nothing" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    const long: [70]u8 = @splat('a');
    try p.bind(&.{ .{ .id = &long, .description = "Long", .trigger = "CTRL+l" }, .{ .id = "", .description = "None", .trigger = "" }, quit_and_find[0] });
    try testing.expectEqual(1, p.g.list.len);
    try p.activate(portal_name, "Activated", session_path, &long);
    try p.activate(portal_name, "Activated", session_path, "");
    try p.pump();
    try testing.expectEqual(0, p.g.activated.items.len);
}

test "#809 review: an id or label that isn't a D-Bus string: the id left out, the label's description left out, the body whole" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.g.set(&p.conn, &.{ .{ .id = "a\x00b", .description = "Bad id", .trigger = "" }, .{ .id = "app.save", .description = "Sa\xffve", .trigger = "CTRL+s" } });
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.takeMatches();
    var create = try p.takeCall("CreateSession");
    defer create.deinit(p.bus.gpa);
    try p.answer(create.message, create_handle);
    try p.respond(portal_name, create_handle, 0, "o", session_path);
    try p.pump();
    var bind_call = try p.takeCall("BindShortcuts");
    defer bind_call.deinit(p.bus.gpa);
    var br = bind_call.message.reader();
    _ = try br.objectPath();
    var list = try br.array();
    var e = try list.structure();
    try testing.expectEqualStrings("app.save", try e.string());
    var e2 = e;
    try testing.expectEqual(null, try option(&e, "description"));
    try testing.expectEqualStrings("CTRL+s", (try option(&e2, "preferred_trigger")).?);
    try testing.expect(list.peek() == null);
    try testing.expectEqualStrings("", try br.string());
    try testing.expect((try option(&br, "handle_token")) != null);
}

test "#809 review: out of memory binding after the session came: the same list asks again" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.takeMatches();
    var create = try p.takeCall("CreateSession");
    defer create.deinit(p.bus.gpa);
    try p.answer(create.message, create_handle);
    try p.respond(portal_name, create_handle, 0, "o", session_path);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.g.gpa = failing.allocator();
    try testing.expectError(error.OutOfMemory, p.pump());
    p.g.gpa = testing.allocator;
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    var close = try p.takeCall("Close");
    close.deinit(p.bus.gpa);
    var again = try p.takeCall("CreateSession");
    again.deinit(p.bus.gpa);
}

test "#809 review: a Response before the reply, on the Request path our name and token make, is taken" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    const me = ":1.2";
    @memcpy(p.conn.name_buf[0..me.len], me);
    p.conn.name_len = me.len;
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.takeMatches();
    var create = try p.takeCall("CreateSession");
    defer create.deinit(p.bus.gpa);
    var cr = create.message.reader();
    const tok = (try option(&cr, "handle_token")).?;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/org/freedesktop/portal/desktop/request/1_2/{s}", .{tok});
    try p.respond(portal_name, path, 0, "o", session_path);
    try p.answer(create.message, path);
    try p.pump();
    var bind_call = try p.takeCall("BindShortcuts");
    bind_call.deinit(p.bus.gpa);
    try testing.expectEqual(.binding, p.g.phase);
}

test "#809 review: the portal closing our session unbinds; the same list asks again" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.bind(&quit_and_find);
    try p.sendFrom(.{ .kind = .signal, .serial = 0, .fields = .{ .path = "/elsewhere", .interface = "org.freedesktop.portal.Session", .member = "Closed", .sender = portal_name, .signature = "a{sv}" } }, "\x00\x00\x00\x00\x00\x00\x00\x00");
    try p.pump();
    try testing.expectEqual(.bound, p.g.phase);
    try testing.expect(!p.g.news);
    try p.sendFrom(.{ .kind = .signal, .serial = 0, .fields = .{ .path = session_path, .interface = "org.freedesktop.portal.Session", .member = "Closed", .sender = portal_name, .signature = "a{sv}" } }, "\x00\x00\x00\x00\x00\x00\x00\x00");
    try p.pump();
    try testing.expectEqual(.off, p.g.phase);
    try testing.expect(p.g.news); // a frame binds it again
    try p.activate(portal_name, "Activated", session_path, "app.quit");
    try p.pump();
    try testing.expectEqual(0, p.g.activated.items.len);
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    var again = try p.takeCall("CreateSession");
    again.deinit(p.bus.gpa);
}

test "#809 review: a Response before the reply from another sender is never ours, early or late" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    const me = ":1.2";
    @memcpy(p.conn.name_buf[0..me.len], me);
    p.conn.name_len = me.len;
    try p.g.set(&p.conn, &quit_and_find);
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.takeMatches();
    var create = try p.takeCall("CreateSession");
    defer create.deinit(p.bus.gpa);
    var cr = create.message.reader();
    const tok = (try option(&cr, "handle_token")).?;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/org/freedesktop/portal/desktop/request/1_2/{s}", .{tok});
    // Another client, first, naming a session of its own.
    try p.respond(":1.9", path, 0, "o", "/org/freedesktop/portal/desktop/session/1_2/evil");
    try p.answer(create.message, path);
    try p.pump();
    try testing.expectEqual(.creating, p.g.phase);
    try p.expectQuiet();
    // The portal's own Response, after its reply: bound on its session.
    try p.respond(":1.9", path, 0, "o", "/org/freedesktop/portal/desktop/session/1_2/evil");
    try p.respond(portal_name, path, 0, "o", session_path);
    try p.pump();
    var bind_call = try p.takeCall("BindShortcuts");
    defer bind_call.deinit(p.bus.gpa);
    var br = bind_call.message.reader();
    try testing.expectEqualStrings(session_path, try br.objectPath());
}
