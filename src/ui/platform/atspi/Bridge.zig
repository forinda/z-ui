// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The AT-SPI2 bridge: zui's semantic tree, read by screen readers
//! (Orca) and other assistive tools over D-Bus.
//!
//! AT-SPI2 runs on its own bus, the accessibility bus, whose address the
//! session bus gives (`org.a11y.Bus.GetAddress`). An app connects to it,
//! puts an application object at `/org/a11y/atspi/accessible/root`, and
//! asks the registry to embed it in the desktop (`Socket.Embed`); from
//! then on clients call the app's objects to walk its tree: each object
//! answers who its parent and children are (`Accessible`), where it is
//! (`Component`), and its properties (`Properties`). Objects are named by
//! a bus name and an object path, `(so)`.
//!
//! The bridge answers from the last frame's nodes (`View.nodes`); it keeps
//! nothing of them between polls. `frame` sends what each frame shown
//! changed as events (`events.zig`), while the registry says someone
//! listens; what's past a turn's budget goes from the next polls. Under the application sits one frame,
//! the window (`/org/a11y/atspi/accessible/window`, its name the title),
//! and under it the tree's roots, as GTK puts its toplevels under its
//! application. Paths:
//!
//! - a node with an id: its id in 16 hex digits
//!   (`/org/a11y/atspi/accessible/00c0ffee00c0ffee`), the same every
//!   frame the widget is built;
//! - a node without one: the path of its nearest ancestor with an id,
//!   then its index among its parent's children for each step down
//!   (`..._2_0`); `x` stands for the top when no ancestor has an id
//!   (`.../x_3`). Stable while the nodes above it in its parent keep
//!   their number. At most `max_steps` steps: an id-less node deeper
//!   than that below an id has no path and is left out of the tree;
//!   the nodes with ids under it hang off its nearest ancestor with one.
//!
//! A path whose node is gone (a closed dialog) is answered as GDBus,
//! and so GTK, answers a path nothing is registered at:
//! `org.freedesktop.DBus.Error.UnknownMethod`, "Object does not exist at
//! path". libatspi takes any error as the object being gone.
//!
//! Coordinates are logical pixels (node bounds over the scale) relative
//! to the window, for every coordinate type: Wayland tells no app where
//! its window is on the screen, so "screen" coordinates are the window's
//! too, as in GTK 4. "Parent" coordinates are relative to the parent.
//!
//! The bus is untrusted: every argument is read through `wire.Reader`
//! against the method's signature (a mismatch is `InvalidArgs`), a poll
//! answers at most `max_messages` calls and a reply is at most
//! `max_reply` bytes (else `LimitsExceeded`).
//!
//! Spec: https://gitlab.gnome.org/GNOME/at-spi2-core/-/tree/main/xml
//! (Accessible.xml, Application.xml, Component.xml, Socket.xml, Registry.xml), and
//! GTK 4's gtk/a11y/gtkatspiroot.c and gtkatspicontext.c for what a
//! toolkit answers.
//!
//! Linux only (the D-Bus client is).
// ponytail: no Action, Text or Value interface yet (they come in
// `answer`), so no text-changed or caret events either: a field's text
// changing is sent as its `accessible-value`. The Cache interface answers
// empty: clients walk the tree.

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("../dbus/Connection.zig");
const wire = @import("../dbus/wire.zig");
const semantics = @import("../../core/semantics.zig");
const Id = @import("../../core/id.zig").Id;
const roles = @import("roles.zig");
const events = @import("events.zig");
const build_options = @import("build_options");
const builtin = @import("builtin");
const log = std.log.scoped(.atspi);

const Bridge = @This();

gpa: std.mem.Allocator,
/// Our connection to the accessibility bus.
conn: Connection,
/// What we're embedded in (the registry's desktop), from `Embed`: the
/// application's parent.
parent_name: []u8 = &.{},
parent_path: []u8 = &.{},
/// The application's name (its `Name`).
app_name: []u8 = &.{},
locale_buf: [max_locale]u8 = undefined,
locale_len: u8 = 0,
/// The id the registry gave the application (`Application.Id`).
app_id: i32 = 0,
/// The bus hung up: nothing more is read or answered.
gone: bool = false,
/// A reply's body, reused.
body: std.ArrayList(u8) = .empty,
/// Text made valid for the wire, reused.
scratch: std.ArrayList(u8) = .empty,
/// The last frame's tree, to send what the next changes (`frame`).
tracker: events.Tracker = .{},
/// A frame's events, reused.
changes: std.ArrayList(events.Event) = .empty,
/// Event listeners the registry has, from its answer to
/// `GetRegisteredEvents`; null until it says, while it's asked again
/// (after each of its listener signals), or if it can't: then events
/// are sent.
listeners: ?u32 = null,
/// The serial of our `GetRegisteredEvents` call, until it's answered.
registered_serial: u32 = 0,
/// A listener signal came while that call was out: its answer may be
/// older than the signal, so the registry is asked again.
ask_again: bool = false,

/// The application's path: where the registry and clients find it.
pub const root_path = "/org/a11y/atspi/accessible/root";
/// The window's path: the application's one child.
pub const window_path = path_prefix ++ "window";
/// Most calls one `poll` answers; the rest wait for the next.
pub const max_messages = 64;
/// Longest reply body, in bytes; a bigger one is `LimitsExceeded`.
pub const max_reply = 1 << 20;
/// How soon to poll again when `poll` left work (calls past the budget,
/// replies the socket didn't take yet), in ms.
pub const retry_ms = 10;
/// Most steps an id-less node's path takes below its nearest id.
pub const max_steps = 16;

/// What every object path but the application's starts with.
pub const path_prefix = "/org/a11y/atspi/accessible/";
const null_path = "/org/a11y/atspi/null";
/// Where libatspi looks for a cache of the whole tree (Cache.xml).
const cache_path = "/org/a11y/atspi/cache";
const max_path = path_prefix.len + 16 + max_steps * 11;
const max_locale = 64;
/// How long `open` waits for each step: connecting to a bus (handshake
/// and Hello) or an answer from one.
const call_timeout_ms = 2000;

const accessible_iface = "org.a11y.atspi.Accessible";
const application_iface = "org.a11y.atspi.Application";
const component_iface = "org.a11y.atspi.Component";
const properties_iface = "org.freedesktop.DBus.Properties";
const introspectable_iface = "org.freedesktop.DBus.Introspectable";
const registry_name = "org.a11y.atspi.Registry";
const registry_path = "/org/a11y/atspi/registry";
const registry_iface = "org.a11y.atspi.Registry";

/// What a poll answers from: the last frame's tree and the window.
pub const View = struct {
    /// The semantic tree (`Ui.semantics`), borrowed for the poll.
    nodes: []const semantics.Node = &.{},
    /// The window's title: the frame's name.
    title: []const u8 = "",
    /// The window's size, in pixels, as the nodes' bounds.
    width: i32 = 0,
    height: i32 = 0,
    /// Pixels per logical pixel: what bounds are divided by.
    scale: f32 = 1,
    /// The window has the keyboard focus.
    active: bool = false,
};

/// Connects to the accessibility bus and embeds the application, named
/// `app_name`, in the desktop. `env` gives the session bus
/// (`DBUS_SESSION_BUS_ADDRESS`, `XDG_RUNTIME_DIR`) and the locale
/// (`LC_ALL`, `LC_MESSAGES`, `LANG`). Null when there's no accessibility
/// bus or it doesn't answer: a normal state (logged at info), the app
/// runs without. Blocks while the buses answer: at most
/// `call_timeout_ms` for each of its four steps (the session bus, its
/// answer, the accessibility bus, the registry's), 8 s in all.
/// Caller `deinit`s; set `Ui.accessibility` to it.
pub fn open(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, app_name: []const u8) error{OutOfMemory}!?Bridge {
    var session = Connection.openSession(gpa, env, call_timeout_ms) catch |e| return noBus("no session bus", e);
    defer session.deinit();
    var reply = session.callWait(.{
        .destination = "org.a11y.Bus",
        .path = "/org/a11y/bus",
        .interface = "org.a11y.Bus",
        .member = "GetAddress",
    }, .{}, call_timeout_ms) catch |e| return noBus("no accessibility bus", e);
    defer reply.deinit(gpa);
    var r = reply.message.reader();
    const bus_address = r.string() catch |e| return noBus("no accessibility bus", e);
    const conn = Connection.openAddress(gpa, bus_address, call_timeout_ms) catch |e| return noBus("the accessibility bus didn't answer", e);
    return embed(gpa, conn, app_name, localeOf(env)) catch |e| return noBus("the registry didn't take us", e);
}

/// Hangs up on the accessibility bus (the registry drops the
/// application) and frees everything.
pub fn deinit(b: *Bridge) void {
    b.conn.deinit();
    b.gpa.free(b.parent_name);
    b.gpa.free(b.parent_path);
    b.gpa.free(b.app_name);
    b.body.deinit(b.gpa);
    b.scratch.deinit(b.gpa);
    b.tracker.deinit(b.gpa);
    b.changes.deinit(b.gpa);
    b.* = undefined;
}

/// The fd a frame loop waits on: readable when a call came. -1 once the
/// bus is gone.
pub fn fd(b: *const Bridge) linux.fd_t {
    return if (b.gone) -1 else b.conn.fd;
}

/// Reads what came, without blocking, and answers it from `view` (at most
/// `max_messages` calls); events the last turn couldn't send go next,
/// from `view` (the tree of the frame shown), `events.max_events` a
/// poll. Returns true when work is left: calls past the budget, events
/// waiting or replies the socket didn't take yet; poll again within
/// `retry_ms`. A bus that hangs up or can't be trusted ends the bridge
/// (logged at info): `fd` is -1 and polls do nothing.
pub fn poll(b: *Bridge, view: View) error{OutOfMemory}!bool {
    if (b.gone) return false;
    b.conn.receive() catch |e| switch (e) {
        error.Disconnected => {}, // whole calls read before it are still answered
        else => return b.lose(e),
    };
    var handled: usize = 0;
    while (handled < max_messages) {
        // A bus that isn't reading gets no more replies queued: the calls
        // wait, unread, until it drains.
        if (b.conn.wantsWrite()) {
            b.conn.flush() catch |e| switch (e) {
                error.Disconnected => return b.lose(e),
                else => {},
            };
            if (b.conn.wantsWrite()) break;
        }
        var m = (b.conn.next() catch |e| return b.lose(e)) orelse break;
        defer m.deinit(b.gpa);
        handled += 1;
        b.answer(m.message, view) catch |e| switch (e) {
            error.OutOfMemory, error.Disconnected => return b.lose(e),
            else => log.warn("a reply wasn't sent: {t}", .{e}),
        };
    }
    if (b.conn.wantsWrite()) b.conn.flush() catch |e| switch (e) {
        error.Disconnected => return b.lose(e),
        else => {},
    };
    if (b.waiting() and !b.conn.wantsWrite()) {
        _ = try b.sendChanges(view);
        if (b.gone) return false;
    }
    if (b.body.capacity > max_reply) b.body.clearAndFree(b.gpa);
    return handled == max_messages or b.conn.wantsWrite() or b.waiting();
}

// Opening

fn noBus(why: []const u8, e: anyerror) error{OutOfMemory}!?Bridge {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    log.info("{s} ({s}): accessibility off", .{ why, @errorName(e) });
    return null;
}

/// Takes `conn`, connected to the accessibility bus, and embeds the
/// application in the registry's desktop, keeping the parent it gives.
/// Closes `conn` on failure.
fn embed(gpa: std.mem.Allocator, conn: Connection, app_name: []const u8, locale_name: []const u8) Connection.Error!Bridge {
    var b: Bridge = .{ .gpa = gpa, .conn = conn };
    errdefer b.deinit();
    b.app_name = try gpa.dupe(u8, if (validText(app_name)) app_name else "");
    const loc = locale_name[0..@min(locale_name.len, max_locale)]; // `localeOf` keeps it short
    @memcpy(b.locale_buf[0..loc.len], loc);
    b.locale_len = @intCast(loc.len);

    var w: wire.Writer = .init(gpa, &b.body);
    try w.structure();
    try w.string(b.conn.uniqueName());
    try w.objectPath(root_path);
    // The registry sets `Application.Id` before it answers: that call
    // waits in the connection for the first `poll`.
    var reply = try b.conn.callWait(.{
        .destination = "org.a11y.atspi.Registry",
        .path = root_path,
        .interface = "org.a11y.atspi.Socket",
        .member = "Embed",
    }, .{ .signature = "(so)", .bytes = b.body.items }, call_timeout_ms);
    defer reply.deinit(gpa);
    var r = reply.message.reader();
    var parent = r.structure() catch return error.UnexpectedReply;
    const name = parent.string() catch return error.UnexpectedReply;
    const path = parent.objectPath() catch return error.UnexpectedReply;
    if (name.len > 255) return error.UnexpectedReply; // a bus name is at most 255 bytes
    b.parent_name = try gpa.dupe(u8, name);
    b.parent_path = try gpa.dupe(u8, path);
    try b.watchListeners();
    log.info("on the accessibility bus as {s}", .{b.conn.uniqueName()});
    return b;
}

/// Asks to hear the registry's `EventListenerRegistered` and
/// `EventListenerDeregistered`, and for the listeners it has now
/// (answered in `poll`), as GTK does: events go only while someone
/// listens. Nothing waits for an answer.
fn watchListeners(b: *Bridge) Connection.Error!void {
    b.body.clearRetainingCapacity();
    var w: wire.Writer = .init(b.gpa, &b.body);
    try w.string("type='signal',sender='" ++ registry_name ++ "',interface='" ++ registry_iface ++ "',path='" ++ registry_path ++ "'");
    _ = try b.conn.call(.{
        .destination = "org.freedesktop.DBus",
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = "AddMatch",
        .flags = .{ .no_reply_expected = true },
    }, .{ .signature = "s", .bytes = b.body.items });
    try b.askListeners();
}

/// Asks the registry which listeners it has (answered in `poll`).
fn askListeners(b: *Bridge) Connection.Error!void {
    b.ask_again = false;
    b.registered_serial = try b.conn.call(.{
        .destination = registry_name,
        .path = registry_path,
        .interface = registry_iface,
        .member = "GetRegisteredEvents",
    }, .{});
}

/// Takes what the registry says about listeners: the answer to
/// `GetRegisteredEvents` (`a(ss)`, one per listener and event) sets the
/// count. Its signals only make it unknown, and the registry is asked
/// again: GNOME's registry sends `EventListenerDeregistered` for any
/// client leaving the bus, even one that listened to nothing, and one
/// signal can stand for several listeners, so counting them drifts.
/// One call is out at a time. A malformed answer leaves the count
/// unknown.
fn hearListeners(b: *Bridge, m: wire.Message) Connection.Error!void {
    const f = m.header.fields;
    if (m.header.kind == .method_return or m.header.kind == .@"error") {
        if (b.registered_serial == 0 or f.reply_serial != b.registered_serial) return;
        b.registered_serial = 0;
        if (b.ask_again) return b.askListeners();
        // An error: we can't know, so events go (`listeners` stays null).
        if (m.header.kind == .@"error" or !eql(f.signature, "a(ss)")) return;
        var r = m.reader();
        var list = r.array() catch return;
        var n: u32 = 0;
        while (list.peek() != null) : (n +|= 1) list.skip() catch return;
        b.listeners = n;
        return;
    }
    if (m.header.kind != .signal) return;
    if (!eql(f.path orelse "", registry_path) or !eql(f.interface orelse "", registry_iface)) return;
    const member = f.member orelse return;
    if ((eql(member, "EventListenerRegistered") and eql(f.signature, "ssas")) or
        (eql(member, "EventListenerDeregistered") and eql(f.signature, "ss")))
    {
        b.listeners = null;
        if (b.registered_serial != 0) b.ask_again = true else try b.askListeners();
    }
}

/// Whether events are sent: someone listens, or the registry didn't say.
fn listening(b: *const Bridge) bool {
    return (b.listeners orelse 1) > 0;
}

/// Events wait for a turn of their own (`events.Tracker.pending`), and
/// someone hears them.
fn waiting(b: *const Bridge) bool {
    return b.tracker.pending and b.listening();
}

/// Sends what changed since the last frame (`events.zig`): call it with
/// each frame shown. The first frame sends nothing but the window's
/// activation; at most `events.max_events` tree events go per frame, the
/// rest from the next polls. Returns true when signals wait for the
/// socket or for a turn: poll within `retry_ms`.
pub fn frame(b: *Bridge, view: View) error{OutOfMemory}!bool {
    if (b.gone) return false;
    return b.sendChanges(view);
}

/// Diffs `view` with what was sent and sends the difference, at most
/// `events.max_events` tree events. Returns as `frame` does.
fn sendChanges(b: *Bridge, view: View) error{OutOfMemory}!bool {
    b.changes.clearRetainingCapacity();
    try b.tracker.diff(b.gpa, view.nodes, view.active, &b.changes);
    if (b.listening()) for (b.changes.items) |e| {
        b.emit(e) catch |err| switch (err) {
            error.OutOfMemory, error.Disconnected => return b.lose(err),
            // The bus isn't reading: the rest of this frame's events go.
            else => {
                log.debug("events dropped: {t}", .{err});
                break;
            },
        };
    };
    if (b.conn.wantsWrite()) b.conn.flush() catch |e| switch (e) {
        error.Disconnected => return b.lose(e),
        else => {},
    };
    return b.conn.wantsWrite() or b.waiting();
}

/// Sends `e` as a `(siiva{sv})` signal: GTK's arguments, no properties.
fn emit(b: *Bridge, e: events.Event) Connection.Error!void {
    b.body.clearRetainingCapacity();
    var w: wire.Writer = .init(b.gpa, &b.body);
    try w.string(e.detail);
    try w.int32(e.detail1);
    try w.int32(0);
    if (e.child) |child| {
        try w.variant("(so)");
        try w.structure();
        try w.string(b.conn.uniqueName());
        try w.objectPath(child);
    } else {
        try w.variant("s");
        try w.string(try b.validated(e.text));
    }
    try w.endArray(try w.beginArray('{'));
    const iface: []const u8, const member: []const u8 = switch (e.kind) {
        .state => .{ "org.a11y.atspi.Event.Object", "StateChanged" },
        .property => .{ "org.a11y.atspi.Event.Object", "PropertyChange" },
        .children => .{ "org.a11y.atspi.Event.Object", "ChildrenChanged" },
        .focus => .{ "org.a11y.atspi.Event.Focus", "Focus" },
        .activate => .{ "org.a11y.atspi.Event.Window", "Activate" },
        .deactivate => .{ "org.a11y.atspi.Event.Window", "Deactivate" },
    };
    try b.conn.signal(e.path, iface, member, .{ .signature = "siiva{sv}", .bytes = b.body.items });
}

/// The locale for `Locale` and `GetLocale`: the first of LC_ALL,
/// LC_MESSAGES and LANG set, as setlocale reads them; "C" without.
fn localeOf(env: *const std.process.Environ.Map) []const u8 {
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |key| {
        const v = env.get(key) orelse continue;
        if (v.len == 0) continue;
        return if (v.len <= max_locale and validText(v)) v else "C";
    }
    return "C";
}

fn lose(b: *Bridge, e: Connection.Error) error{OutOfMemory}!bool {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    log.info("the accessibility bus is gone ({t}): accessibility off", .{e});
    b.gone = true;
    return false;
}

// Objects and paths

/// An object we answer for.
const Object = union(enum) {
    /// The application.
    root,
    /// The window, the application's one child.
    window,
    /// A node of the tree, by index.
    node: u32,
};

/// The object at `path` in `nodes`, or null if there's none (any more).
fn resolve(path: []const u8, nodes: []const semantics.Node) ?Object {
    if (!std.mem.startsWith(u8, path, path_prefix)) return null;
    const rest = path[path_prefix.len..];
    if (std.mem.eql(u8, rest, "root")) return .root;
    if (std.mem.eql(u8, rest, "window")) return .window;
    var parts = std.mem.splitScalar(u8, rest, '_');
    const base = parts.first();
    var at: ?u32 = null;
    var steps: usize = 0;
    if (base.len == 16) {
        const id = parseHex(base) orelse return null;
        at = for (nodes, 0..) |n, i| {
            if (n.id != .none and @backingInt(n.id) == id) break @intCast(i);
        } else return null;
    } else if (!std.mem.eql(u8, base, "x")) return null;
    while (parts.next()) |part| {
        if (steps == max_steps) return null;
        steps += 1;
        at = nthChild(nodes, at, parseIndex(part) orelse return null) orelse return null;
    }
    const node = at orelse return null; // a bare `x`
    // One path per node: a node with an id isn't reached by indices.
    var buf: [max_path]u8 = undefined;
    const canonical = pathOf(.{ .node = node }, nodes, &buf) orelse return null;
    return if (std.mem.eql(u8, canonical, path)) .{ .node = node } else null;
}

/// The path of `obj`, in `buf`; null for an id-less node more than
/// `max_steps` steps below its nearest id.
fn pathOf(obj: Object, nodes: []const semantics.Node, buf: *[max_path]u8) ?[]const u8 {
    const i = switch (obj) {
        .root => return root_path,
        .window => return window_path,
        .node => |n| n,
    };
    var steps: [max_steps]u32 = undefined;
    var n: usize = 0;
    var at = i;
    const base: ?Id = while (nodes[at].id == .none) {
        if (n == max_steps) return null;
        steps[n] = rawIndex(nodes, at);
        n += 1;
        at = nodes[at].parent orelse break null;
    } else nodes[at].id;
    var w: std.Io.Writer = .fixed(buf);
    // Fits: `max_path` counts the prefix, 16 digits and the steps.
    w.writeAll(path_prefix) catch unreachable;
    if (base) |id| w.print("{x:0>16}", .{@backingInt(id)}) catch unreachable else w.writeByte('x') catch unreachable;
    while (n > 0) {
        n -= 1;
        w.print("_{d}", .{steps[n]}) catch unreachable;
    }
    return w.buffered();
}

/// Whether node `i` has a path (see `pathOf`).
fn exported(nodes: []const semantics.Node, i: u32) bool {
    var n: usize = 0;
    var at = i;
    while (nodes[at].id == .none) {
        n += 1;
        if (n > max_steps) return false;
        at = nodes[at].parent orelse return true;
    }
    return true;
}

/// Node `i`'s index among its parent's children (the roots, for a root),
/// counting all of them.
fn rawIndex(nodes: []const semantics.Node, i: u32) u32 {
    const p = nodes[i].parent;
    var count: u32 = 0;
    var j: u32 = if (p) |q| q + 1 else 0;
    while (j < i) : (j += 1) {
        if (builtin.is_test) test_scanned += 1;
        if (nodes[j].parent == p) count += 1;
    }
    return count;
}

/// The `n`th child of `parent` (of the roots, for null), counting all of
/// them.
fn nthChild(nodes: []const semantics.Node, parent: ?u32, n: u32) ?u32 {
    var it: Kids = .{ .nodes = nodes, .parent = parent, .at = if (parent) |p| p + 1 else 0, .all = true };
    var k: u32 = 0;
    while (it.nextNode()) |j| : (k += 1) {
        if (k == n) return j;
    }
    return null;
}

/// The children of an object, in order: the window for the application,
/// the roots for the window, a node's for a node. Only nodes with a path
/// unless `all`; then also the nodes with an id under a parent without a
/// path whose nearest ancestor with one is this node (what `parentOf`
/// says), so every node with a path is some object's child.
const Kids = struct {
    nodes: []const semantics.Node,
    /// The node whose children these are; null for the roots.
    parent: ?u32,
    at: usize,
    all: bool = false,
    /// The application's: just the window.
    window: bool = false,
    /// Children seen so far, all of them: the next one's index.
    raw: u32 = 0,
    /// The index among all the children of the last node given.
    last_raw: u32 = 0,

    fn of(obj: Object, nodes: []const semantics.Node) Kids {
        return switch (obj) {
            .root => .{ .nodes = &.{}, .parent = null, .at = 0, .window = true },
            .window => .{ .nodes = nodes, .parent = null, .at = 0 },
            .node => |i| .{ .nodes = nodes, .parent = i, .at = i + 1 },
        };
    }

    fn next(k: *Kids) ?Object {
        if (k.window) {
            k.window = false;
            return .window;
        }
        return .{ .node = k.nextNode() orelse return null };
    }

    fn nextNode(k: *Kids) ?u32 {
        while (k.at < k.nodes.len) {
            const j: u32 = @intCast(k.at);
            const n = k.nodes[j];
            // A node's children come right after it, deeper than it.
            if (k.parent) |p| if (n.depth <= k.nodes[p].depth) return null;
            k.at += 1;
            if (n.parent != k.parent) {
                if (!k.all and n.id != .none and adopted(k.nodes, j, k.parent)) return j;
                continue;
            }
            const raw = k.raw;
            k.raw += 1;
            if (k.all or exported(k.nodes, j)) {
                k.last_raw = raw;
                return j;
            }
        }
        return null;
    }
};

/// Whether node `i`, whose parent isn't `parent`, has `parent` (null:
/// the window) for its nearest ancestor with a path: its own parent has
/// none.
fn adopted(nodes: []const semantics.Node, i: u32, parent: ?u32) bool {
    var at = nodes[i].parent orelse return false;
    if (exported(nodes, at)) return false; // its parent is that one
    while (true) {
        at = nodes[at].parent orelse return parent == null;
        if (exported(nodes, at)) return parent == at;
    }
}

/// `obj`'s parent: the registry's desktop for the application, the
/// application for the window, the window for the roots; for a node
/// whose parent has no path, the nearest ancestor that has one.
fn parentOf(obj: Object, nodes: []const semantics.Node) ?Object {
    var i = switch (obj) {
        .root => return null,
        .window => return .root,
        .node => |n| n,
    };
    while (true) {
        i = nodes[i].parent orelse return .window;
        if (exported(nodes, i)) return .{ .node = i };
    }
}

fn parseHex(s: []const u8) ?u64 {
    for (s) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
    return std.fmt.parseInt(u64, s, 16) catch null;
}

fn parseIndex(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 10 or (s.len > 1 and s[0] == '0')) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// UTF-8 without nul bytes: what a D-Bus string may hold.
fn validText(s: []const u8) bool {
    return std.unicode.utf8ValidateSlice(s) and std.mem.findScalar(u8, s, 0) == null;
}

// Answering

/// What a call fails with, each a D-Bus error (`errorName`).
const Fail = error{
    /// Arguments other than the method's, or a value out of range.
    InvalidArgs,
    UnknownInterface,
    UnknownProperty,
    PropertyReadOnly,
    /// The reply would be over `max_reply` bytes.
    TooBig,
    /// Not a method we answer: `replyDefault` does (Peer, else UnknownMethod).
    Unhandled,
};

const CallError = Fail || wire.Error || wire.Writer.Error;

fn errorName(e: CallError) []const u8 {
    return switch (e) {
        error.InvalidArgs, error.Malformed => "org.freedesktop.DBus.Error.InvalidArgs",
        error.UnknownInterface => "org.freedesktop.DBus.Error.UnknownInterface",
        error.UnknownProperty => "org.freedesktop.DBus.Error.UnknownProperty",
        error.PropertyReadOnly => "org.freedesktop.DBus.Error.PropertyReadOnly",
        error.TooBig => "org.freedesktop.DBus.Error.LimitsExceeded",
        error.OutOfMemory => "org.freedesktop.DBus.Error.NoMemory",
        error.Invalid, error.Unhandled => "org.freedesktop.DBus.Error.Failed",
    };
}

/// Answers one message: a method call on one of our objects. Of the
/// rest, what the registry says about listeners is kept.
fn answer(b: *Bridge, m: wire.Message, view: View) Connection.Error!void {
    if (m.header.kind != .method_call) return b.hearListeners(m);
    const f = m.header.fields;
    const iface = f.interface orelse "";
    if (std.mem.eql(u8, iface, "org.freedesktop.DBus.Peer")) return b.conn.replyDefault(m);
    const path = f.path.?; // decode checks a call has one
    // An empty cache, so clients fill theirs by walking the tree rather
    // than warn that there is none.
    if (eql(path, cache_path) and eql(iface, "org.a11y.atspi.Cache") and eql(f.member.?, "GetItems") and f.signature.len == 0) {
        b.body.clearRetainingCapacity();
        var w: wire.Writer = .init(b.gpa, &b.body);
        try w.endArray(try w.beginArray('('));
        return b.conn.reply(m, .{ .signature = "a((so)(so)(so)iiassusau)", .bytes = b.body.items });
    }
    const obj = resolve(path, view.nodes) orelse {
        var text: [max_path + 64]u8 = undefined;
        const message = std.fmt.bufPrint(&text, "Object does not exist at path “{s}”", .{path}) catch "Object does not exist";
        return b.conn.replyError(m, "org.freedesktop.DBus.Error.UnknownMethod", message);
    };
    b.body.clearRetainingCapacity();
    var c: Call = .{ .b = b, .view = view, .obj = obj, .args = m.reader(), .sig = f.signature, .w = .init(b.gpa, &b.body) };
    const out = c.dispatch(iface, f.member.?) catch |e| switch (e) { // decode checks a call has a member
        error.Unhandled => return b.conn.replyDefault(m),
        error.OutOfMemory => return error.OutOfMemory,
        else => return b.conn.replyError(m, errorName(e), c.why),
    };
    if (b.body.items.len > max_reply) return b.conn.replyError(m, "org.freedesktop.DBus.Error.LimitsExceeded", "The reply is too big");
    try b.conn.reply(m, .{ .signature = out, .bytes = b.body.items });
}

/// One call being answered: its object, its arguments, the reply's body.
const Call = struct {
    b: *Bridge,
    view: View,
    obj: Object,
    args: wire.Reader,
    sig: []const u8,
    w: wire.Writer,
    /// The error's message, for people.
    why: []const u8 = "",

    /// Writes the reply's body; returns its signature.
    fn dispatch(c: *Call, iface: []const u8, member: []const u8) CallError![]const u8 {
        const any = iface.len == 0;
        if (any or eql(iface, accessible_iface)) if (try c.accessible(member)) |out| return out;
        if (c.obj == .root and (any or eql(iface, application_iface))) if (try c.application(member)) |out| return out;
        if (c.obj != .root and (any or eql(iface, component_iface))) if (try c.component(member)) |out| return out;
        if (any or eql(iface, properties_iface)) if (try c.properties(member)) |out| return out;
        if ((any or eql(iface, introspectable_iface)) and eql(member, "Introspect")) {
            try c.expect("");
            try c.w.string(if (c.obj == .root) introspect_root else introspect_node);
            return "s";
        }
        return error.Unhandled;
    }

    fn accessible(c: *Call, member: []const u8) CallError!?[]const u8 {
        const nodes = c.view.nodes;
        if (eql(member, "GetChildAtIndex")) {
            try c.expect("i");
            const index = try c.args.int32();
            var kids: Kids = .of(c.obj, nodes);
            var k: i32 = 0;
            while (kids.next()) |kid| : (k += 1) {
                if (k == index) {
                    try c.ref(kid);
                    return "(so)";
                }
            }
            c.why = "No child with that index";
            return error.InvalidArgs;
        }
        if (eql(member, "GetChildren")) {
            try c.expect("");
            const a = try c.w.beginArray('(');
            // Each id-less child's path is ours and its index, counted
            // as the children go by: linear in them, not quadratic.
            var buf: [max_path]u8 = undefined;
            const base: []const u8 = switch (c.obj) {
                .root => "",
                .window => path_prefix ++ "x",
                .node => pathOf(c.obj, nodes, &buf).?, // it resolved
            };
            var kids: Kids = .of(c.obj, nodes);
            while (kids.next()) |kid| {
                try c.refAt(kid, base, kids.last_raw);
                if (c.w.out.items.len > max_reply) return c.tooBig(); // no use writing the rest
            }
            try c.w.endArray(a);
            return "a(so)";
        }
        if (eql(member, "GetIndexInParent")) {
            try c.expect("");
            try c.w.int32(c.indexInParent());
            return "i";
        }
        if (eql(member, "GetRelationSet")) {
            try c.expect("");
            try c.w.endArray(try c.w.beginArray('('));
            return "a(ua(so))";
        }
        if (eql(member, "GetRole")) {
            try c.expect("");
            try c.w.uint32(@backingInt(c.role()));
            return "u";
        }
        if (eql(member, "GetRoleName") or eql(member, "GetLocalizedRoleName")) {
            try c.expect("");
            try c.w.string(c.role().name());
            return "s";
        }
        if (eql(member, "GetState")) {
            try c.expect("");
            const a = try c.w.beginArray('u');
            for (c.states().words) |word| try c.w.uint32(word);
            try c.w.endArray(a);
            return "au";
        }
        if (eql(member, "GetAttributes")) {
            try c.expect("");
            const a = try c.w.beginArray('{');
            try c.w.structure();
            try c.w.string("toolkit");
            try c.w.string("zui");
            try c.w.endArray(a);
            return "a{ss}";
        }
        if (eql(member, "GetApplication")) {
            try c.expect("");
            try c.ref(.root);
            return "(so)";
        }
        if (eql(member, "GetInterfaces")) {
            try c.expect("");
            const a = try c.w.beginArray('s');
            try c.w.string(accessible_iface);
            try c.w.string(if (c.obj == .root) application_iface else component_iface);
            try c.w.endArray(a);
            return "as";
        }
        return null;
    }

    fn application(c: *Call, member: []const u8) CallError!?[]const u8 {
        if (eql(member, "GetLocale")) {
            try c.expect("u");
            // LC_MESSAGES, LC_COLLATE, LC_CTYPE, LC_MONETARY, LC_NUMERIC,
            // LC_TIME: one locale for all.
            if (try c.args.uint32() > 5) {
                c.why = "Not a known locale facet";
                return error.InvalidArgs;
            }
            try c.w.string(c.b.locale());
            return "s";
        }
        return null;
    }

    fn component(c: *Call, member: []const u8) CallError!?[]const u8 {
        if (eql(member, "Contains")) {
            try c.expect("iiu");
            const p = try c.point();
            try c.w.boolean(c.extents(c.obj).contains(p[0], p[1]));
            return "b";
        }
        if (eql(member, "GetAccessibleAtPoint")) {
            try c.expect("iiu");
            const p = try c.point();
            if (c.atPoint(p[0], p[1])) |hit| try c.ref(hit) else {
                try c.w.structure();
                try c.w.string("");
                try c.w.objectPath(null_path);
            }
            return "(so)";
        }
        if (eql(member, "GetExtents")) {
            try c.expect("u");
            const o = try c.origin(try c.args.uint32());
            const e = c.extents(c.obj);
            try c.w.structure();
            for ([_]i32{ e.x -| o[0], e.y -| o[1], e.w, e.h }) |v| try c.w.int32(v);
            return "(iiii)";
        }
        if (eql(member, "GetPosition")) {
            try c.expect("u");
            const o = try c.origin(try c.args.uint32());
            const e = c.extents(c.obj);
            try c.w.int32(e.x -| o[0]);
            try c.w.int32(e.y -| o[1]);
            return "ii";
        }
        if (eql(member, "GetSize")) {
            try c.expect("");
            const e = c.extents(c.obj);
            try c.w.int32(e.w);
            try c.w.int32(e.h);
            return "ii";
        }
        if (eql(member, "GetLayer")) {
            try c.expect("");
            try c.w.uint32(if (c.obj == .window) 7 else 3); // ATSPI_LAYER_WINDOW, _WIDGET
            return "u";
        }
        if (eql(member, "GetMDIZOrder")) {
            try c.expect("");
            try c.w.int16(0);
            return "n";
        }
        if (eql(member, "GrabFocus")) {
            try c.expect("");
            // ponytail: focus isn't given from outside yet; comes with the
            // Action interface.
            try c.w.boolean(false);
            return "b";
        }
        if (eql(member, "GetAlpha")) {
            try c.expect("");
            try c.w.double(1);
            return "d";
        }
        return null;
    }

    fn properties(c: *Call, member: []const u8) CallError!?[]const u8 {
        if (eql(member, "Get")) {
            try c.expect("ss");
            const iface = try c.interfaceArg();
            const name = try c.args.string();
            if (!try c.property(iface, name)) return c.unknownProperty();
            return "v";
        }
        if (eql(member, "GetAll")) {
            try c.expect("s");
            const iface = try c.interfaceArg();
            const a = try c.w.beginArray('{');
            const names: []const []const u8 = switch (iface) {
                .accessible => &.{ "Name", "Description", "Parent", "ChildCount", "Locale", "AccessibleId", "HelpText" },
                .application => &.{ "ToolkitName", "Version", "AtspiVersion", "Id" },
                .component => &.{},
            };
            for (names) |name| {
                try c.w.structure();
                try c.w.string(name);
                _ = try c.property(iface, name);
            }
            try c.w.endArray(a);
            return "a{sv}";
        }
        if (eql(member, "Set")) {
            try c.expect("ssv");
            const iface = try c.interfaceArg();
            const name = try c.args.string();
            var value = try c.args.variant();
            if (iface == .application and eql(name, "Id")) {
                if (value.peek() != 'i') {
                    c.why = "Id is an int32";
                    return error.InvalidArgs;
                }
                c.b.app_id = try value.int32();
                return "";
            }
            // Known but read-only, or unknown: Get says which.
            if (!try c.property(iface, name)) return c.unknownProperty();
            c.why = "The property is read-only";
            return error.PropertyReadOnly;
        }
        return null;
    }

    const Iface = enum { accessible, application, component };

    /// The interface named by the next argument, if `obj` has it.
    fn interfaceArg(c: *Call) CallError!Iface {
        const name = try c.args.string();
        if (eql(name, accessible_iface)) return .accessible;
        if (c.obj == .root and eql(name, application_iface)) return .application;
        if (c.obj != .root and eql(name, component_iface)) return .component;
        c.why = "The object has no such interface";
        return error.UnknownInterface;
    }

    fn tooBig(c: *Call) CallError {
        c.why = "The reply is too big";
        return error.TooBig;
    }

    fn unknownProperty(c: *Call) CallError {
        c.why = "No such property";
        return error.UnknownProperty;
    }

    /// Writes property `name` of `iface` as a variant; false if there's
    /// no such property (nothing written).
    fn property(c: *Call, iface: Iface, name: []const u8) CallError!bool {
        return switch (iface) {
            .accessible => c.accessibleProperty(name),
            .application => c.applicationProperty(name),
            .component => false,
        };
    }

    fn accessibleProperty(c: *Call, name: []const u8) CallError!bool {
        const nodes = c.view.nodes;
        var node: ?semantics.Node = null;
        if (c.obj == .node) node = nodes[c.obj.node];
        if (eql(name, "Name")) {
            try c.w.variant("s");
            try c.text(if (node) |n| n.label else if (c.obj == .root) c.b.app_name else c.view.title);
        } else if (eql(name, "Description")) {
            try c.w.variant("s");
            try c.text(if (node) |n| n.description else "");
        } else if (eql(name, "Parent")) {
            try c.w.variant("(so)");
            if (parentOf(c.obj, nodes)) |p| {
                try c.ref(p);
            } else {
                try c.w.structure();
                try c.w.string(c.b.parent_name);
                try c.w.objectPath(c.b.parent_path);
            }
        } else if (eql(name, "ChildCount")) {
            try c.w.variant("i");
            var kids: Kids = .of(c.obj, nodes);
            var count: i32 = 0;
            while (kids.next()) |_| count +|= 1;
            try c.w.int32(count);
        } else if (eql(name, "Locale")) {
            try c.w.variant("s");
            try c.w.string(c.b.locale());
        } else if (eql(name, "AccessibleId")) {
            try c.w.variant("s");
            var hex: [16]u8 = @splat('0');
            var id: []const u8 = "";
            if (node) |n| if (n.id != .none) {
                id = std.fmt.bufPrint(&hex, "{x:0>16}", .{@backingInt(n.id)}) catch &hex; // 16 digits fit
            };
            try c.w.string(id);
        } else if (eql(name, "HelpText")) {
            try c.w.variant("s");
            try c.w.string("");
        } else return false;
        return true;
    }

    fn applicationProperty(c: *Call, name: []const u8) CallError!bool {
        if (eql(name, "Id")) {
            try c.w.variant("i");
            try c.w.int32(c.b.app_id);
            return true;
        }
        const value = if (eql(name, "ToolkitName"))
            "zui"
        else if (eql(name, "Version"))
            build_options.version
        else if (eql(name, "AtspiVersion"))
            "2.1"
        else
            return false;
        try c.w.variant("s");
        try c.w.string(value);
        return true;
    }

    /// Fails unless the call's arguments are of signature `want`.
    fn expect(c: *Call, comptime want: []const u8) CallError!void {
        if (eql(c.sig, want)) return;
        c.why = "Wrong arguments: expected (" ++ want ++ ")";
        return error.InvalidArgs;
    }

    /// Writes `obj`'s reference: our bus name and its path.
    fn ref(c: *Call, obj: Object) CallError!void {
        if (builtin.is_test) test_refs += 1;
        var buf: [max_path]u8 = undefined;
        try c.w.structure();
        try c.w.string(c.b.conn.uniqueName());
        // Every object a reference is written for has a path: `Kids`
        // and `parentOf` give only those.
        try c.w.objectPath(pathOf(obj, c.view.nodes, &buf).?);
    }

    /// Writes the reference of `kid`, a child of the object whose path is
    /// `base`, at index `raw` among all its children: what `ref` writes,
    /// without walking up for the path.
    fn refAt(c: *Call, kid: Object, base: []const u8, raw: u32) CallError!void {
        const i = switch (kid) {
            .node => |i| i,
            else => return c.ref(kid),
        };
        if (c.view.nodes[i].id != .none) return c.ref(kid);
        if (builtin.is_test) test_refs += 1;
        var buf: [max_path]u8 = undefined;
        // Fits: an exported id-less node's path has at most `max_steps`
        // steps, and this is that path (`pathOf`).
        const path = std.fmt.bufPrint(&buf, "{s}_{d}", .{ base, raw }) catch unreachable;
        try c.w.structure();
        try c.w.string(c.b.conn.uniqueName());
        try c.w.objectPath(path);
    }

    /// Writes `s` as a string, bytes that aren't UTF-8 (or are nul) as
    /// U+FFFD: labels are the app's text, anything.
    fn text(c: *Call, s: []const u8) CallError!void {
        try c.w.string(try c.b.validated(s));
    }

    fn role(c: *const Call) roles.Role {
        return switch (c.obj) {
            .root => .application,
            .window => .frame,
            .node => |i| roles.of(c.view.nodes[i].role),
        };
    }

    fn states(c: *const Call) roles.States {
        switch (c.obj) {
            .root => return .{}, // as GTK: none
            .window => {
                var set: roles.States = .{};
                for ([_]roles.State{ .enabled, .sensitive, .visible, .showing, .resizable }) |s| set.add(s);
                if (c.view.active) set.add(.active);
                return set;
            },
            .node => |i| {
                const n = c.view.nodes[i];
                return roles.statesOf(n.role, n.state, n.bounds.w, n.bounds.h);
            },
        }
    }

    fn indexInParent(c: *const Call) i32 {
        const parent = parentOf(c.obj, c.view.nodes) orelse return -1;
        var kids: Kids = .of(parent, c.view.nodes);
        var k: i32 = 0;
        while (kids.next()) |kid| : (k += 1) {
            if (std.meta.eql(kid, c.obj)) return k;
        }
        return -1;
    }

    /// `obj`'s extents in logical pixels, relative to the window.
    fn extents(c: *const Call, obj: Object) Box {
        return switch (obj) {
            .root, .window => .{ .x = 0, .y = 0, .w = c.logical(@floatFromInt(c.view.width)), .h = c.logical(@floatFromInt(c.view.height)) },
            .node => |i| blk: {
                const r = c.view.nodes[i].bounds;
                break :blk .{ .x = c.logical(r.x), .y = c.logical(r.y), .w = c.logical(r.w), .h = c.logical(r.h) };
            },
        };
    }

    fn logical(c: *const Call, px: f32) i32 {
        const scale = if (std.math.isFinite(c.view.scale) and c.view.scale > 0) c.view.scale else 1;
        const v = px / scale;
        if (!std.math.isFinite(v)) return 0;
        const limit: f32 = 2147483520; // the largest f32 below 2^31
        return @intFromFloat(std.math.clamp(@round(v), -limit, limit));
    }

    /// Where coordinates of `coord_type` start, relative to the window:
    /// the window for screen (0) and window (1) coordinates, the parent
    /// for parent (2) ones.
    fn origin(c: *Call, coord_type: u32) CallError![2]i32 {
        switch (coord_type) {
            0, 1 => return .{ 0, 0 },
            2 => {
                const p = parentOf(c.obj, c.view.nodes) orelse return .{ 0, 0 };
                const e = c.extents(p);
                return .{ e.x, e.y };
            },
            else => {
                c.why = "Not a known coordinate type";
                return error.InvalidArgs;
            },
        }
    }

    /// Reads (x, y, coord_type) and gives the point relative to the window.
    fn point(c: *Call) CallError![2]i32 {
        const x = try c.args.int32();
        const y = try c.args.int32();
        const o = try c.origin(try c.args.uint32());
        return .{ x +| o[0], y +| o[1] };
    }

    /// The deepest, topmost node under `obj` at (x, y) in window
    /// coordinates: of the highest layer, then the last in build order,
    /// which draws over the ones before it in its layer.
    fn atPoint(c: *const Call, x: i32, y: i32) ?Object {
        const nodes = c.view.nodes;
        var start: usize = 0;
        var depth: ?u16 = null;
        switch (c.obj) {
            .root => return .window,
            .window => {},
            .node => |i| {
                start = i + 1;
                depth = nodes[i].depth;
            },
        }
        var hit: ?Object = null;
        var top: u32 = 0;
        for (nodes[start..], start..) |n, j| {
            if (depth) |d| if (n.depth <= d) break;
            const obj: Object = .{ .node = @intCast(j) };
            if (n.layer >= top and !n.state.clipped and exported(nodes, @intCast(j)) and c.extents(obj).contains(x, y)) {
                hit = obj;
                top = n.layer;
            }
        }
        return hit;
    }
};

const Box = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    fn contains(b: Box, x: i32, y: i32) bool {
        return x >= b.x and y >= b.y and x < b.x +| b.w and y < b.y +| b.h;
    }
};

/// `s`, or a copy in `scratch` with the bytes that aren't UTF-8 (or are
/// nul) as U+FFFD: labels are the app's text, anything.
fn validated(b: *Bridge, s: []const u8) error{OutOfMemory}![]const u8 {
    if (validText(s)) return s;
    const out = &b.scratch;
    out.clearRetainingCapacity();
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (len > 0 and s[i] != 0 and i + len <= s.len) {
            if (std.unicode.utf8Decode(s[i..][0..len])) |_| {
                try out.appendSlice(b.gpa, s[i..][0..len]);
                i += len;
                continue;
            } else |_| {}
        }
        try out.appendSlice(b.gpa, "\u{FFFD}");
        i += 1;
    }
    return out.items;
}

fn locale(b: *const Bridge) []const u8 {
    return b.locale_buf[0..b.locale_len];
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const introspect_head =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
    \\ "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\  <interface name="org.a11y.atspi.Accessible"/>
    \\
;
const introspect_tail =
    \\  <interface name="org.freedesktop.DBus.Properties"/>
    \\  <interface name="org.freedesktop.DBus.Introspectable"/>
    \\  <interface name="org.freedesktop.DBus.Peer"/>
    \\</node>
    \\
;
const introspect_root = introspect_head ++ "  <interface name=\"org.a11y.atspi.Application\"/>\n" ++ introspect_tail;
const introspect_node = introspect_head ++ "  <interface name=\"org.a11y.atspi.Component\"/>\n" ++ introspect_tail;

const testing = std.testing;
/// Nodes `rawIndex` looked at: the work a call costs, in tests.
var test_scanned: usize = 0;
/// References written, in tests.
var test_refs: usize = 0;
const test_bus = @import("../dbus/test_bus.zig");
const Received = Connection.Received;
const Rect = @import("../../render/DrawList.zig").Rect;

/// A bridge embedded through a fake bus on a socket pair, and the bus's
/// end, which plays the AT-SPI client: it calls the bridge, the test
/// polls the bridge, the bus reads the reply. One thread, in order.
const Harness = struct {
    bridge: Bridge,
    bus: Connection,

    fn init() !Harness {
        return initWith(1);
    }

    /// A harness whose registry says `listeners` are listening; null:
    /// it answers with an error, so the count is unknown.
    fn initWith(listeners: ?usize) !Harness {
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
        var registry: Registry = .{ .fd = sp[1] };
        const thread = try std.Thread.spawn(.{}, Registry.run, .{&registry});
        const bridge = blk: {
            const conn = Connection.fromFd(testing.allocator, sp[0], 2000) catch |e| break :blk e;
            break :blk embed(testing.allocator, conn, "zui test", "en_US.UTF-8");
        };
        thread.join();
        var b = try bridge;
        errdefer b.deinit();
        var bus = registry.bus orelse return error.TestNoBus;
        errdefer bus.deinit();
        try testing.expect(registry.embed_ok);
        var h: Harness = .{ .bridge = b, .bus = bus };
        var match = try nextWithin(&h.bus, 2000);
        defer match.deinit(testing.allocator);
        const mf = match.message.header.fields;
        try testing.expectEqualStrings("AddMatch", mf.member.?);
        try testing.expect(match.message.header.flags.no_reply_expected);
        var rule = match.message.reader();
        try testing.expectEqualStrings("type='signal',sender='org.a11y.atspi.Registry',interface='org.a11y.atspi.Registry',path='/org/a11y/atspi/registry'", try rule.string());
        try h.answerListeners(listeners);
        try testing.expectEqual(@as(?u32, if (listeners) |n| @intCast(n) else null), h.bridge.listeners);
        return h;
    }

    /// Takes the bridge's next `GetRegisteredEvents` call (the bridge
    /// asks once embedded and after each listener signal) and answers it
    /// with `n` listeners, or an error for null; the bridge reads it.
    fn answerListeners(h: *Harness, n: ?usize) !void {
        var get = try h.listenersCall();
        defer get.deinit(testing.allocator);
        try h.replyListeners(get.message, n);
    }

    /// The bridge's next call: `GetRegisteredEvents`, checked.
    fn listenersCall(h: *Harness) !Received {
        var get = try nextWithin(&h.bus, 2000);
        errdefer get.deinit(testing.allocator);
        const gf = get.message.header.fields;
        try testing.expectEqualStrings("GetRegisteredEvents", gf.member.?);
        try testing.expectEqualStrings(registry_path, gf.path.?);
        return get;
    }

    /// Answers `get` with `n` listeners (an error for null).
    fn replyListeners(h: *Harness, get: wire.Message, n: ?usize) !void {
        const count = n orelse {
            try h.bus.replyError(get, "org.freedesktop.DBus.Error.Failed", "no registry");
            return h.settle(.{});
        };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &out);
        const a = try w.beginArray('(');
        for (0..count) |_| {
            try w.structure();
            try w.string(":1.7");
            try w.string("object:state-changed:");
        }
        try w.endArray(a);
        try h.bus.reply(get, .{ .signature = "a(ss)", .bytes = out.items });
        try h.settle(.{});
    }

    /// Polls the bridge until what the bus sent it is read.
    fn settle(h: *Harness, view: View) !void {
        _ = try h.bridge.poll(view);
        while (try readable(h.bridge.conn.fd, 20)) _ = try h.bridge.poll(view);
    }

    /// The signals the bridge sent since the last call, one per line:
    /// path (less the prefix), interface (less `org.a11y.atspi.Event.`)
    /// and member, detail, detail1, any_data (a string quoted, a
    /// reference as `@path`). Checks each is `(siiva{sv})` with no
    /// properties and detail2 0. Caller frees.
    fn signals(h: *Harness) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        while (true) {
            while (try h.bus.next()) |m| {
                var r = m;
                defer r.deinit(testing.allocator);
                const f = r.message.header.fields;
                try testing.expectEqual(.signal, r.message.header.kind);
                try testing.expectEqualStrings("siiva{sv}", f.signature);
                const iface = f.interface.?;
                try testing.expect(std.mem.startsWith(u8, iface, "org.a11y.atspi.Event."));
                const path = f.path.?;
                try testing.expect(std.mem.startsWith(u8, path, path_prefix));
                var body = r.message.reader();
                const detail = try body.string();
                const d1 = try body.int32();
                try testing.expectEqual(0, try body.int32());
                try out.writer.print("{s} {s}.{s} {s} {d} ", .{ path[path_prefix.len..], iface["org.a11y.atspi.Event.".len..], f.member.?, detail, d1 });
                var v = try body.variant();
                if (v.peek() == 's') {
                    try out.writer.print("\"{s}\"", .{try v.string()});
                } else {
                    const child = try refOf(&v);
                    try out.writer.print("@{s}", .{child[path_prefix.len..]});
                }
                var props = try body.array();
                try testing.expectEqual(null, props.peek());
                try out.writer.writeByte('\n');
            }
            if (!try readable(h.bus.fd, 20)) break;
            try h.bus.receive();
        }
        return out.toOwnedSlice();
    }

    /// Shows `view` as a frame and checks the signals it sent.
    fn expectFrame(h: *Harness, view: View, want: []const u8) !void {
        while (try h.bridge.frame(view)) _ = try h.bridge.poll(view);
        const got = try h.signals();
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    fn deinit(h: *Harness) void {
        h.bridge.deinit();
        h.bus.deinit();
    }

    /// Calls `member` on the object at `path` with `args` (values of
    /// signature `sig`: i32, u32 or strings), lets the bridge poll `view`
    /// and returns the reply. Caller `deinit`s it.
    fn ask(h: *Harness, view: View, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, args: anytype) !Received {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &out);
        inline for (args) |v| switch (@TypeOf(v)) {
            i32 => try w.int32(v),
            u32 => try w.uint32(v),
            else => try w.string(v),
        };
        const interface: ?[]const u8 = if (iface.len == 0) null else iface;
        const serial = try h.bus.call(.{ .path = path, .interface = interface, .member = member }, .{ .signature = sig, .bytes = out.items });
        _ = try h.bridge.poll(view);
        return replyTo(&h.bus, serial);
    }

    /// A call expected to succeed; its reply's reader.
    fn ok(h: *Harness, view: View, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, args: anytype) !Answer {
        const r = try h.ask(view, path, iface, member, sig, args);
        errdefer {
            var m = r;
            m.deinit(testing.allocator);
        }
        if (r.message.header.kind != .method_return) {
            std.debug.print("{s}.{s} on {s}: {s}\n", .{ iface, member, path, r.message.header.fields.error_name orelse "?" });
            return error.TestUnexpectedError;
        }
        return .{ .r = r, .reader = r.message.reader() };
    }

    /// A call expected to fail; its error name, checked against `want`.
    fn fails(h: *Harness, view: View, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, args: anytype, want: []const u8) !void {
        var r = try h.ask(view, path, iface, member, sig, args);
        defer r.deinit(testing.allocator);
        try testing.expectEqual(.@"error", r.message.header.kind);
        try testing.expectEqualStrings(want, r.message.header.fields.error_name.?);
    }
};

const Answer = struct {
    r: Received,
    reader: wire.Reader,

    fn deinit(a: *Answer) void {
        a.r.deinit(testing.allocator);
    }

    /// Reads a reference `(so)` and gives its path, checking the name is
    /// the bridge's.
    fn ref(a: *Answer) ![]const u8 {
        return refOf(&a.reader);
    }
};

fn refOf(r: *wire.Reader) ![]const u8 {
    var s = try r.structure();
    try testing.expectEqualStrings(":1.42", try s.string());
    return s.objectPath();
}

/// The fake registry's side of opening: the bus's handshake, then the
/// Embed call checked and answered.
const Registry = struct {
    fd: linux.fd_t,
    bus: ?Connection = null,
    embed_ok: bool = false,

    fn run(reg: *Registry) void {
        var bus = test_bus.serve(testing.allocator, reg.fd, true) catch return;
        reg.embedOne(&bus) catch {
            bus.deinit();
            return;
        };
        reg.bus = bus;
    }

    fn embedOne(reg: *Registry, bus: *Connection) !void {
        var m = try test_bus.waitMessage(bus);
        defer m.deinit(testing.allocator);
        reg.embed_ok = checkEmbed(m.message);
        try replyEmbed(bus, m.message);
    }
};

/// Whether `m` is the Embed call a bridge makes: to the registry's root,
/// with our root as `(so)`.
fn checkEmbed(m: wire.Message) bool {
    const f = m.header.fields;
    if (!eql(f.destination orelse "", "org.a11y.atspi.Registry") or !eql(f.path.?, root_path)) return false;
    if (!eql(f.interface orelse "", "org.a11y.atspi.Socket") or !eql(f.member.?, "Embed") or !eql(f.signature, "(so)")) return false;
    var r = m.reader();
    var s = r.structure() catch return false;
    const name = s.string() catch return false;
    const path = s.objectPath() catch return false;
    return eql(name, ":1.42") and eql(path, root_path);
}

fn replyEmbed(bus: *Connection, m: wire.Message) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &out);
    try w.structure();
    try w.string("org.a11y.atspi.Registry");
    try w.objectPath(root_path);
    try bus.reply(m, .{ .signature = "(so)", .bytes = out.items });
}

/// The next message on a blocking connection, within `ms`.
fn nextWithin(c: *Connection, ms: i64) !Received {
    const deadline = nowMs() + ms;
    while (true) {
        if (try c.next()) |m| return m;
        if (!try readable(c.fd, @intCast(@max(0, deadline - nowMs())))) return error.TestTimeout;
        try c.receive();
    }
}

/// The reply to call `serial` on a blocking connection, within 2 s.
fn replyTo(c: *Connection, serial: u32) !Received {
    const deadline = nowMs() + 2000;
    while (true) {
        while (try c.next()) |m| {
            var r = m;
            if (r.message.header.fields.reply_serial == serial) return r;
            r.deinit(testing.allocator);
        }
        if (!try readable(c.fd, @intCast(@max(0, deadline - nowMs())))) return error.TestTimeout;
        try c.receive();
    }
}

fn readable(fd_: linux.fd_t, timeout_ms: i32) !bool {
    var fds = [_]linux.pollfd{.{ .fd = fd_, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&fds, 1, timeout_ms);
    if (linux.errno(rc) != .SUCCESS) return error.TestPoll;
    return rc > 0;
}

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn wordsOf(states: []const roles.State) [2]u32 {
    var set: roles.States = .{};
    for (states) |s| set.add(s);
    return set.words;
}

/// A small tree, in pixels at scale 2:
///
///     0 group  id a  "toolbar"
///     1   button id b "OK" [focused]
///     2   label  -    "hint"           a_1
///     3     image -                    a_1_0
///     4 text_input id c "Name" [invalid]
///     5 label -  "\xffbad"             x_2
const test_nodes = [_]semantics.Node{
    .{ .id = @fromBackingInt(@intCast(0xa)), .role = .group, .label = "toolbar", .value = "", .state = .{}, .bounds = rect(0, 0, 200, 100), .parent = null, .depth = 0 },
    .{ .id = @fromBackingInt(@intCast(0xb)), .role = .button, .label = "OK", .value = "", .description = "Saves it", .state = .{ .focused = true }, .bounds = rect(10, 10, 40, 20), .parent = 0, .depth = 1 },
    .{ .id = .none, .role = .label, .label = "hint", .value = "", .state = .{}, .bounds = rect(60, 10, 40, 20), .parent = 0, .depth = 1 },
    .{ .id = .none, .role = .image, .label = "", .value = "", .state = .{}, .bounds = rect(60, 10, 10, 10), .parent = 2, .depth = 2 },
    .{ .id = @fromBackingInt(@intCast(0xc)), .role = .text_input, .label = "Name", .value = "Zoë", .state = .{ .invalid = true }, .bounds = rect(0, 100, 200, 40), .parent = null, .depth = 0 },
    .{ .id = .none, .role = .label, .label = "\xffbad\x00", .value = "", .state = .{}, .bounds = rect(0, 140, 50, 20), .parent = null, .depth = 0 },
};
const test_view: View = .{ .nodes = &test_nodes, .title = "Test", .width = 400, .height = 320, .scale = 2, .active = true };

const p_a = path_prefix ++ "000000000000000a";
const p_b = path_prefix ++ "000000000000000b";
const p_c = path_prefix ++ "000000000000000c";
const p_hint = p_a ++ "_1";
const p_image = p_a ++ "_1_0";
const p_bad = path_prefix ++ "x_2";

fn expectChildren(h: *Harness, path: []const u8, want: []const []const u8) !void {
    var a = try h.ok(test_view, path, accessible_iface, "GetChildren", "", .{});
    defer a.deinit();
    var list = try a.reader.array();
    for (want) |p| try testing.expectEqualStrings(p, try refOf(&list));
    try testing.expectEqual(null, list.peek());
    var count = try h.ok(test_view, path, properties_iface, "Get", "ss", .{ accessible_iface, "ChildCount" });
    defer count.deinit();
    var v = try count.reader.variant();
    try testing.expectEqual(@as(i32, @intCast(want.len)), try v.int32());
}

fn expectParent(h: *Harness, path: []const u8, want: []const u8, index: i32) !void {
    var a = try h.ok(test_view, path, properties_iface, "Get", "ss", .{ accessible_iface, "Parent" });
    defer a.deinit();
    var v = try a.reader.variant();
    try testing.expectEqualStrings(want, try refOf(&v));
    var i = try h.ok(test_view, path, accessible_iface, "GetIndexInParent", "", .{});
    defer i.deinit();
    try testing.expectEqual(index, try i.reader.int32());
}

test "the tree's paths: ids are stable names, id-less nodes hang off their nearest id" {
    var buf: [max_path]u8 = undefined;
    const want = [_][]const u8{ p_a, p_b, p_hint, p_image, p_c, p_bad };
    for (want, 0..) |p, i| {
        try testing.expectEqualStrings(p, pathOf(.{ .node = @intCast(i) }, &test_nodes, &buf).?);
        try testing.expectEqual(Object{ .node = @intCast(i) }, resolve(p, &test_nodes).?);
    }
    try testing.expectEqual(Object.root, resolve(root_path, &test_nodes).?);
    try testing.expectEqual(Object.window, resolve(window_path, &test_nodes).?);
    // Gone, malformed, or a second name for a node with an id.
    for ([_][]const u8{
        path_prefix ++ "00000000000000ff", path_prefix ++ "000000000000000A", p_a ++ "_9",
        p_a ++ "_0",                       p_a ++ "_01",                      p_a ++ "_",
        path_prefix ++ "x",                path_prefix ++ "x_0",              path_prefix ++ "0000000000000000",
        "/org/a11y/atspi/null",            path_prefix ++ "y_1",              p_a ++ "_1_0_0",
    }) |p| try testing.expectEqual(null, resolve(p, &test_nodes));

    // Deeper than `max_steps` below an id: no path, not a child.
    var deep: [max_steps + 2]semantics.Node = undefined;
    for (&deep, 0..) |*n, i| n.* = .{
        .id = if (i == 0) @fromBackingInt(@intCast(1)) else .none,
        .role = .group,
        .label = "",
        .value = "",
        .state = .{},
        .bounds = rect(0, 0, 1, 1),
        .parent = if (i == 0) null else @intCast(i - 1),
        .depth = @intCast(i),
    };
    try testing.expect(pathOf(.{ .node = max_steps }, &deep, &buf) != null);
    try testing.expectEqual(null, pathOf(.{ .node = max_steps + 1 }, &deep, &buf));
    var kids: Kids = .of(.{ .node = max_steps }, &deep);
    try testing.expectEqual(null, kids.next());
}

test "open embeds the application with the registry and keeps the parent it gives" {
    var h = try Harness.init();
    defer h.deinit();
    try testing.expectEqualStrings("org.a11y.atspi.Registry", h.bridge.parent_name);
    try testing.expectEqualStrings(root_path, h.bridge.parent_path);
    // The application's parent is the desktop the registry gave.
    var a = try h.ok(test_view, root_path, properties_iface, "Get", "ss", .{ accessible_iface, "Parent" });
    defer a.deinit();
    var v = try a.reader.variant();
    var parent = try v.structure();
    try testing.expectEqualStrings("org.a11y.atspi.Registry", try parent.string());
    try testing.expectEqualStrings(root_path, try parent.objectPath());
    var i = try h.ok(test_view, root_path, accessible_iface, "GetIndexInParent", "", .{});
    defer i.deinit();
    try testing.expectEqual(-1, try i.reader.int32());
}

/// Plays the session bus: answers GetAddress with `a11y_address`.
const Session = struct {
    listener: linux.fd_t,
    a11y_address: []const u8,
    ok: bool = false,

    fn run(s: *Session) void {
        s.serve() catch {};
    }

    fn serve(s: *Session) !void {
        var bus = try test_bus.serve(testing.allocator, try test_bus.accept(s.listener), true);
        defer bus.deinit();
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        const f = m.message.header.fields;
        s.ok = eql(f.destination orelse "", "org.a11y.Bus") and eql(f.path.?, "/org/a11y/bus") and eql(f.member.?, "GetAddress");
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &out);
        try w.string(s.a11y_address);
        try bus.reply(m.message, .{ .signature = "s", .bytes = out.items });
        // The bridge hangs up on the session bus once it has the address.
        while (true) {
            var more = try test_bus.waitMessage(&bus);
            more.deinit(testing.allocator);
        }
    }
};

/// Plays the accessibility bus and the registry: Embed answered, with
/// `Application.Id` set to 7 first, as the registry does; then reads
/// the Id back once the bridge has answered.
const A11yBus = struct {
    listener: linux.fd_t,
    embed_ok: bool = false,
    set_ok: bool = false,
    id: i32 = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn run(a: *A11yBus) void {
        a.serve() catch {};
        a.done.store(true, .release);
    }

    fn serve(a: *A11yBus) !void {
        var bus = try test_bus.serve(testing.allocator, try test_bus.accept(a.listener), true);
        defer bus.deinit();
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        a.embed_ok = checkEmbed(m.message);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &out);
        try w.string(application_iface);
        try w.string("Id");
        try w.variant("i");
        try w.int32(7);
        const set = try bus.call(.{ .path = root_path, .interface = properties_iface, .member = "Set" }, .{ .signature = "ssv", .bytes = out.items });
        try replyEmbed(&bus, m.message);
        var set_reply = try replyTo(&bus, set);
        defer set_reply.deinit(testing.allocator);
        a.set_ok = set_reply.message.header.kind == .method_return;

        out.clearRetainingCapacity();
        w = .init(testing.allocator, &out);
        try w.string(application_iface);
        try w.string("Id");
        const get = try bus.call(.{ .path = root_path, .interface = properties_iface, .member = "Get" }, .{ .signature = "ss", .bytes = out.items });
        var got = try replyTo(&bus, get);
        defer got.deinit(testing.allocator);
        var r = got.message.reader();
        var v = try r.variant();
        a.id = try v.int32();
    }
};

test "open finds the accessibility bus through the session bus, and the registry's Id sticks" {
    const gpa = testing.allocator;
    var names: [2][64]u8 = undefined;
    const session_name = try std.fmt.bufPrint(&names[0], "zui-atspi-session-{d}", .{linux.getpid()});
    const a11y_name = try std.fmt.bufPrint(&names[1], "zui-atspi-a11y-{d}", .{linux.getpid()});
    var a11y_addr_buf: [96]u8 = undefined;
    const a11y_addr = try std.fmt.bufPrint(&a11y_addr_buf, "unix:abstract={s},guid=" ++ test_bus.guid, .{a11y_name});

    var session: Session = .{ .listener = try test_bus.listenAbstract(session_name), .a11y_address = a11y_addr };
    defer _ = linux.close(session.listener);
    var a11y: A11yBus = .{ .listener = try test_bus.listenAbstract(a11y_name) };
    defer _ = linux.close(a11y.listener);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var session_addr_buf: [96]u8 = undefined;
    try env.put("DBUS_SESSION_BUS_ADDRESS", try std.fmt.bufPrint(&session_addr_buf, "unix:abstract={s}", .{session_name}));
    try env.put("LANG", "sw_KE.UTF-8");

    // However it ends, the bridge hangs up before the buses are joined,
    // and a bus nobody came to ends by itself (`test_bus.accept`).
    {
        const session_thread = try std.Thread.spawn(.{}, Session.run, .{&session});
        defer session_thread.join();
        const a11y_thread = try std.Thread.spawn(.{}, A11yBus.run, .{&a11y});
        defer a11y_thread.join();
        var b = (try open(gpa, &env, "widgets")) orelse return error.TestNoBridge;
        defer b.deinit();
        const deadline = nowMs() + 2000;
        while (!a11y.done.load(.acquire) and nowMs() < deadline) _ = try b.poll(.{});
    }
    try testing.expect(session.ok);
    try testing.expect(a11y.embed_ok);
    try testing.expect(a11y.set_ok);
    try testing.expectEqual(7, a11y.id);
}

test "without a session or an accessibility bus, open says null, not an error" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(null, try open(testing.allocator, &env, "app"));
    try env.put("DBUS_SESSION_BUS_ADDRESS", "unix:abstract=zui-atspi-nobody-listens");
    try testing.expectEqual(null, try open(testing.allocator, &env, "app"));
}

test "children and parents: application, window, then the tree" {
    var h = try Harness.init();
    defer h.deinit();
    try expectChildren(&h, root_path, &.{window_path});
    try expectChildren(&h, window_path, &.{ p_a, p_c, p_bad });
    try expectChildren(&h, p_a, &.{ p_b, p_hint });
    try expectChildren(&h, p_hint, &.{p_image});
    try expectChildren(&h, p_b, &.{});
    try expectParent(&h, window_path, root_path, 0);
    try expectParent(&h, p_a, window_path, 0);
    try expectParent(&h, p_bad, window_path, 2);
    try expectParent(&h, p_hint, p_a, 1);
    try expectParent(&h, p_image, p_hint, 0);

    var at = try h.ok(test_view, p_a, accessible_iface, "GetChildAtIndex", "i", .{@as(i32, 1)});
    defer at.deinit();
    try testing.expectEqualStrings(p_hint, try at.ref());
    try h.fails(test_view, p_a, accessible_iface, "GetChildAtIndex", "i", .{@as(i32, 2)}, "org.freedesktop.DBus.Error.InvalidArgs");
    try h.fails(test_view, p_a, accessible_iface, "GetChildAtIndex", "i", .{@as(i32, -1)}, "org.freedesktop.DBus.Error.InvalidArgs");

    var app = try h.ok(test_view, p_image, accessible_iface, "GetApplication", "", .{});
    defer app.deinit();
    try testing.expectEqualStrings(root_path, try app.ref());
}

test "roles, states, interfaces and attributes" {
    var h = try Harness.init();
    defer h.deinit();
    for ([_][]const u8{ root_path, window_path, p_b, p_c }, [_]u32{ 75, 23, 43, 61 }, [_][]const u8{ "application", "frame", "button", "text" }) |p, role, name| {
        var r = try h.ok(test_view, p, accessible_iface, "GetRole", "", .{});
        defer r.deinit();
        try testing.expectEqual(role, try r.reader.uint32());
        var n = try h.ok(test_view, p, accessible_iface, "GetRoleName", "", .{});
        defer n.deinit();
        try testing.expectEqualStrings(name, try n.reader.string());
    }

    for ([_][]const u8{ root_path, window_path, p_b, p_c }, [_][2]u32{
        .{ 0, 0 },
        wordsOf(&.{ .active, .enabled, .sensitive, .visible, .showing, .resizable }),
        roles.statesOf(.button, .{ .focused = true }, 40, 20).words,
        roles.statesOf(.text_input, .{ .invalid = true }, 200, 40).words,
    }) |p, want| {
        var s = try h.ok(test_view, p, accessible_iface, "GetState", "", .{});
        defer s.deinit();
        var list = try s.reader.array();
        try testing.expectEqual(want[0], try list.uint32());
        try testing.expectEqual(want[1], try list.uint32());
        try testing.expectEqual(null, list.peek());
    }

    for ([_][]const u8{ root_path, p_b }, [_][]const u8{ application_iface, component_iface }) |p, second| {
        var i = try h.ok(test_view, p, accessible_iface, "GetInterfaces", "", .{});
        defer i.deinit();
        var list = try i.reader.array();
        try testing.expectEqualStrings(accessible_iface, try list.string());
        try testing.expectEqualStrings(second, try list.string());
        try testing.expectEqual(null, list.peek());
        var x = try h.ok(test_view, p, introspectable_iface, "Introspect", "", .{});
        defer x.deinit();
        const xml = try x.reader.string();
        try testing.expect(std.mem.find(u8, xml, second) != null);
        try testing.expect(std.mem.find(u8, xml, accessible_iface) != null);
    }

    var attrs = try h.ok(test_view, p_b, accessible_iface, "GetAttributes", "", .{});
    defer attrs.deinit();
    var dict = try attrs.reader.array();
    var entry = try dict.structure();
    try testing.expectEqualStrings("toolkit", try entry.string());
    try testing.expectEqualStrings("zui", try entry.string());

    var rel = try h.ok(test_view, p_b, accessible_iface, "GetRelationSet", "", .{});
    defer rel.deinit();
    var rels = try rel.reader.array();
    try testing.expectEqual(null, rels.peek());

    // No interface named: the member is looked up in ours.
    var any = try h.ok(test_view, p_b, "", "GetRole", "", .{});
    defer any.deinit();
    try testing.expectEqual(43, try any.reader.uint32());
}

fn expectExtents(h: *Harness, path: []const u8, coord_type: u32, want: [4]i32) !void {
    var e = try h.ok(test_view, path, component_iface, "GetExtents", "u", .{coord_type});
    defer e.deinit();
    var s = try e.reader.structure();
    for (want) |v| try testing.expectEqual(v, try s.int32());
}

test "extents are logical pixels in the window, for screen coordinates too" {
    var h = try Harness.init();
    defer h.deinit();
    try expectExtents(&h, window_path, 0, .{ 0, 0, 200, 160 });
    try expectExtents(&h, p_b, 0, .{ 5, 5, 20, 10 });
    try expectExtents(&h, p_b, 1, .{ 5, 5, 20, 10 });
    try expectExtents(&h, p_image, 2, .{ 0, 0, 5, 5 }); // at its parent's corner
    try expectExtents(&h, p_c, 2, .{ 0, 50, 100, 20 }); // a root's parent is the window
    try h.fails(test_view, p_b, component_iface, "GetExtents", "u", .{@as(u32, 3)}, "org.freedesktop.DBus.Error.InvalidArgs");

    var pos = try h.ok(test_view, p_b, component_iface, "GetPosition", "u", .{@as(u32, 1)});
    defer pos.deinit();
    try testing.expectEqual(5, try pos.reader.int32());
    try testing.expectEqual(5, try pos.reader.int32());
    var size = try h.ok(test_view, p_b, component_iface, "GetSize", "", .{});
    defer size.deinit();
    try testing.expectEqual(20, try size.reader.int32());
    try testing.expectEqual(10, try size.reader.int32());

    var in = try h.ok(test_view, p_b, component_iface, "Contains", "iiu", .{ @as(i32, 24), @as(i32, 14), @as(u32, 0) });
    defer in.deinit();
    try testing.expect(try in.reader.boolean());
    var out = try h.ok(test_view, p_b, component_iface, "Contains", "iiu", .{ @as(i32, 25), @as(i32, 14), @as(u32, 0) });
    defer out.deinit();
    try testing.expect(!try out.reader.boolean());

    // The deepest node there: the image over the label over the group.
    var hit = try h.ok(test_view, window_path, component_iface, "GetAccessibleAtPoint", "iiu", .{ @as(i32, 32), @as(i32, 7), @as(u32, 1) });
    defer hit.deinit();
    try testing.expectEqualStrings(p_image, try hit.ref());
    var miss = try h.ok(test_view, p_b, component_iface, "GetAccessibleAtPoint", "iiu", .{ @as(i32, 190), @as(i32, 150), @as(u32, 1) });
    defer miss.deinit();
    var none = try miss.reader.structure();
    try testing.expectEqualStrings("", try none.string());
    try testing.expectEqualStrings(null_path, try none.objectPath());

    var layer = try h.ok(test_view, p_b, component_iface, "GetLayer", "", .{});
    defer layer.deinit();
    try testing.expectEqual(3, try layer.reader.uint32());
    var alpha = try h.ok(test_view, p_b, component_iface, "GetAlpha", "", .{});
    defer alpha.deinit();
    try testing.expectEqual(1, try alpha.reader.double());
    var grab = try h.ok(test_view, p_b, component_iface, "GrabFocus", "", .{});
    defer grab.deinit();
    try testing.expect(!try grab.reader.boolean());
    // The application has no extents.
    try h.fails(test_view, root_path, component_iface, "GetExtents", "u", .{@as(u32, 0)}, "org.freedesktop.DBus.Error.UnknownMethod");
}

fn expectString(h: *Harness, path: []const u8, iface: []const u8, name: []const u8, want: []const u8) !void {
    var a = try h.ok(test_view, path, properties_iface, "Get", "ss", .{ iface, name });
    defer a.deinit();
    var v = try a.reader.variant();
    try testing.expectEqualStrings(want, try v.string());
}

test "properties: Get and GetAll" {
    var h = try Harness.init();
    defer h.deinit();
    try expectString(&h, root_path, accessible_iface, "Name", "zui test");
    try expectString(&h, window_path, accessible_iface, "Name", "Test");
    try expectString(&h, p_b, accessible_iface, "Name", "OK");
    try expectString(&h, p_b, accessible_iface, "Description", "Saves it");
    try expectString(&h, p_bad, accessible_iface, "Name", "\u{FFFD}bad\u{FFFD}");
    try expectString(&h, p_b, accessible_iface, "AccessibleId", "000000000000000b");
    try expectString(&h, p_hint, accessible_iface, "AccessibleId", "");
    try expectString(&h, p_b, accessible_iface, "Locale", "en_US.UTF-8");
    try expectString(&h, p_b, accessible_iface, "HelpText", "");
    try expectString(&h, root_path, application_iface, "ToolkitName", "zui");
    try expectString(&h, root_path, application_iface, "AtspiVersion", "2.1");
    try expectString(&h, root_path, application_iface, "Version", build_options.version);
    try h.fails(test_view, p_b, properties_iface, "Get", "ss", .{ accessible_iface, "Nope" }, "org.freedesktop.DBus.Error.UnknownProperty");
    try h.fails(test_view, p_b, properties_iface, "Get", "ss", .{ application_iface, "Id" }, "org.freedesktop.DBus.Error.UnknownInterface");

    const want = [_][]const u8{ "Name", "Description", "Parent", "ChildCount", "Locale", "AccessibleId", "HelpText" };
    var all = try h.ok(test_view, p_a, properties_iface, "GetAll", "s", .{accessible_iface});
    defer all.deinit();
    var dict = try all.reader.array();
    for (want) |name| {
        var entry = try dict.structure();
        try testing.expectEqualStrings(name, try entry.string());
        try entry.skip();
    }
    try testing.expectEqual(null, dict.peek());
    var app = try h.ok(test_view, root_path, properties_iface, "GetAll", "s", .{application_iface});
    defer app.deinit();
    var app_dict = try app.reader.array();
    var count: usize = 0;
    while (app_dict.peek() != null) : (count += 1) try app_dict.skip();
    try testing.expectEqual(4, count);
    var component = try h.ok(test_view, p_b, properties_iface, "GetAll", "s", .{component_iface});
    defer component.deinit();
    var empty = try component.reader.array();
    try testing.expectEqual(null, empty.peek());
}

fn setId(h: *Harness, path: []const u8, iface: []const u8, name: []const u8, sig: []const u8, value: i32) !Received {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &out);
    try w.string(iface);
    try w.string(name);
    try w.variant(sig);
    if (sig[0] == 'i') try w.int32(value) else try w.string("seven");
    const serial = try h.bus.call(.{ .path = path, .interface = properties_iface, .member = "Set" }, .{ .signature = "ssv", .bytes = out.items });
    _ = try h.bridge.poll(test_view);
    return replyTo(&h.bus, serial);
}

test "the application's Id is set and read back; nothing else is settable" {
    var h = try Harness.init();
    defer h.deinit();
    var set = try setId(&h, root_path, application_iface, "Id", "i", 42);
    defer set.deinit(testing.allocator);
    try testing.expectEqual(.method_return, set.message.header.kind);
    var got = try h.ok(test_view, root_path, properties_iface, "Get", "ss", .{ application_iface, "Id" });
    defer got.deinit();
    var v = try got.reader.variant();
    try testing.expectEqual(42, try v.int32());

    for ([_]struct { []const u8, []const u8, []const u8, []const u8, []const u8 }{
        .{ root_path, application_iface, "Id", "s", "org.freedesktop.DBus.Error.InvalidArgs" },
        .{ root_path, accessible_iface, "Name", "i", "org.freedesktop.DBus.Error.PropertyReadOnly" },
        .{ root_path, application_iface, "Nope", "i", "org.freedesktop.DBus.Error.UnknownProperty" },
        .{ p_b, application_iface, "Id", "i", "org.freedesktop.DBus.Error.UnknownInterface" },
    }) |case| {
        var r = try setId(&h, case[0], case[1], case[2], case[3], 1);
        defer r.deinit(testing.allocator);
        try testing.expectEqualStrings(case[4], r.message.header.fields.error_name.?);
    }
    try testing.expectEqual(42, h.bridge.app_id);
}

test "a node that's gone answers like GDBus: UnknownMethod, no such object" {
    var h = try Harness.init();
    defer h.deinit();
    var r = try h.ok(test_view, p_hint, accessible_iface, "GetRole", "", .{});
    r.deinit();
    // The next frame has no toolbar.
    const later: View = .{ .nodes = test_nodes[4..5] };
    for ([_][]const u8{ p_a, p_hint, "/org/example/Elsewhere" }) |p| {
        var gone = try h.ask(later, p, accessible_iface, "GetRole", "", .{});
        defer gone.deinit(testing.allocator);
        try testing.expectEqualStrings("org.freedesktop.DBus.Error.UnknownMethod", gone.message.header.fields.error_name.?);
        var why = gone.message.reader();
        try testing.expect(std.mem.startsWith(u8, try why.string(), "Object does not exist at path"));
    }
    // Peer is answered on any path.
    var ping = try h.ok(later, "/anywhere", "org.freedesktop.DBus.Peer", "Ping", "", .{});
    ping.deinit();
}

test "the cache is empty: clients walk the tree instead" {
    var h = try Harness.init();
    defer h.deinit();
    var r = try h.ask(test_view, cache_path, "org.a11y.atspi.Cache", "GetItems", "", .{});
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("a((so)(so)(so)iiassusau)", r.message.header.fields.signature);
    var reader = r.message.reader();
    var items = try reader.array();
    try testing.expectEqual(null, items.peek());
}

test "calls with the wrong arguments get InvalidArgs, and the bridge goes on" {
    var h = try Harness.init();
    defer h.deinit();
    const invalid = "org.freedesktop.DBus.Error.InvalidArgs";
    try h.fails(test_view, p_a, accessible_iface, "GetChildAtIndex", "s", .{"one"}, invalid);
    try h.fails(test_view, p_a, accessible_iface, "GetChildAtIndex", "", .{}, invalid);
    try h.fails(test_view, p_a, accessible_iface, "GetRole", "i", .{@as(i32, 1)}, invalid);
    try h.fails(test_view, p_b, component_iface, "GetExtents", "", .{}, invalid);
    try h.fails(test_view, p_b, properties_iface, "Get", "s", .{accessible_iface}, invalid);
    try h.fails(test_view, p_b, accessible_iface, "Frobnicate", "", .{}, "org.freedesktop.DBus.Error.UnknownMethod");
    try h.fails(test_view, root_path, application_iface, "GetLocale", "u", .{@as(u32, 6)}, invalid);
    var r = try h.ok(test_view, p_b, accessible_iface, "GetRole", "", .{});
    defer r.deinit();
    try testing.expectEqual(43, try r.reader.uint32());
}

/// Replies waiting on the bus's end, read without blocking.
fn countReplies(bus: *Connection) !usize {
    var n: usize = 0;
    while (true) {
        while (try bus.next()) |m| {
            var r = m;
            r.deinit(testing.allocator);
            n += 1;
        }
        if (!try readable(bus.fd, 50)) return n;
        try bus.receive();
    }
}

test "a poll answers at most max_messages calls, and a reply at most max_reply bytes" {
    var h = try Harness.init();
    defer h.deinit();
    for (0..max_messages + 5) |_| _ = try h.bus.call(.{ .path = p_b, .interface = accessible_iface, .member = "GetRole" }, .{});
    try testing.expect(try h.bridge.poll(test_view)); // more waits
    try testing.expectEqual(max_messages, try countReplies(&h.bus));
    try testing.expect(!try h.bridge.poll(test_view));
    try testing.expectEqual(5, try countReplies(&h.bus));

    // 40,000 roots: their references are over a megabyte.
    const many = try testing.allocator.alloc(semantics.Node, 40_000);
    defer testing.allocator.free(many);
    for (many, 1..) |*n, i| n.* = .{ .id = @fromBackingInt(@intCast(i)), .role = .button, .label = "", .value = "", .state = .{}, .bounds = rect(0, 0, 1, 1), .parent = null, .depth = 0 };
    try h.fails(.{ .nodes = many }, window_path, accessible_iface, "GetChildren", "", .{}, "org.freedesktop.DBus.Error.LimitsExceeded");
    var count = try h.ok(.{ .nodes = many }, window_path, properties_iface, "Get", "ss", .{ accessible_iface, "ChildCount" });
    defer count.deinit();
    var v = try count.reader.variant();
    try testing.expectEqual(40_000, try v.int32());
}

test "a bus that hangs up ends the bridge: no fd, polls do nothing" {
    var h = try Harness.init();
    defer h.bridge.deinit();
    h.bus.deinit();
    try testing.expect(!try h.bridge.poll(test_view));
    try testing.expect(h.bridge.gone);
    try testing.expectEqual(-1, h.bridge.fd());
}

test "Ui.run answers screen readers from the last frame's tree" {
    const Ui = @import("../../core/Ui.zig");
    const Headless = @import("../headless/Window.zig");
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 40, 20, 2);
    defer w.close();
    w.advance(100); // time for a second loop: the frame callback
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.accessibility = &h.bridge;

    // The bus asks while the first frame is built; the loop's next turn
    // answers from that frame's tree.
    const App = struct {
        h: *Harness,
        serial: u32 = 0,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            try f.describe(.{ .role = .button, .label = "OK", .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 } });
            try f.describe(.{ .role = .label, .label = "hi", .bounds = .{ .x = 0, .y = 10, .w = 10, .h = 10 } });
            if (app.serial != 0) return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            var wr: wire.Writer = .init(testing.allocator, &out);
            try wr.string(accessible_iface);
            try wr.string("ChildCount");
            app.serial = try app.h.bus.call(.{ .path = window_path, .interface = properties_iface, .member = "Get" }, .{ .signature = "ss", .bytes = out.items });
        }
    };
    var app: App = .{ .h = &h };
    try ui.run(testing.io, &w, &app, App.build);
    var r = try replyTo(&h.bus, app.serial);
    defer r.deinit(testing.allocator);
    var reader = r.message.reader();
    var v = try reader.variant();
    try testing.expectEqual(2, try v.int32());
}

test "review of #480: GetChildren is linear in the children, and stops past max_reply" {
    var h = try Harness.init();
    defer h.deinit();
    const n = 2_000;
    const many = try testing.allocator.alloc(semantics.Node, n);
    defer testing.allocator.free(many);
    // Id-less roots, and under the last of them as many id-less children.
    for (many, 0..) |*nd, i| nd.* = .{
        .id = .none,
        .role = .label,
        .label = "",
        .value = "",
        .state = .{},
        .bounds = rect(0, 0, 1, 1),
        .parent = if (i < n / 2) null else n / 2 - 1,
        .depth = if (i < n / 2) 0 else 1,
    };
    for ([_][]const u8{ window_path, path_prefix ++ "x_999" }) |path| {
        test_scanned = 0;
        var r = try h.ok(.{ .nodes = many }, path, accessible_iface, "GetChildren", "", .{});
        defer r.deinit();
        var kids = try r.reader.array();
        var count: usize = 0;
        while (kids.peek() != null) : (count += 1) _ = try refOf(&kids);
        try testing.expectEqual(n / 2, count);
        try testing.expect(test_scanned <= 2 * n);
    }

    // 40,000 roots with ids: past a megabyte long before the last.
    const big = try testing.allocator.alloc(semantics.Node, 40_000);
    defer testing.allocator.free(big);
    for (big, 1..) |*nd, i| nd.* = .{ .id = @fromBackingInt(@intCast(i)), .role = .button, .label = "", .value = "", .state = .{}, .bounds = rect(0, 0, 1, 1), .parent = null, .depth = 0 };
    test_refs = 0;
    try h.fails(.{ .nodes = big }, window_path, accessible_iface, "GetChildren", "", .{}, "org.freedesktop.DBus.Error.LimitsExceeded");
    try testing.expect(test_refs < big.len);
}

test "review of #480: every exported node is among its parent's children" {
    // 0 has an id; 1..17 are id-less, each under the last, so 17 has no
    // path; 18 has an id, under 17; 19 is id-less, under 18; 20, a root.
    var nodes: [max_steps + 5]semantics.Node = undefined;
    for (&nodes, 0..) |*n, i| n.* = .{
        .id = if (i == 0 or i == max_steps + 2) @fromBackingInt(@intCast(i + 1)) else .none,
        .role = .group,
        .label = "",
        .value = "",
        .state = .{},
        .bounds = rect(0, 0, 1, 1),
        .parent = if (i == 0 or i == max_steps + 4) null else @intCast(i - 1),
        .depth = if (i == max_steps + 4) 0 else @intCast(i),
    };
    var shown: usize = 0;
    for (0..nodes.len) |i| {
        if (!exported(&nodes, @intCast(i))) continue;
        shown += 1;
        const obj: Object = .{ .node = @intCast(i) };
        var kids: Kids = .of(parentOf(obj, &nodes).?, &nodes);
        var listed = false;
        while (kids.next()) |k| listed = listed or std.meta.eql(k, obj);
        try testing.expect(listed);
    }
    try testing.expectEqual(max_steps + 4, shown); // all but 17
}

test "review of #480: the node at a point is the one painted on top, whatever the build order" {
    const Ui = @import("../../core/Ui.zig");
    var h = try Harness.init();
    defer h.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(400, 320, 2);
    const all = rect(0, 0, 100, 100);
    // A modal with a popup opened in it, built before the base under them.
    try f.pushLayer(.modal);
    try f.describe(.{ .role = .button, .label = "modal", .bounds = all }); // x_0
    try f.pushLayer(.popup);
    try f.describe(.{ .role = .menuitem, .label = "popup", .bounds = all }); // x_1
    try f.popLayer();
    try f.describe(.{ .role = .button, .label = "modal, later", .bounds = all }); // x_2
    try f.popLayer();
    try f.describe(.{ .role = .button, .label = "base", .bounds = all }); // x_3
    try f.end();
    const view: View = .{ .nodes = f.semantics.nodes.items, .width = 400, .height = 320, .scale = 2 };
    var hit = try h.ok(view, window_path, component_iface, "GetAccessibleAtPoint", "iiu", .{ @as(i32, 10), @as(i32, 10), @as(u32, 1) });
    defer hit.deinit();
    try testing.expectEqualStrings(path_prefix ++ "x_1", try hit.ref());
}

fn showing(h: *Harness, view: View, path: []const u8) !bool {
    var s = try h.ok(view, path, accessible_iface, "GetState", "", .{});
    defer s.deinit();
    var list = try s.reader.array();
    var set: roles.States = .{};
    set.words = .{ try list.uint32(), try list.uint32() };
    try testing.expect(set.has(.visible)); // drawn, or would be if not clipped
    return set.has(.showing);
}

test "review of #480: a node clipped out of view is visible but not showing" {
    const Ui = @import("../../core/Ui.zig");
    var h = try Harness.init();
    defer h.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(400, 320, 1);
    // A scrolled view 100 px square, and a cell clipped within it.
    try f.add(.{ .push_clip = rect(0, 0, 100, 100) });
    try f.describe(.{ .role = .label, .label = "in", .bounds = rect(50, 50, 10, 10) }); // x_0
    try f.describe(.{ .role = .label, .label = "scrolled off", .bounds = rect(150, 0, 10, 10) }); // x_1
    try f.add(.{ .push_clip = rect(90, 0, 50, 100) });
    try f.describe(.{ .role = .label, .label = "in the cell, off the view", .bounds = rect(110, 0, 10, 10) }); // x_2
    try f.add(.pop_clip);
    // A layer starts unclipped.
    try f.pushLayer(.popup);
    try f.describe(.{ .role = .label, .label = "popup", .bounds = rect(200, 200, 10, 10) }); // x_3
    try f.popLayer();
    try f.add(.pop_clip);
    try f.describe(.{ .role = .label, .label = "after", .bounds = rect(300, 0, 10, 10) }); // x_4
    try f.end();
    const view: View = .{ .nodes = f.semantics.nodes.items, .width = 400, .height = 320 };
    for ([_][]const u8{ "x_0", "x_1", "x_2", "x_3", "x_4" }, [_]bool{ true, false, false, true, true }) |p, want| {
        var buf: [64]u8 = undefined;
        try testing.expectEqual(want, try showing(&h, view, try std.fmt.bufPrint(&buf, path_prefix ++ "{s}", .{p})));
    }
}

test "review of #480: disjoint clips leave nothing showing" {
    const Ui = @import("../../core/Ui.zig");
    var h = try Harness.init();
    defer h.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(400, 320, 1);
    // Two clips side by side: what's inside both is empty.
    try f.add(.{ .push_clip = rect(0, 0, 10, 10) });
    try f.add(.{ .push_clip = rect(20, 0, 10, 10) });
    try f.describe(.{ .role = .label, .label = "between", .bounds = rect(5, 0, 20, 10) }); // x_0
    try f.add(.pop_clip);
    try f.add(.pop_clip);
    try f.end();
    const view: View = .{ .nodes = f.semantics.nodes.items, .width = 400, .height = 320 };
    try testing.expect(!try showing(&h, view, path_prefix ++ "x_0"));
}

test "review of #480: a node clipped out of view isn't the one at a point" {
    const Ui = @import("../../core/Ui.zig");
    var h = try Harness.init();
    defer h.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(400, 320, 1);
    const all = rect(0, 0, 100, 100);
    // A popup's item clipped away from the point, built before the base.
    try f.pushLayer(.popup);
    try f.add(.{ .push_clip = rect(200, 200, 10, 10) });
    try f.describe(.{ .role = .menuitem, .label = "clipped popup item", .bounds = all }); // x_0
    try f.add(.pop_clip);
    try f.popLayer();
    try f.describe(.{ .role = .button, .label = "base", .bounds = all }); // x_1
    try f.end();
    const view: View = .{ .nodes = f.semantics.nodes.items, .width = 400, .height = 320 };
    var hit = try h.ok(view, window_path, component_iface, "GetAccessibleAtPoint", "iiu", .{ @as(i32, 10), @as(i32, 10), @as(u32, 1) });
    defer hit.deinit();
    try testing.expectEqualStrings(path_prefix ++ "x_1", try hit.ref());
}

test "review of #480: a bus that stops reading gets no more replies queued than the socket takes" {
    var h = try Harness.init();
    defer h.deinit();
    const big = try testing.allocator.alloc(u8, 600_000);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const nodes = [_]semantics.Node{.{ .id = @fromBackingInt(1), .role = .label, .label = big, .value = "", .state = .{}, .bounds = rect(0, 0, 1, 1), .parent = null, .depth = 0 }};
    const view: View = .{ .nodes = &nodes };
    var args: std.ArrayList(u8) = .empty;
    defer args.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &args);
    try w.string(accessible_iface);
    try w.string("Name");
    const calls = 8;
    for (0..calls) |_| _ = try h.bus.call(.{ .path = path_prefix ++ "0000000000000001", .interface = properties_iface, .member = "Get" }, .{ .signature = "ss", .bytes = args.items });
    // The bus reads nothing: the first reply fills the socket, and the
    // bridge takes no more calls until it drains.
    try testing.expect(try h.bridge.poll(view));
    try testing.expect(h.bridge.conn.out.items.len < 2 * big.len);
    // Every call is answered once the bus reads.
    var got: usize = 0;
    const deadline = nowMs() + 5000;
    while (got < calls and nowMs() < deadline) {
        _ = try h.bridge.poll(view);
        while (try h.bus.next()) |m| {
            var r = m;
            r.deinit(testing.allocator);
            got += 1;
        }
        if (try readable(h.bus.fd, 10)) try h.bus.receive();
    }
    try testing.expectEqual(calls, got);
}

fn mk(id: u64, role: semantics.Role, label: []const u8, state: semantics.State, parent: ?u32, depth: u16) semantics.Node {
    return .{ .id = if (id == 0) .none else @fromBackingInt(@intCast(id)), .role = role, .label = label, .value = "", .state = state, .bounds = rect(0, 0, 10, 10), .parent = parent, .depth = depth };
}

/// A toolbar (id a) with two buttons (b, c), `focus` focused (0 none, 1
/// b, 2 c), and an id-less status label.
fn toolbar(focus: u2, status: []const u8) [4]semantics.Node {
    return .{
        mk(0xa, .group, "toolbar", .{}, null, 0),
        mk(0xb, .button, "OK", .{ .focused = focus == 1 }, 0, 1),
        mk(0xc, .button, "Cancel", .{ .focused = focus == 2 }, 0, 1),
        mk(0, .label, status, .{}, 0, 1),
    };
}

test "events: the first frame sends nothing, and neither does one that changed nothing" {
    var h = try Harness.init();
    defer h.deinit();
    const nodes = toolbar(1, "Ready");
    try h.expectFrame(.{ .nodes = &nodes }, "");
    try h.expectFrame(.{ .nodes = &nodes }, "");
}

test "events: focus moving between two buttons" {
    var h = try Harness.init();
    defer h.deinit();
    const before = toolbar(1, "");
    const after = toolbar(2, "");
    try h.expectFrame(.{ .nodes = &before }, "");
    try h.expectFrame(.{ .nodes = &after },
        \\000000000000000b Object.StateChanged focused 0 "0"
        \\000000000000000c Object.StateChanged focused 1 "0"
        \\000000000000000c Focus.Focus  0 "0"
        \\
    );
    // Focus leaving the tree: only the loss.
    const none_focused = toolbar(0, "");
    try h.expectFrame(.{ .nodes = &none_focused },
        \\000000000000000c Object.StateChanged focused 0 "0"
        \\
    );
}

test "events: a checkbox checked, then disabled" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = [_]semantics.Node{mk(0xd, .checkbox, "Wrap lines", .{}, null, 0)};
    try h.expectFrame(.{ .nodes = &nodes }, "");
    nodes[0].state.checked = true;
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000d Object.StateChanged checked 1 "0"
        \\
    );
    nodes[0].state.disabled = true;
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000d Object.StateChanged enabled 0 "0"
        \\000000000000000d Object.StateChanged sensitive 0 "0"
        \\
    );
}

test "events: a label's text, a field's value and a description changing" {
    var h = try Harness.init();
    defer h.deinit();
    const before = toolbar(0, "Ready");
    const after = toolbar(0, "Saving…");
    try h.expectFrame(.{ .nodes = &before }, "");
    try h.expectFrame(.{ .nodes = &after },
        \\000000000000000a_2 Object.PropertyChange accessible-name 0 "Saving…"
        \\
    );
    var field = [_]semantics.Node{mk(0xe, .text_input, "Name", .{}, null, 0)};
    try h.expectFrame(.{ .nodes = &field },
        \\window Object.ChildrenChanged remove 0 @000000000000000a
        \\window Object.ChildrenChanged add 0 @000000000000000e
        \\
    );
    field[0].value = "Zo\xeb";
    field[0].description = "Your name";
    try h.expectFrame(.{ .nodes = &field },
        \\000000000000000e Object.PropertyChange accessible-description 0 "Your name"
        \\000000000000000e Object.PropertyChange accessible-value 0 "Zo�"
        \\
    );
}

test "events: nodes appearing and disappearing, a subtree once at its top" {
    var h = try Harness.init();
    defer h.deinit();
    const before = toolbar(0, "x");
    try h.expectFrame(.{ .nodes = &before }, "");
    // Cancel goes, Help comes, and a dialog with a button opens.
    const after = [_]semantics.Node{
        mk(0xa, .group, "toolbar", .{}, null, 0),
        mk(0xb, .button, "OK", .{}, 0, 1),
        mk(0xf, .button, "Help", .{}, 0, 1),
        mk(0, .label, "x", .{}, 0, 1),
        mk(0x10, .dialog, "Save?", .{}, null, 0),
        mk(0x11, .button, "Yes", .{}, 4, 1),
    };
    try h.expectFrame(.{ .nodes = &after },
        \\000000000000000a Object.ChildrenChanged remove 1 @000000000000000c
        \\000000000000000a Object.ChildrenChanged add 1 @000000000000000f
        \\window Object.ChildrenChanged add 1 @0000000000000010
        \\
    );
    // The dialog closes: one remove, for it.
    try h.expectFrame(.{ .nodes = after[0..4] },
        \\window Object.ChildrenChanged remove 1 @0000000000000010
        \\
    );
}

test "events: a frame that replaces 10,000 nodes sends one event per changed parent" {
    var h = try Harness.init();
    defer h.deinit();
    const gpa = testing.allocator;
    const before = try gpa.alloc(semantics.Node, 10_001);
    defer gpa.free(before);
    const after = try gpa.alloc(semantics.Node, 10_001);
    defer gpa.free(after);
    before[0] = mk(0xa, .list, "files", .{}, null, 0);
    after[0] = before[0];
    for (before[1..], after[1..], 0..) |*b, *a, i| {
        b.* = mk(0x1000 + i, .list_item, "old", .{}, 0, 1);
        a.* = mk(0x100000 + i, .list_item, "new", .{ .focused = i == 0 }, 0, 1);
    }
    try h.expectFrame(.{ .nodes = before }, "");
    try h.expectFrame(.{ .nodes = after },
        \\000000000000000a Object.ChildrenChanged add -1 @0000000000100000
        \\0000000000100000 Object.StateChanged focused 1 "0"
        \\0000000000100000 Focus.Focus  0 "0"
        \\
    );
}

test "events: id-less nodes keep their paths while the structure stays" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = test_nodes;
    try h.expectFrame(.{ .nodes = &nodes }, "");
    for (&nodes) |*n| n.label = "renamed";
    var want: std.Io.Writer.Allocating = .init(testing.allocator);
    defer want.deinit();
    var buf: [max_path]u8 = undefined;
    for (0..nodes.len) |i| {
        const p = pathOf(.{ .node = @intCast(i) }, &nodes, &buf).?;
        try want.writer.print("{s} Object.PropertyChange accessible-name 0 \"renamed\"\n", .{p[path_prefix.len..]});
    }
    try h.expectFrame(.{ .nodes = &nodes }, want.written());

    // Under an id-less root, two levels down.
    var deep = [_]semantics.Node{ mk(0, .group, "", .{}, null, 0), mk(0, .group, "", .{}, 0, 1), mk(0, .label, "a", .{}, 1, 2) };
    try h.expectFrame(.{ .nodes = &deep },
        \\window Object.ChildrenChanged remove 0 @000000000000000a
        \\window Object.ChildrenChanged remove 1 @000000000000000c
        \\window Object.ChildrenChanged remove 2 @x_2
        \\window Object.ChildrenChanged add 0 @x_0
        \\
    );
    deep[2].label = "b";
    try h.expectFrame(.{ .nodes = &deep },
        \\x_0_0_0 Object.PropertyChange accessible-name 0 "b"
        \\
    );
}

test "events: the window activated and deactivated, the first frame too" {
    var h = try Harness.init();
    defer h.deinit();
    const nodes = toolbar(0, "");
    try h.expectFrame(.{ .nodes = &nodes, .active = true },
        \\window Object.StateChanged active 1 "0"
        \\window Window.Activate  0 "0"
        \\
    );
    try h.expectFrame(.{ .nodes = &nodes, .active = false },
        \\window Object.StateChanged active 0 "0"
        \\window Window.Deactivate  0 "0"
        \\
    );
}

fn listenerSignal(h: *Harness, member: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &out);
    try w.string(":1.7");
    try w.string("object:");
    var sig: []const u8 = "ss";
    if (eql(member, "EventListenerRegistered")) {
        try w.endArray(try w.beginArray('s'));
        sig = "ssas";
    }
    try h.bus.signal(registry_path, registry_iface, member, .{ .signature = sig, .bytes = out.items });
    try h.settle(.{});
}

test "events go only while someone listens" {
    var h = try Harness.initWith(0);
    defer h.deinit();
    const a = toolbar(1, "");
    const b = toolbar(2, "");
    try h.expectFrame(.{ .nodes = &a }, "");
    try h.expectFrame(.{ .nodes = &b }, ""); // nobody listens
    try listenerSignal(&h, "EventListenerRegistered");
    try h.answerListeners(1); // the registry is asked again
    try testing.expectEqual(1, h.bridge.listeners.?);
    try h.expectFrame(.{ .nodes = &a },
        \\000000000000000c Object.StateChanged focused 0 "0"
        \\000000000000000b Object.StateChanged focused 1 "0"
        \\000000000000000b Focus.Focus  0 "0"
        \\
    );
    try listenerSignal(&h, "EventListenerDeregistered");
    try h.answerListeners(0);
    try testing.expectEqual(0, h.bridge.listeners.?);
    try h.expectFrame(.{ .nodes = &b }, "");
}

test "review of #480: with the count unknown, a listener leaving keeps events going" {
    var h = try Harness.initWith(null);
    defer h.deinit();
    const a = toolbar(1, "");
    const b = toolbar(2, "");
    try h.expectFrame(.{ .nodes = &a }, "");
    try listenerSignal(&h, "EventListenerDeregistered");
    try testing.expectEqual(null, h.bridge.listeners);
    var get = try h.listenersCall(); // asked, not answered yet
    defer get.deinit(testing.allocator);
    try h.expectFrame(.{ .nodes = &b },
        \\000000000000000b Object.StateChanged focused 0 "0"
        \\000000000000000c Object.StateChanged focused 1 "0"
        \\000000000000000c Focus.Focus  0 "0"
        \\
    );
}

test "review of #480: another client leaving doesn't silence events; the registry's answer counts" {
    var h = try Harness.initWith(1);
    defer h.deinit();
    const a = toolbar(1, "");
    const b = toolbar(2, "");
    try h.expectFrame(.{ .nodes = &a }, "");
    // A client that listened to nothing hangs up: the registry says so
    // too. Until it answers how many listen, events go.
    try listenerSignal(&h, "EventListenerDeregistered");
    try testing.expectEqual(null, h.bridge.listeners);
    var get = try h.listenersCall();
    defer get.deinit(testing.allocator);
    try h.expectFrame(.{ .nodes = &b },
        \\000000000000000b Object.StateChanged focused 0 "0"
        \\000000000000000c Object.StateChanged focused 1 "0"
        \\000000000000000c Focus.Focus  0 "0"
        \\
    );
    try h.replyListeners(get.message, 1); // the screen reader is still there
    try testing.expectEqual(1, h.bridge.listeners.?);
    try h.expectFrame(.{ .nodes = &a },
        \\000000000000000c Object.StateChanged focused 0 "0"
        \\000000000000000b Object.StateChanged focused 1 "0"
        \\000000000000000b Focus.Focus  0 "0"
        \\
    );
    // Two signals before an answer: one call at a time, and the answer
    // to it may predate the second, so the registry is asked again.
    try listenerSignal(&h, "EventListenerDeregistered");
    try listenerSignal(&h, "EventListenerDeregistered");
    try h.answerListeners(1);
    try testing.expectEqual(null, h.bridge.listeners);
    try h.answerListeners(0);
    try testing.expectEqual(0, h.bridge.listeners.?);
    try h.expectFrame(.{ .nodes = &b }, "");
}

test "Ui.run sends a checkbox's change when it is clicked" {
    const Ui = @import("../../core/Ui.zig");
    const Headless = @import("../headless/Window.zig");
    const widgets = @import("../../widgets/widgets.zig");
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 200, 40, 1);
    defer w.close();
    w.advance(500);
    var t: @import("../../widgets/test_ui.zig").TestUi = undefined;
    try t.init();
    defer t.deinit();
    const ui = &t.ui;
    ui.accessibility = &h.bridge;
    const App = struct {
        w: *Headless,
        on: bool = false,
        frames: u32 = 0,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            _ = try widgets.checkbox(f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 40 }, "Wrap lines", &app.on, .{});
            app.frames += 1;
            if (app.frames == 1) {
                app.w.inject(.{ .pointer_motion = .{ .x = 10, .y = 20 } });
                app.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 10, .y = 20 } });
                app.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 10, .y = 20 } });
            }
        }
    };
    var app: App = .{ .w = &w };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.on);
    const got = try h.signals();
    defer testing.allocator.free(got);
    try testing.expect(std.mem.find(u8, got, "Object.StateChanged checked 1 \"0\"\n") != null);
}

test "events: paths of many id-less nodes, built as the path buffer grows" {
    var h = try Harness.init();
    defer h.deinit();
    const gpa = testing.allocator;
    // Rows of id-less cells: each path copies its parent's.
    const nodes = try gpa.alloc(semantics.Node, 3000);
    defer gpa.free(nodes);
    for (nodes, 0..) |*n, i| n.* = if (i % 3 == 0)
        mk(0, .row, "", .{}, null, 0)
    else
        mk(0, .gridcell, "a", .{}, @intCast(i - i % 3), 1);
    try h.expectFrame(.{ .nodes = nodes }, "");
    // Rename a cell in a late row: its path is found as `pathOf` names it.
    nodes[2999].label = "b";
    var buf: [max_path]u8 = undefined;
    var want: std.Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    try want.writer.print("{s} Object.PropertyChange accessible-name 0 \"b\"\n", .{pathOf(.{ .node = 2999 }, nodes, &buf).?[path_prefix.len..]});
    try h.expectFrame(.{ .nodes = nodes }, want.written());
    // Every entry's path is `pathOf`'s.
    for (nodes, 0..) |_, i| {
        const e = h.bridge.tracker.prev.entries.items[i];
        try testing.expectEqualStrings(pathOf(.{ .node = @intCast(i) }, nodes, &buf).?, h.bridge.tracker.prev.paths.items[e.path_at..][0..e.path_len]);
    }
}

test "events: another role at a path is another object: removed and added" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = [_]semantics.Node{ mk(0, .slider, "Volume", .{}, null, 0), mk(0xb, .button, "OK", .{}, null, 0) };
    try h.expectFrame(.{ .nodes = &nodes }, "");
    // A tooltip now where the slider was (both id-less, first root).
    nodes[0] = mk(0, .tooltip, "Saves", .{}, null, 0);
    try h.expectFrame(.{ .nodes = &nodes },
        \\window Object.ChildrenChanged remove 0 @x_0
        \\window Object.ChildrenChanged add 0 @x_0
        \\
    );
}

test "review of #480: a node with an id moving between groups is removed from one, added to the other" {
    var h = try Harness.init();
    defer h.deinit();
    const before = [_]semantics.Node{
        mk(0xa, .group, "A", .{}, null, 0),
        mk(0xc, .button, "C", .{}, 0, 1),
        mk(0xb, .group, "B", .{}, null, 0),
        mk(0xd, .label, "L", .{}, 2, 1),
    };
    const after = [_]semantics.Node{
        mk(0xa, .group, "A", .{}, null, 0),
        mk(0xb, .group, "B", .{}, null, 0),
        mk(0xd, .label, "L", .{}, 1, 1),
        mk(0xc, .button, "C", .{}, 1, 1),
    };
    try h.expectFrame(.{ .nodes = &before }, "");
    try h.expectFrame(.{ .nodes = &after },
        \\000000000000000a Object.ChildrenChanged remove 0 @000000000000000c
        \\000000000000000b Object.ChildrenChanged add 1 @000000000000000c
        \\
    );
    try h.expectFrame(.{ .nodes = &after }, "");
}

test "review of #480: siblings with ids reordering are moved; the same order again sends nothing" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = [_]semantics.Node{
        mk(0x1, .list, "files", .{}, null, 0),
        mk(0x11, .list_item, "a", .{}, 0, 1),
        mk(0x12, .list_item, "b", .{}, 0, 1),
        mk(0x13, .list_item, "c", .{}, 0, 1),
    };
    try h.expectFrame(.{ .nodes = &nodes }, "");
    try h.expectFrame(.{ .nodes = &nodes }, "");
    // a b c → b c a: a goes to the end.
    const was = nodes;
    nodes[1..4].* = .{ was[2], was[3], was[1] };
    try h.expectFrame(.{ .nodes = &nodes },
        \\0000000000000001 Object.ChildrenChanged remove 0 @0000000000000011
        \\0000000000000001 Object.ChildrenChanged add 2 @0000000000000011
        \\
    );
    try h.expectFrame(.{ .nodes = &nodes }, "");
}

/// Lines in `text`.
fn lines(text: []const u8) usize {
    return std.mem.count(u8, text, "\n");
}

test "review of #480: past the budget, names wait for the next turn, none lost" {
    var h = try Harness.init();
    defer h.deinit();
    const gpa = testing.allocator;
    var nodes: [events.max_events + 1]semantics.Node = undefined;
    for (&nodes, 0..) |*n, i| n.* = mk(0x100 + i, .label, "a", .{}, null, 0);
    try h.expectFrame(.{ .nodes = &nodes }, "");
    for (&nodes) |*n| n.label = "b";
    const view: View = .{ .nodes = &nodes };
    try testing.expect(try h.bridge.frame(view)); // more to send: poll soon
    const first = try h.signals();
    defer gpa.free(first);
    try testing.expectEqual(events.max_events, lines(first));
    try testing.expect(!try h.bridge.poll(view)); // the rest, and done
    const second = try h.signals();
    defer gpa.free(second);
    try testing.expectEqualStrings(
        \\0000000000000164 Object.PropertyChange accessible-name 0 "b"
        \\
    , second);
    try testing.expect(!try h.bridge.poll(view));
    try h.expectFrame(view, "");
}

test "review of #480: a name changing again before it is sent goes once, with the latest text" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes: [events.max_events + 1]semantics.Node = undefined;
    for (&nodes, 0..) |*n, i| n.* = mk(0x100 + i, .label, "a", .{}, null, 0);
    try h.expectFrame(.{ .nodes = &nodes }, "");
    for (&nodes) |*n| n.label = "b";
    try testing.expect(try h.bridge.frame(.{ .nodes = &nodes }));
    const first = try h.signals();
    defer testing.allocator.free(first);
    try testing.expectEqual(events.max_events, lines(first));
    nodes[events.max_events].label = "c";
    try h.expectFrame(.{ .nodes = &nodes },
        \\0000000000000164 Object.PropertyChange accessible-name 0 "c"
        \\
    );
}

test "review of #480: 300 parents whose children changed each hear it, a budget a turn" {
    var h = try Harness.init();
    defer h.deinit();
    const gpa = testing.allocator;
    const groups = try gpa.alloc(semantics.Node, 2 * 300);
    defer gpa.free(groups);
    for (0..300) |i| {
        groups[2 * i] = mk(0x200000 + i, .group, "", .{}, null, 0);
        groups[2 * i + 1] = mk(0x300000 + i, .button, "", .{}, @intCast(2 * i), 1);
    }
    try h.expectFrame(.{ .nodes = groups }, "");
    for (0..300) |i| groups[2 * i + 1] = mk(0x400000 + i, .button, "", .{}, @intCast(2 * i), 1);
    const view: View = .{ .nodes = groups };
    var heard = std.StringHashMap(void).init(gpa);
    defer heard.deinit();
    var all: std.ArrayList([]u8) = .empty;
    defer {
        for (all.items) |t| gpa.free(t);
        all.deinit(gpa);
    }
    var busy = try h.bridge.frame(view);
    var turns: usize = 0;
    while (true) {
        const got = try h.signals();
        try all.append(gpa, got);
        try testing.expect(lines(got) <= events.max_events);
        var it = std.mem.tokenizeScalar(u8, got, '\n');
        while (it.next()) |line| {
            // "<group> Object.ChildrenChanged add -1 @<its button>"
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const group = words.next().?;
            try testing.expectEqualStrings("Object.ChildrenChanged", words.next().?);
            try testing.expectEqualStrings("add", words.next().?);
            try testing.expectEqualStrings("-1", words.next().?);
            try heard.put(group, {});
        }
        turns += 1;
        if (!busy) break;
        busy = try h.bridge.poll(view);
    }
    try testing.expectEqual(300, heard.count());
    try testing.expectEqual(3, turns); // 100 a turn
    try testing.expectEqual(events.max_events, lines(all.items[0]));

    // Just under the budget, every event goes, one by one.
    for (0..events.max_events / 2) |i| groups[2 * i + 1] = mk(0x500000 + i, .button, "", .{}, @intCast(2 * i), 1);
    while (try h.bridge.frame(view)) _ = try h.bridge.poll(view);
    const got = try h.signals();
    defer gpa.free(got);
    try testing.expectEqual(events.max_events, lines(got));
    try testing.expect(std.mem.find(u8, got, "add -1") == null);
}
