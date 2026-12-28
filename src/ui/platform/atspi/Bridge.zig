// SPDX-License-Identifier: MIT

//! The AT-SPI2 bridge: zui's semantic tree, read by screen readers
//! (Orca) and other assistive tools over D-Bus.
//!
//! AT-SPI2 runs on its own bus, the accessibility bus, whose address the
//! session bus gives (`org.a11y.Bus.GetAddress`). An app connects to it,
//! puts an application object at `/org/a11y/atspi/accessible/root`, and
//! asks the registry to embed it in the desktop (`Socket.Embed`); from
//! then on clients call the app's objects to walk its tree: each object
//! answers who its parent and children are (`Accessible`), where it is
//! (`Component`), and its properties (`Properties`); by its role, what it
//! does (`Action`: a button's click), its text (`Text`: a field's or a
//! label's) and its value in a range (`Value`: a slider's; its `Text`
//! the value in words, aria-valuetext; a progress bar's also as the
//! `valuetext` attribute, as GTK 4 gives it, there for one of unknown
//! length, with no range, too).
//! Objects are named by a bus name and an object path, `(so)`.
//!
//! What a screen reader asks the app to do (`DoAction`, `GrabFocus`, a
//! value set) goes through the app's input as a user's would: the bridge
//! answers at once and queues a `Request` (at most `max_requests`) that
//! `Ui.run` takes after each poll: a click at the node's centre as
//! pointer events, the focus as `Frame.focus` gives it, a value the
//! widget reads in its next frame (`Frame.requestedValue`). A click
//! rather than focus and Space: it works for nodes without an id (list
//! rows) and for widgets whose keys belong to their parent (tabs, menu
//! items), and is what the debug server does; the bridge says false when
//! something else is on top at the centre.
//!
//! Relations (`GetRelationSet`) are the nodes' (`labelled_by`,
//! `described_by`, `controls`), each target by the id it names, and
//! their reverse (label for, description for, controlled by), found by
//! a pass over the nodes; the types as GTK maps the ARIA relations.
//!
//! Text offsets are characters (code points), as AT-SPI counts them; the
//! tree's are UTF-8 bytes (`text.zig` turns one into the other).
//!
//! The bridge answers from the last frame's nodes (`View.nodes`); it keeps
//! nothing of them between polls. `frame` sends what each frame shown
//! changed as events (`events.zig`), while the registry says someone
//! listens; what's past a turn's budget goes from the next polls. Under the application sits a frame per
//! window: the main one (`/org/a11y/atspi/accessible/window`, its name
//! the title), then the app's others (`View.others`, #561:
//! `/org/a11y/atspi/accessible/<window>/window`, its nodes' paths under
//! `/org/a11y/atspi/accessible/<window>/`, so two windows built by the
//! same code don't clash), and under each its tree's roots, as GTK puts
//! its toplevels under its application. Each window's events come from
//! its own paths (an `events.Tracker` each), its activation follows the
//! keyboard focus, and a window opened or closed is a `ChildrenChanged`
//! on the application. The main window stands where `View.main_at` puts
//! it among the others (#926: after the lock surfaces while the session
//! is locked), or isn't there (#563, #925); a window that moves is
//! removed at its old index and added at its new one. Paths in a window:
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
//! against the method's signature (a mismatch is `InvalidArgs`, as is an
//! offset that's negative or past the text), a poll answers at most
//! `max_messages` calls, a reply is at most `max_reply` bytes (else
//! `LimitsExceeded`), a Text call costs at most a pass over the text, and
//! at most `max_requests` requests wait for the app.
//!
//! Spec: https://gitlab.gnome.org/GNOME/at-spi2-core/-/tree/main/xml
//! (Accessible.xml, Application.xml, Component.xml, Action.xml, Text.xml,
//! Value.xml, Socket.xml, Registry.xml), and GTK 4's gtk/a11y/
//! (gtkatspiroot.c, gtkatspicontext.c, gtkatspiaction.c, gtkatspitext.c,
//! gtkatspivalue.c) for what a toolkit answers.
//!
//! Linux only (the D-Bus client is).
// ponytail: no EditableText (writing a field's text from outside needs
// the caret placed first: text injection alone can't); no SetCaretOffset,
// SetSelection, GetOffsetAtPoint or text attributes. The Cache interface
// answers empty: clients walk the tree. No Selection interface (choosing
// list rows from outside: rows say `selected`, a click selects one).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("../dbus/Connection.zig");
const wire = @import("../dbus/wire.zig");
const keys = @import("../key.zig");
const semantics = @import("../../core/semantics.zig");
const Id = @import("../../core/id.zig").Id;
const roles = @import("roles.zig");
const events = @import("events.zig");
const atspi_text = @import("text.zig");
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
/// The other windows' trees as sent (`View.others`), in no order.
others: [max_windows]events.Tracker = undefined,
others_len: u8 = 0,
/// The application's children as sent, by window (0 the main one), in
/// their order (`View.main_at`): what `ChildrenChanged` indexes count.
order: [max_windows + 1]u32 = undefined,
order_len: u8 = 0,
/// An add or remove of `order` was dropped (the bus not reading): the
/// next frame has clients read the application's children again.
order_stale: bool = false,
/// The first frame was sent: its windows were there from the start.
started: bool = false,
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
/// What screen readers asked the app to do (`takeRequests`).
requests: [max_requests]Asked = undefined,
request_count: u8 = 0,
/// A large text's characters read from the app (`View.source`), for the
/// call being answered.
fetched: [max_fetch]u8 = undefined,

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
/// Most requests (`Request`) waiting for the app: past them `DoAction`
/// says false and a value set fails, until the app takes them
/// (`takeRequests`, which `Ui.run` does after each poll).
pub const max_requests = 8;

/// What a screen reader asked the app to do, done through its input as
/// a user would (`Ui.run` takes them with `takeRequests`).
pub const Request = union(enum) {
    /// `DoAction`: a left click at this point, in pixels, as the debug
    /// server's: the pointer moved there, pressed and released.
    click: struct { x: f32, y: f32 },
    /// `GrabFocus`: the keyboard focus to this widget (`Frame.focus`).
    focus: Id,
    /// `CurrentValue` set: the widget (a slider, a number field) takes
    /// this value in the next frame (`Frame.requestedValue`).
    value: struct { id: Id, to: f64 },
};

/// A request and the window whose node it names (`View.window`).
pub const Asked = struct { window: u32 = 0, request: Request };

/// What every object path but the application's starts with.
pub const path_prefix = "/org/a11y/atspi/accessible/";
const null_path = "/org/a11y/atspi/null";
/// Where libatspi looks for a cache of the whole tree (Cache.xml).
const cache_path = "/org/a11y/atspi/cache";
const max_path = path_prefix.len + window_part + 16 + max_steps * 11;
/// Room for another window's part of a path: `<window>/`.
const window_part = 11;
const max_locale = 64;
/// How long `open` waits for each step: connecting to a bus (handshake
/// and Hello) or an answer from one.
const call_timeout_ms = 2000;

const accessible_iface = "org.a11y.atspi.Accessible";
const application_iface = "org.a11y.atspi.Application";
const component_iface = "org.a11y.atspi.Component";
const action_iface = "org.a11y.atspi.Action";
const text_iface = "org.a11y.atspi.Text";
const value_iface = "org.a11y.atspi.Value";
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
    /// Which window (`Ui.WindowId`'s number): 0 the main one, whose
    /// objects are at `window_path` and below `path_prefix`; another's
    /// at `<prefix><window>/window` and below `<prefix><window>/`.
    window: u32 = 0,
    /// The app's other windows, the application's children with this
    /// one (the main window's view only), at most `max_windows`.
    others: []const View = &.{},
    /// Where the main window stands among the application's children:
    /// after this many of `others` (#926: the lock surfaces first while
    /// the session is locked; past them all, at the end). Null: it isn't
    /// exported (#563: gone, or #925: never there), its paths unknown.
    main_at: ?u32 = 0,
    /// Where a large text's characters outside its node's window are
    /// read (`Ui.text_source`, #747); none: only the window.
    source: ?semantics.TextSource = null,
};

/// The most bytes of a large text read from the app at once
/// (`View.source`): a `GetText` over more is `TooBig`.
pub const max_fetch = 16 << 10;

/// Windows exported besides the main one: past them, none.
pub const max_windows = 16;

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
    for (b.others[0..b.others_len]) |*t| t.deinit(b.gpa);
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

/// The requests screen readers made since the last call, oldest first,
/// each with the window whose node it names; valid until the next `poll`.
pub fn takeRequests(b: *Bridge) []const Asked {
    defer b.request_count = 0;
    return b.requests[0..b.request_count];
}

/// Queues `r` for the app; false when `max_requests` already wait.
fn queue(b: *Bridge, window: u32, r: Request) bool {
    if (b.request_count == max_requests) return false;
    b.requests[b.request_count] = .{ .window = window, .request = r };
    b.request_count += 1;
    return true;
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
    if (!b.listening()) return false;
    if (b.order_stale and b.order_len > 0) return true; // the children read again
    if (b.tracker.pending) return true;
    for (b.others[0..b.others_len]) |t| if (t.pending) return true;
    return false;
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
    const shown = view.others[0..@min(view.others.len, max_windows)];
    // The application's children as they are now: the main window where
    // `main_at` puts it, if anywhere.
    var want: [max_windows + 1]u32 = undefined;
    var n: usize = 0;
    for (shown, 0..) |v, i| {
        if (view.main_at == @as(u32, @intCast(i))) {
            want[n] = 0;
            n += 1;
        }
        want[n] = v.window;
        n += 1;
    }
    if (view.main_at) |m| if (m >= shown.len) {
        want[n] = 0;
        n += 1;
    };
    var buf: [max_path]u8 = undefined;
    // The first frame's windows are there from the start, as its tree.
    const first = !b.started;
    b.started = true;
    // Windows losing the keyboard, staying or going, deactivated before
    // anything else: the old one's Deactivate before the new one's
    // Activate, as GTK sends them.
    for (b.order[0..b.order_len]) |win| {
        const now = if (win == 0) view.main_at != null and view.active else for (shown) |v| {
            if (v.window == win) break v.active;
        } else false;
        if (!now and !try b.deactivate(win, &buf)) return false;
    }
    // Windows gone: removed from the application, at their index.
    var k: usize = 0;
    while (k < b.order_len) {
        const win = b.order[k];
        if (std.mem.findScalar(u32, want[0..n], win) != null) {
            k += 1;
            continue;
        }
        if (!try b.sendRoot("remove", @intCast(k), pathIn(win, .window, &.{}, &buf).?)) return false;
        b.forget(win);
        std.mem.copyForwards(u32, b.order[k .. b.order_len - 1], b.order[k + 1 .. b.order_len]);
        b.order_len -= 1;
    }
    // Windows come at their place; one that moved is removed from its
    // old place and added at its new one.
    for (want[0..n], 0..) |win, i| {
        if (i < b.order_len and b.order[i] == win) continue;
        if (std.mem.findScalar(u32, b.order[0..b.order_len], win)) |j| {
            if (!try b.sendRoot("remove", @intCast(j), pathIn(win, .window, &.{}, &buf).?)) return false;
            std.mem.copyForwards(u32, b.order[j .. b.order_len - 1], b.order[j + 1 .. b.order_len]);
            b.order_len -= 1;
        } else if (win != 0) {
            b.others[b.others_len] = .{ .window = win };
            b.others_len += 1;
        }
        std.mem.copyBackwards(u32, b.order[i + 1 .. b.order_len + 1], b.order[i..b.order_len]);
        b.order[i] = win;
        b.order_len += 1;
        if (!first and !try b.sendRoot("add", @intCast(i), pathIn(win, .window, &.{}, &buf).?)) return false;
    }
    // One dropped: an add at -1 has libatspi drop the application's
    // children from its cache, so they're read again.
    if (b.order_stale and n > 0) {
        b.order_stale = false;
        if (!try b.sendRoot("add", -1, pathIn(want[0], .window, &.{}, &buf).?)) return false;
    }
    if (view.main_at != null and !try b.sendTree(&b.tracker, view)) return false;
    for (shown) |v| if (!try b.sendTree(b.trackerOf(v.window).?, v)) return false;
    return b.conn.wantsWrite() or b.waiting();
}

/// The tree sent for window `win` (0 the main one), if any.
fn trackerOf(b: *Bridge, win: u32) ?*events.Tracker {
    if (win == 0) return &b.tracker;
    for (b.others[0..b.others_len]) |*t| if (t.window == win) return t;
    return null;
}

/// Forgets the tree sent for window `win`: taken away, it is new when
/// it comes back.
fn forget(b: *Bridge, win: u32) void {
    const t = b.trackerOf(win) orelse return;
    t.deinit(b.gpa);
    if (win == 0) {
        b.tracker = .{};
        return;
    }
    t.* = b.others[b.others_len - 1];
    b.others_len -= 1;
}

/// The application's child `path` added or removed at `index`; false
/// once the bus is gone.
fn sendRoot(b: *Bridge, detail: []const u8, index: i32, path: []const u8) error{OutOfMemory}!bool {
    if (!b.listening()) return true;
    b.emit(.{ .kind = .children, .path = root_path, .detail = detail, .detail1 = index, .data = .{ .child = path } }) catch |err| switch (err) {
        error.OutOfMemory, error.Disconnected => return b.lose(err),
        else => {
            log.debug("an event dropped: {t}", .{err});
            b.order_stale = true;
        },
    };
    return true;
}

/// Window `win`'s deactivation, if it was sent active: `active` 0 and
/// `Window:Deactivate`, and its tree as sent no longer active, so its
/// diff doesn't send them again. False once the bus is gone.
fn deactivate(b: *Bridge, win: u32, buf: *[max_path]u8) error{OutOfMemory}!bool {
    const t = b.trackerOf(win) orelse return true;
    if (!t.prev.active) return true;
    t.prev.active = false;
    if (!b.listening()) return true;
    const path = pathIn(win, .window, &.{}, buf).?;
    for ([_]events.Event{
        .{ .kind = .state, .path = path, .detail = "active", .detail1 = 0 },
        .{ .kind = .deactivate, .path = path },
    }) |e| b.emit(e) catch |err| switch (err) {
        error.OutOfMemory, error.Disconnected => return b.lose(err),
        else => {
            log.debug("an event dropped: {t}", .{err});
            break;
        },
    };
    return true;
}

/// Diffs one window's tree with what was sent and sends the events; false
/// once the bus is gone.
fn sendTree(b: *Bridge, t: *events.Tracker, view: View) error{OutOfMemory}!bool {
    b.changes.clearRetainingCapacity();
    try t.diff(b.gpa, view.nodes, view.active, &b.changes);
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
        error.Disconnected => {
            _ = try b.lose(e);
            return false;
        },
        else => {},
    };
    return true;
}

/// Sends `e` as a `(siiva{sv})` signal: GTK's arguments, no properties.
fn emit(b: *Bridge, e: events.Event) Connection.Error!void {
    b.body.clearRetainingCapacity();
    var w: wire.Writer = .init(b.gpa, &b.body);
    try w.string(e.detail);
    try w.int32(e.detail1);
    try w.int32(e.detail2);
    switch (e.data) {
        .child => |child| {
            try w.variant("(so)");
            try w.structure();
            try w.string(b.conn.uniqueName());
            try w.objectPath(child);
        },
        .text => |t| {
            try w.variant("s");
            try w.string(try b.validated(t));
        },
        .int => |n| {
            try w.variant("i");
            try w.int32(n);
        },
        .number => |x| {
            try w.variant("d");
            try w.double(finite(x)); // as CurrentValue reads it
        },
    }
    try w.endArray(try w.beginArray('{'));
    const iface: []const u8, const member: []const u8 = switch (e.kind) {
        .state => .{ "org.a11y.atspi.Event.Object", "StateChanged" },
        .property => .{ "org.a11y.atspi.Event.Object", "PropertyChange" },
        .children => .{ "org.a11y.atspi.Event.Object", "ChildrenChanged" },
        .text_changed => .{ "org.a11y.atspi.Event.Object", "TextChanged" },
        .caret_moved => .{ "org.a11y.atspi.Event.Object", "TextCaretMoved" },
        .selection_changed => .{ "org.a11y.atspi.Event.Object", "TextSelectionChanged" },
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
    /// The call's window: the main one, or the other one it is in.
    window,
    /// Another window as the application's child, by its index in the
    /// main window's `View.others`; only as a child or reference, a call
    /// in it is `window` in its own view.
    other: u32,
    /// A node of the tree, by index.
    node: u32,
};

/// Where the objects of window `win` start: `path_prefix`, then
/// `<win>/` for a window other than the main one.
fn prefixOf(win: u32, buf: *[path_prefix.len + window_part]u8) []const u8 {
    if (win == 0) return path_prefix;
    // Fits: a u32 has at most 10 digits.
    return std.fmt.bufPrint(buf, path_prefix ++ "{d}/", .{win}) catch unreachable;
}

/// What a call's path names: the window it is in and the object there.
const Found = struct { view: View, obj: Object };

/// The object at `path` among the windows of `main` (its own and its
/// `others`), or null.
fn find(path: []const u8, main: View) ?Found {
    if (!std.mem.startsWith(u8, path, path_prefix)) return null;
    const rest = path[path_prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse {
        const obj = resolve(path, main.nodes) orelse return null;
        // The main window not exported: only the application is here.
        if (main.main_at == null and obj != .root) return null;
        return .{ .view = main, .obj = obj };
    };
    const win = std.fmt.parseInt(u32, rest[0..slash], 10) catch return null;
    if (win == 0 or rest[0] == '0' or rest[0] == '+') return null; // one name per window
    for (main.others[0..@min(main.others.len, max_windows)]) |v| if (v.window == win) {
        var buf: [path_prefix.len + window_part]u8 = undefined;
        const prefix = prefixOf(win, &buf);
        const obj = resolveIn(path, prefix, win, v.nodes) orelse return null;
        if (obj == .root) return null;
        return .{ .view = v, .obj = obj };
    };
    return null;
}

/// The object at `path` in `nodes`, or null if there's none (any more).
fn resolve(path: []const u8, nodes: []const semantics.Node) ?Object {
    return resolveIn(path, path_prefix, 0, nodes);
}

/// `resolve` in window `win`, whose objects start with `prefix`.
fn resolveIn(path: []const u8, prefix: []const u8, win: u32, nodes: []const semantics.Node) ?Object {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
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
    const canonical = pathIn(win, .{ .node = node }, nodes, &buf) orelse return null;
    return if (std.mem.eql(u8, canonical, path)) .{ .node = node } else null;
}

/// The path of `obj`, in `buf`; null for an id-less node more than
/// `max_steps` steps below its nearest id.
fn pathOf(obj: Object, nodes: []const semantics.Node, buf: *[max_path]u8) ?[]const u8 {
    return pathIn(0, obj, nodes, buf);
}

/// `pathOf` in window `win` (`View.window`); `.other` has none here
/// (`Call.ref` writes it).
fn pathIn(win: u32, obj: Object, nodes: []const semantics.Node, buf: *[max_path]u8) ?[]const u8 {
    const i = switch (obj) {
        .root => return root_path,
        .window => {
            if (win == 0) return window_path;
            var w: std.Io.Writer = .fixed(buf);
            w.print(path_prefix ++ "{d}/window", .{win}) catch unreachable; // fits
            return w.buffered();
        },
        .other => return null,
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
    var pre: [path_prefix.len + window_part]u8 = undefined;
    w.writeAll(prefixOf(win, &pre)) catch unreachable;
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
    /// The application's: `others` windows and the main one after
    /// `main_at` of them (null: not there).
    app: bool = false,
    others: u32 = 0,
    main_at: ?u32 = 0,
    slot: u32 = 0,
    /// Children seen so far, all of them: the next one's index.
    raw: u32 = 0,
    /// The index among all the children of the last node given.
    last_raw: u32 = 0,

    fn of(obj: Object, nodes: []const semantics.Node) Kids {
        return switch (obj) {
            .root => .{ .nodes = &.{}, .parent = null, .at = 0, .app = true },
            .window => .{ .nodes = nodes, .parent = null, .at = 0 },
            .other => .{ .nodes = &.{}, .parent = null, .at = 0 }, // its calls are `window`s
            .node => |i| .{ .nodes = nodes, .parent = i, .at = i + 1 },
        };
    }

    fn next(k: *Kids) ?Object {
        if (k.app) {
            const at = k.slot;
            if (at == k.others + @intFromBool(k.main_at != null)) return null;
            k.slot += 1;
            const m = k.main_at orelse return .{ .other = at };
            if (at == m) return .window;
            return .{ .other = if (at > m) at - 1 else at };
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
        .window, .other => return .root,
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

/// Each relation a node has, with its AT-SPI type (`AtspiRelationType`,
/// atspi-constants.h) and the type of its reverse.
const relation_types = [_]struct { semantics.Relation, u32, u32 }{
    .{ .labelled_by, 2, 1 }, // LABELLED_BY, LABEL_FOR
    .{ .described_by, 18, 17 }, // DESCRIBED_BY, DESCRIPTION_FOR
    .{ .controls, 3, 4 }, // CONTROLLER_FOR, CONTROLLED_BY
};

/// The first node with id `id`; null for none.
fn nodeWithId(nodes: []const semantics.Node, id: Id) ?u32 {
    for (nodes, 0..) |n, i| if (n.id == id) return @intCast(i);
    return null;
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
    const found = find(path, view) orelse {
        var text: [max_path + 64]u8 = undefined;
        const message = std.fmt.bufPrint(&text, "Object does not exist at path “{s}”", .{path}) catch "Object does not exist";
        return b.conn.replyError(m, "org.freedesktop.DBus.Error.UnknownMethod", message);
    };
    b.body.clearRetainingCapacity();
    var c: Call = .{ .b = b, .view = found.view, .main = view, .obj = found.obj, .args = m.reader(), .sig = f.signature, .w = .init(b.gpa, &b.body) };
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
    /// The window the object is in.
    view: View,
    /// The main window's, with the others: the application's children.
    main: View,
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
        if (c.has(.application) and (any or eql(iface, application_iface))) if (try c.application(member)) |out| return out;
        if (c.has(.component) and (any or eql(iface, component_iface))) if (try c.component(member)) |out| return out;
        if (c.has(.action) and (any or eql(iface, action_iface))) if (try c.action(member)) |out| return out;
        if (c.has(.text) and (any or eql(iface, text_iface))) if (try c.textMethod(member)) |out| return out;
        if (any or eql(iface, properties_iface)) if (try c.properties(member)) |out| return out;
        if ((any or eql(iface, introspectable_iface)) and eql(member, "Introspect")) {
            try c.expect("");
            var buf: [1024]u8 = undefined;
            var xml: std.Io.Writer = .fixed(&buf);
            // Fits: the head, six interfaces and the tail are under 1 KiB.
            xml.writeAll(introspect_head) catch unreachable;
            for (std.enums.values(Iface)[1..]) |i| if (c.has(i)) xml.print("  <interface name=\"{s}\"/>\n", .{i.name()}) catch unreachable;
            xml.writeAll(introspect_tail) catch unreachable;
            try c.w.string(xml.buffered());
            return "s";
        }
        return error.Unhandled;
    }

    /// The node answered for; null for the application and the window.
    fn asNode(c: *const Call) ?semantics.Node {
        return if (c.obj == .node) c.view.nodes[c.obj.node] else null;
    }

    /// Whether the object has interface `i`: the application its own,
    /// the window and every node Component, a node the Action, Text and
    /// Value its role and range give it.
    fn has(c: *const Call, i: Iface) bool {
        const n = c.asNode() orelse return switch (i) {
            .accessible => true,
            .application => c.obj == .root,
            .component => c.obj == .window,
            .action, .text, .value => false,
        };
        return switch (i) {
            .accessible, .component => true,
            .application => false,
            .action => roles.actionOfNode(n) != null,
            .text => atspi_text.hasTextNode(n),
            .value => n.range != null,
        };
    }

    fn accessible(c: *Call, member: []const u8) CallError!?[]const u8 {
        const nodes = c.view.nodes;
        if (eql(member, "GetChildAtIndex")) {
            try c.expect("i");
            const index = try c.args.int32();
            var kids = c.childrenOf(c.obj);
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
            var pre: [path_prefix.len + window_part]u8 = undefined;
            const base: []const u8 = switch (c.obj) {
                .root, .other => "",
                .window => std.fmt.bufPrint(&buf, "{s}x", .{prefixOf(c.view.window, &pre)}) catch unreachable, // fits
                .node => pathIn(c.view.window, c.obj, nodes, &buf).?, // it resolved
            };
            var kids = c.childrenOf(c.obj);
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
            const a = try c.w.beginArray('(');
            if (c.obj == .node) try c.relations(c.obj.node);
            try c.w.endArray(a);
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
            // A value in words (aria-valuetext), as GTK gives it: Orca
            // reads this before Value's Text, so a bar with no range (of
            // unknown length) is read too.
            // Only a progress bar's (`ProgressOptions.value_text`, else
            // its percent): a slider's or a number field's value is its
            // number or its typed text, not words for it.
            if (c.asNode()) |n| if (n.value.len > 0 and n.role == .progressbar) {
                try c.w.structure();
                try c.w.string("valuetext");
                try c.text(n.value);
            };
            // A heading's level (aria-level), as GTK gives it: Orca's
            // 1 to 6 keys walk headings of that level.
            if (c.asNode()) |n| if (n.role == .heading and n.level > 0) {
                try c.w.structure();
                try c.w.string("level");
                var lb: [3]u8 = undefined;
                try c.w.string(std.fmt.bufPrint(&lb, "{d}", .{n.level}) catch unreachable);
            };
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
            for (std.enums.values(Iface)) |i| if (c.has(i)) try c.w.string(i.name());
            try c.w.endArray(a);
            return "as";
        }
        return null;
    }

    /// Writes node `i`'s relations, `(ua(so))` each, as GTK names them
    /// (gtkatspicontext.c, `collect_relations`): what it points at (its
    /// `labelled_by`, `described_by`, `controls`), then the reverse of
    /// what points at it (label for, description for, controlled by).
    /// A target no node has is left out. Linear in the nodes, for many
    /// id-less sources under one parent too (their paths are the
    /// parent's plus an index counted on from the last one's).
    fn relations(c: *Call, i: u32) CallError!void {
        const nodes = c.view.nodes;
        const n = nodes[i];
        inline for (relation_types) |rt| {
            const to = @field(n, @tagName(rt[0]));
            if (to != .none) if (nodeWithId(nodes, to)) |j| {
                try c.w.structure();
                try c.w.uint32(rt[1]);
                const a = try c.w.beginArray('(');
                try c.ref(.{ .node = j });
                try c.w.endArray(a);
            };
        }
        if (n.id == .none) return;
        inline for (relation_types) |rt| {
            const field = @tagName(rt[0]);
            const any = for (nodes) |m| {
                if (@field(m, field) == n.id) break true;
            } else false;
            if (any) {
                try c.w.structure();
                try c.w.uint32(rt[2]);
                const a = try c.w.beginArray('(');
                // The last id-less source's parent, path, index and node.
                var last: ?struct { parent: ?u32, base: [max_path]u8, base_len: usize, raw: u32, at: u32 } = null;
                for (nodes, 0..) |m, jj| if (@field(m, field) == n.id and exported(nodes, @intCast(jj))) {
                    const j: u32 = @intCast(jj);
                    if (m.id != .none) {
                        try c.ref(.{ .node = j });
                    } else {
                        if (last != null and last.?.parent == m.parent) {
                            const l = &last.?;
                            var k = l.at + 1;
                            l.raw += 1;
                            while (k < j) : (k += 1) {
                                if (builtin.is_test) test_scanned += 1;
                                if (nodes[k].parent == m.parent) l.raw += 1;
                            }
                            l.at = j;
                        } else {
                            last = .{ .parent = m.parent, .base = undefined, .base_len = 0, .raw = rawIndex(nodes, j), .at = j };
                            const l = &last.?;
                            // A parent of an exported node is exported.
                            var pre: [path_prefix.len + window_part]u8 = undefined;
                            const base: []const u8 = if (m.parent) |p| pathIn(c.view.window, .{ .node = p }, nodes, &l.base).? else std.fmt.bufPrint(&l.base, "{s}x", .{prefixOf(c.view.window, &pre)}) catch unreachable;

                            l.base_len = base.len;
                        }
                        try c.refAt(.{ .node = j }, last.?.base[0..last.?.base_len], last.?.raw);
                    }
                    if (c.w.out.items.len > max_reply) return c.tooBig();
                };
                try c.w.endArray(a);
            }
        }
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
            // A focusable widget with an id; the app moves the focus
            // (`Request.focus`) before its next frame.
            // ponytail: true once asked: a widget that takes no focus
            // after all (a number field's frame, its field does) stays
            // unfocused without a word.
            const n = c.asNode();
            const ok = n != null and n.?.id != .none and !n.?.state.disabled and c.states().has(.focusable) and c.b.queue(c.view.window, .{ .focus = n.?.id });
            try c.w.boolean(ok);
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
                .action => &.{"NActions"},
                .text => &.{ "CharacterCount", "CaretOffset" },
                .value => &.{ "MinimumValue", "MaximumValue", "MinimumIncrement", "CurrentValue", "Text" },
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
            if (iface == .value and eql(name, "CurrentValue")) return try c.setValue(&value);
            // Known but read-only, or unknown: Get says which.
            if (!try c.property(iface, name)) return c.unknownProperty();
            c.why = "The property is read-only";
            return error.PropertyReadOnly;
        }
        return null;
    }

    const Iface = enum {
        accessible,
        application,
        component,
        action,
        text,
        value,

        fn name(i: Iface) []const u8 {
            return switch (i) {
                .accessible => accessible_iface,
                .application => application_iface,
                .component => component_iface,
                .action => action_iface,
                .text => text_iface,
                .value => value_iface,
            };
        }
    };

    /// The interface named by the next argument, if `obj` has it.
    fn interfaceArg(c: *Call) CallError!Iface {
        const name = try c.args.string();
        for (std.enums.values(Iface)) |i| if (eql(name, i.name()) and c.has(i)) return i;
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
            .action => {
                if (!eql(name, "NActions")) return false;
                try c.w.variant("i");
                try c.w.int32(1);
                return true;
            },
            .text => c.textProperty(name),
            .value => c.valueProperty(name),
        };
    }

    // Action: one per node that has it (`roles.actionOfNode`), a click.

    fn action(c: *Call, member: []const u8) CallError!?[]const u8 {
        const a = roles.actionOfNode(c.asNode().?).?; // `has(.action)`
        var buf: [max_binding]u8 = undefined;
        const binding = keyBinding(c.asNode().?.shortcut, &buf);
        if (eql(member, "GetNActions")) {
            try c.expect("");
            try c.w.int32(1);
            return "i";
        }
        if (eql(member, "GetActions")) {
            try c.expect("");
            const list = try c.w.beginArray('(');
            try c.w.structure();
            try c.w.string(a.localized);
            try c.w.string(a.description);
            try c.w.string(binding);
            try c.w.endArray(list);
            return "a(sss)";
        }
        const which: ?[]const u8 = if (eql(member, "GetName"))
            a.name
        else if (eql(member, "GetLocalizedName"))
            a.localized
        else if (eql(member, "GetDescription"))
            a.description
        else if (eql(member, "GetKeyBinding"))
            binding
        else
            null;
        if (which == null and !eql(member, "DoAction")) return null;
        try c.expect("i");
        if (try c.args.int32() != 0) {
            c.why = "No action with that index";
            return error.InvalidArgs;
        }
        if (which) |s| {
            try c.w.string(s);
            return "s";
        }
        try c.w.boolean(c.click());
        return "b";
    }

    /// Asks the app for a click at the node's centre (`Request.click`):
    /// what a user's click does, it does, through the app's input. False
    /// when it can't be: the node is disabled, out of view, or something
    /// else is on top there, or `max_requests` wait.
    // ponytail: a click, not the widget's own activation: a widget under
    // something that lets clicks through to it but isn't in the tree (a
    // modal's backdrop) takes no click and DoAction still says true. The
    // pointer stays where it clicked until the user moves it (hover).
    fn click(c: *Call) bool {
        const i = c.obj.node;
        const nodes = c.view.nodes;
        const n = nodes[i];
        if (n.state.disabled or n.state.clipped) return false;
        // A node half scrolled out: the centre of what shows (#831).
        const r = n.shown orelse n.bounds;
        const x = r.x + r.w / 2;
        const y = r.y + r.h / 2;
        const w: f32 = @floatFromInt(c.view.width);
        const h: f32 = @floatFromInt(c.view.height);
        if (!(x >= 0 and y >= 0 and x < w and y < h)) return false; // NaN too
        // What is on top at the centre is the node or a node within it.
        var top = c.*;
        top.obj = .window;
        var at = (top.atPoint(c.logical(x), c.logical(y)) orelse return false).node;
        while (at != i) at = nodes[at].parent orelse return false;
        return c.b.queue(c.view.window, .{ .click = .{ .x = x, .y = y } });
    }

    // Text: what `atspi_text.of` gives, offsets in characters.

    fn textMethod(c: *Call, member: []const u8) CallError!?[]const u8 {
        const n = c.asNode().?; // `has(.text)`
        if (n.window) |w| if (try c.windowMethod(n, w, member)) |sig| return sig;
        const t = atspi_text.of(n);
        if (eql(member, "GetText")) {
            try c.expect("ii");
            const from = try c.offset(try c.args.int32());
            const end = try c.args.int32();
            // -1 (any negative) is the end, as GTK takes it.
            const to: usize = if (end < 0) std.math.maxInt(usize) else @intCast(end);
            const r = if (to < from) [2]usize{ 0, 0 } else atspi_text.span(t, from, to) orelse return c.pastEnd();
            if (r[1] - r[0] > max_reply) return c.tooBig();
            try c.text(t[r[0]..r[1]]);
            return "s";
        }
        if (eql(member, "GetCaretOffset")) {
            try c.expect("");
            try c.w.int32(caretOffset(n));
            return "i";
        }
        if (eql(member, "GetNSelections")) {
            try c.expect("");
            try c.w.int32(@intFromBool(selection(n) != null));
            return "i";
        }
        if (eql(member, "GetSelection")) {
            try c.expect("i");
            const k = try c.args.int32();
            const sel = selection(n) orelse return c.noSelection();
            if (k != 0) return c.noSelection();
            try c.w.int32(sel[0]);
            try c.w.int32(sel[1]);
            return "ii";
        }
        if (eql(member, "GetStringAtOffset")) {
            try c.expect("iu");
            const at = atspi_text.byteOf(t, try c.offset(try c.args.int32())) orelse return c.pastEnd();
            const g = std.enums.fromInt(atspi_text.Granularity, try c.args.uint32()) orelse {
                c.why = "Not a known granularity";
                return error.InvalidArgs;
            };
            const r = atspi_text.at(t, at, g);
            if (r[1] - r[0] > max_reply) return c.tooBig();
            const start = atspi_text.charsTo(t, r[0]);
            try c.text(t[r[0]..r[1]]);
            try c.w.int32(int32(start));
            try c.w.int32(int32(start + atspi_text.count(t[r[0]..r[1]])));
            return "sii";
        }
        if (eql(member, "GetCharacterAtOffset")) {
            try c.expect("i");
            const at = atspi_text.byteOf(t, try c.offset(try c.args.int32())) orelse return c.pastEnd();
            try c.w.int32(if (at < t.len) atspi_text.codePoint(t, at) else 0);
            return "i";
        }
        // ponytail: the bridge has the node, not its laid out text, so a
        // character's extents are the node's: hit testing on the run
        // (`text/hit.zig`) would place each, if the tree kept runs.
        if (eql(member, "GetCharacterExtents")) {
            try c.expect("iu");
            _ = atspi_text.byteOf(t, try c.offset(try c.args.int32())) orelse return c.pastEnd();
            try c.writeExtents(try c.args.uint32());
            return "iiii";
        }
        if (eql(member, "GetRangeExtents")) {
            try c.expect("iiu");
            for (0..2) |_| _ = atspi_text.byteOf(t, try c.offset(try c.args.int32())) orelse return c.pastEnd();
            try c.writeExtents(try c.args.uint32());
            return "iiii";
        }
        return null;
    }

    /// Text of a large text's node (#747): offsets in the whole, read
    /// from its window, else from the app (`View.source`). Null for the
    /// methods that need no text (the caret, selections): `textMethod`'s,
    /// through `caretOffset` and `selection`.
    fn windowMethod(c: *Call, n: semantics.Node, w: semantics.TextWindow, member: []const u8) CallError!?[]const u8 {
        if (eql(member, "GetText")) {
            try c.expect("ii");
            const from = try c.offset(try c.args.int32());
            const end = try c.args.int32();
            const to = if (end < 0) w.total else @min(@as(usize, @intCast(end)), w.total);
            if (from > w.total) return c.pastEnd();
            if (to <= from) {
                try c.text("");
                return "s";
            }
            if (to - from > max_fetch) return c.tooBig();
            try c.text(c.wholeText(n, w, from, to) orelse return c.unavailable());
            return "s";
        }
        if (eql(member, "GetStringAtOffset")) {
            try c.expect("iu");
            const off = try c.offset(try c.args.int32());
            const g = std.enums.fromInt(atspi_text.Granularity, try c.args.uint32()) orelse {
                c.why = "Not a known granularity";
                return error.InvalidArgs;
            };
            if (off > w.total) return c.pastEnd();
            // The window (its end only at the text's), or as much around
            // the offset as is read at once.
            const len = atspi_text.count(n.value);
            const reach = max_fetch / 8; // characters each way: 4 bytes each at most
            var base: usize = w.start;
            var t: []const u8 = n.value;
            const around = off < w.start or off > w.start + len or (off == w.start + len and off < w.total);
            if (around) {
                base = off -| reach;
                t = c.wholeText(n, w, base, @min(off + reach, w.total)) orelse return c.unavailable();
            }
            var at = atspi_text.byteOf(t, off - base) orelse return c.unavailable();
            var r = atspi_text.at(t, at, g);
            // A piece reaching the edge of what was read may go on past
            // it: read around it again, and past that, refuse.
            if (!whole(t, r, base, w.total, g)) {
                if (around) return c.tooBig();
                base = off -| reach;
                t = c.wholeText(n, w, base, @min(off + reach, w.total)) orelse return c.unavailable();
                at = atspi_text.byteOf(t, off - base) orelse return c.unavailable();
                r = atspi_text.at(t, at, g);
                if (!whole(t, r, base, w.total, g)) return c.tooBig();
            }
            const start = base + atspi_text.charsTo(t, r[0]);
            try c.text(t[r[0]..r[1]]);
            try c.w.int32(int32(start));
            try c.w.int32(int32(start + atspi_text.count(t[r[0]..r[1]])));
            return "sii";
        }
        if (eql(member, "GetCharacterAtOffset")) {
            try c.expect("i");
            const off = try c.offset(try c.args.int32());
            if (off > w.total) return c.pastEnd();
            const t = if (off == w.total) "" else c.wholeText(n, w, off, off + 1) orelse return c.unavailable();
            try c.w.int32(if (t.len > 0) atspi_text.codePoint(t, 0) else 0);
            return "i";
        }
        if (eql(member, "GetCharacterExtents")) {
            try c.expect("iu");
            if (try c.offset(try c.args.int32()) > w.total) return c.pastEnd();
            try c.writeExtents(try c.args.uint32());
            return "iiii";
        }
        if (eql(member, "GetRangeExtents")) {
            try c.expect("iiu");
            for (0..2) |_| if (try c.offset(try c.args.int32()) > w.total) return c.pastEnd();
            try c.writeExtents(try c.args.uint32());
            return "iiii";
        }
        return null;
    }

    /// Whether piece `r` of `t` (characters from `base` of a text
    /// `total` long) has both its ends inside `t`, or at the text's.
    fn whole(t: []const u8, r: [2]usize, base: usize, total: usize, g: atspi_text.Granularity) bool {
        if (g == .char) return true;
        const starts = r[0] > 0 or base == 0;
        const ends = r[1] < t.len or base + atspi_text.count(t) >= total;
        return starts and ends;
    }

    /// Characters `from` to `to` of a large text: from its window when
    /// within it, else read from the app into `fetched`; null when
    /// neither has them.
    fn wholeText(c: *Call, n: semantics.Node, w: semantics.TextWindow, from: usize, to: usize) ?[]const u8 {
        if (from >= w.start) if (atspi_text.span(n.value, from - w.start, to - w.start)) |r| {
            if (to - w.start <= atspi_text.count(n.value)) return n.value[r[0]..r[1]];
        };
        const src = c.view.source orelse return null;
        const out: []u8 = &c.b.fetched;
        const got = src.read(src.ctx, c.view.window, n.id, @intCast(from), @intCast(to), out) orelse return null;
        // Only what it wrote into `out`.
        if (got.len > out.len or (got.len > 0 and got.ptr != out.ptr)) return null;
        return got;
    }

    fn unavailable(c: *Call) CallError {
        c.why = "That part of the text isn't available";
        return error.InvalidArgs;
    }

    fn textProperty(c: *Call, name: []const u8) CallError!bool {
        const n = c.asNode().?; // `has(.text)`
        const v = if (eql(name, "CharacterCount"))
            int32(if (n.window) |w| w.total else atspi_text.count(atspi_text.of(n)))
        else if (eql(name, "CaretOffset"))
            caretOffset(n)
        else
            return false;
        try c.w.variant("i");
        try c.w.int32(v);
        return true;
    }

    /// A character offset from the bus: not negative.
    fn offset(c: *Call, k: i32) CallError!usize {
        if (k >= 0) return @intCast(k);
        c.why = "A negative offset";
        return error.InvalidArgs;
    }

    fn pastEnd(c: *Call) CallError {
        c.why = "The offset is past the text";
        return error.InvalidArgs;
    }

    fn noSelection(c: *Call) CallError {
        c.why = "No selection with that index";
        return error.InvalidArgs;
    }

    /// Writes the node's extents in `coord_type` (`GetExtents`).
    fn writeExtents(c: *Call, coord_type: u32) CallError!void {
        const o = try c.origin(coord_type);
        const e = c.extents(c.obj);
        for ([_]i32{ e.x -| o[0], e.y -| o[1], e.w, e.h }) |v| try c.w.int32(v);
    }

    // Value: the node's `range`.

    fn valueProperty(c: *Call, name: []const u8) CallError!bool {
        const n = c.asNode().?;
        const r = n.range.?; // `has(.value)`
        if (eql(name, "Text")) {
            try c.w.variant("s");
            try c.text(n.value);
            return true;
        }
        const v = if (eql(name, "MinimumValue"))
            r.min
        else if (eql(name, "MaximumValue"))
            r.max
        else if (eql(name, "MinimumIncrement"))
            r.step
        else if (eql(name, "CurrentValue"))
            r.value
        else
            return false;
        try c.w.variant("d");
        try c.w.double(finite(v));
        return true;
    }

    /// `CurrentValue` set to `value`: a slider's or a number field's
    /// value, through the app (`Request.value`); the rest are read-only.
    // ponytail: scrollbars and progress bars are read-only; a scrollbar
    // could take a value request as sliders do.
    fn setValue(c: *Call, value: *wire.Reader) CallError![]const u8 {
        if (value.peek() != 'd') {
            c.why = "CurrentValue is a double";
            return error.InvalidArgs;
        }
        const to = try value.double();
        if (!std.math.isFinite(to)) {
            c.why = "Not a number";
            return error.InvalidArgs;
        }
        const n = c.asNode().?;
        if ((n.role != .slider and n.role != .spinbutton) or n.id == .none or n.state.disabled) {
            c.why = "The value is read-only";
            return error.PropertyReadOnly;
        }
        if (!c.b.queue(c.view.window, .{ .value = .{ .id = n.id, .to = to } })) {
            c.why = "Too many requests are waiting";
            return error.TooBig;
        }
        return "";
    }

    fn accessibleProperty(c: *Call, name: []const u8) CallError!bool {
        const nodes = c.view.nodes;
        const node = c.asNode();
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
            var kids = c.childrenOf(c.obj);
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
        const path = switch (obj) {
            .other => |k| pathIn(c.main.others[k].window, .window, &.{}, &buf).?,
            else => pathIn(c.view.window, obj, c.view.nodes, &buf).?,
        };
        try c.w.objectPath(path);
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
            .window, .other => .frame,
            .node => |i| roles.of(c.view.nodes[i].role),
        };
    }

    fn states(c: *const Call) roles.States {
        switch (c.obj) {
            .root, .other => return .{}, // as GTK: none; `other` isn't a call's
            .window => {
                var set: roles.States = .{};
                for ([_]roles.State{ .enabled, .sensitive, .visible, .showing, .resizable }) |s| set.add(s);
                if (c.view.active) set.add(.active);
                return set;
            },
            .node => |i| {
                const n = c.view.nodes[i];
                return roles.nodeStates(n);
            },
        }
    }

    fn indexInParent(c: *const Call) i32 {
        // A window: its place among the application's children.
        if (c.obj == .window) {
            var kids = c.childrenOf(.root);
            var k: i32 = 0;
            while (kids.next()) |kid| : (k += 1) {
                const win = if (kid == .other) c.main.others[kid.other].window else 0;
                if (win == c.view.window) return k;
            }
            return -1;
        }
        const parent = parentOf(c.obj, c.view.nodes) orelse return -1;
        var kids = c.childrenOf(parent);
        var k: i32 = 0;
        while (kids.next()) |kid| : (k += 1) {
            if (std.meta.eql(kid, c.obj)) return k;
        }
        return -1;
    }

    /// `obj`'s extents in logical pixels, relative to the window.
    fn extents(c: *const Call, obj: Object) Box {
        return switch (obj) {
            .root, .window, .other => .{ .x = 0, .y = 0, .w = c.logical(@floatFromInt(c.view.width)), .h = c.logical(@floatFromInt(c.view.height)) },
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

    /// `obj`'s children: the application's are every window.
    fn childrenOf(c: *const Call, obj: Object) Kids {
        var k: Kids = .of(obj, c.view.nodes);
        if (obj == .root) {
            k.others = @intCast(@min(c.main.others.len, max_windows));
            k.main_at = if (c.main.main_at) |m| @min(m, k.others) else null;
        }
        return k;
    }

    /// The deepest, topmost node under `obj` at (x, y) in window
    /// coordinates: of the highest layer, then the last in build order,
    /// which draws over the ones before it in its layer.
    fn atPoint(c: *const Call, x: i32, y: i32) ?Object {
        const nodes = c.view.nodes;
        var start: usize = 0;
        var depth: ?u16 = null;
        switch (c.obj) {
            // ponytail: the main window; Wayland tells no window's place
            // on the screen, so a point there can't pick another.
            .root => return .window,
            .other => return null,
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
            // A node half scrolled out: only its shown part (#831).
            const in_shown = if (n.shown) |r| (Box{ .x = c.logical(r.x), .y = c.logical(r.y), .w = c.logical(r.w), .h = c.logical(r.h) }).contains(x, y) else true;
            if (n.layer >= top and !n.state.clipped and in_shown and exported(nodes, @intCast(j)) and c.extents(obj).contains(x, y)) {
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

/// A caret's offset in characters: a field's, else 0 (a label's).
fn caretOffset(n: semantics.Node) i32 {
    if (n.window) |w| return int32(w.caret);
    const cr = n.caret orelse return 0;
    return int32(atspi_text.charsTo(atspi_text.of(n), cr.at));
}

/// What's selected in a field, in characters; null when nothing is.
fn selection(n: semantics.Node) ?[2]i32 {
    if (n.window) |w| return if (w.caret == w.anchor) null else .{ int32(@min(w.caret, w.anchor)), int32(@max(w.caret, w.anchor)) };
    const cr = n.caret orelse return null;
    if (cr.at == cr.anchor) return null;
    const t = atspi_text.of(n);
    return .{ int32(atspi_text.charsTo(t, @min(cr.at, cr.anchor))), int32(atspi_text.charsTo(t, @max(cr.at, cr.anchor))) };
}

fn int32(n: usize) i32 {
    return @intCast(@min(n, std.math.maxInt(i32)));
}

/// `v`, or the nearest finite double: what clients can do sums with.
fn finite(v: f64) f64 {
    if (std.math.isNan(v)) return 0;
    return std.math.clamp(v, -std.math.floatMax(f64), std.math.floatMax(f64));
}

/// Longest key binding sent (`keyBinding`).
const max_binding = 128;

/// A node's shortcut ("Ctrl+Shift+S", as menus show it) as AT-SPI's
/// Action.GetKeyBinding gives it, the way ATK and GTK did: mnemonic,
/// path and accelerator joined by ';', the accelerator in GTK's syntax
/// ("<Control><Shift>s", keys by keysym name: "Page_Down", "equal"),
/// which Orca reads out. No mnemonic or path:
/// ";;<Control><Shift>s". Empty for no shortcut.
// ponytail: a shortcut whose binding is over `max_binding` bytes is sent
// as none; app shortcuts are a few words.
fn keyBinding(shortcut: []const u8, buf: *[max_binding]u8) []const u8 {
    if (shortcut.len == 0) return "";
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(";;") catch return "";
    var rest = shortcut;
    const mods = [_][2][]const u8{ .{ "Ctrl+", "<Control>" }, .{ "Shift+", "<Shift>" }, .{ "Alt+", "<Alt>" }, .{ "Super+", "<Super>" } };
    outer: while (true) {
        for (mods) |m| if (rest.len > m[0].len and std.mem.startsWith(u8, rest, m[0])) {
            w.writeAll(m[1]) catch return "";
            rest = rest[m[0].len..];
            continue :outer;
        };
        break;
    }
    // A letter key is its lower case keysym name; others by `keys.shortcut_keysyms`.
    const key = if (rest.len == 1 and std.ascii.isAlphabetic(rest[0]))
        &[1]u8{std.ascii.toLower(rest[0])}
    else for (keys.shortcut_keysyms) |k| {
        if (std.mem.eql(u8, rest, k[0])) break k[1];
    } else rest;
    w.writeAll(key) catch return "";
    return w.buffered();
}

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
    /// and member, detail, detail1, `+detail2` unless 0, any_data (a
    /// string quoted, a reference as `@path`, an int32 as `i0`, a double
    /// as `d0.5`). Checks each is `(siiva{sv})` with no properties.
    /// Caller frees.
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
                const d2 = try body.int32();
                try out.writer.print("{s} {s}.{s} {s} {d} ", .{ path[path_prefix.len..], iface["org.a11y.atspi.Event.".len..], f.member.?, detail, d1 });
                if (d2 != 0) try out.writer.print("+{d} ", .{d2});
                var v = try body.variant();
                switch (v.peek().?) {
                    's' => try out.writer.print("\"{s}\"", .{try v.string()}),
                    'i' => try out.writer.print("i{d}", .{try v.int32()}),
                    'd' => try out.writer.print("d{d}", .{try v.double()}),
                    else => {
                        const child = try refOf(&v);
                        try out.writer.print("@{s}", .{child[path_prefix.len..]});
                    },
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
    /// signature `sig`: i32, u32, strings, or f64 as a variant), lets the bridge poll `view`
    /// and returns the reply. Caller `deinit`s it.
    fn ask(h: *Harness, view: View, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, args: anytype) !Received {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &out);
        inline for (args) |v| switch (@TypeOf(v)) {
            i32 => try w.int32(v),
            u32 => try w.uint32(v),
            f64 => {
                try w.variant("d");
                try w.double(v);
            },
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

    // Interfaces by object and role: a button acts, a field has text,
    // a label too; the window is a component only.
    for ([_][]const u8{ root_path, window_path, p_b, p_c, p_hint, p_image }, [_][]const []const u8{
        &.{application_iface},
        &.{component_iface},
        &.{ component_iface, action_iface },
        &.{ component_iface, text_iface },
        &.{ component_iface, text_iface },
        &.{component_iface},
    }) |p, more| {
        var i = try h.ok(test_view, p, accessible_iface, "GetInterfaces", "", .{});
        defer i.deinit();
        var list = try i.reader.array();
        try testing.expectEqualStrings(accessible_iface, try list.string());
        for (more) |want| try testing.expectEqualStrings(want, try list.string());
        try testing.expectEqual(null, list.peek());
        var x = try h.ok(test_view, p, introspectable_iface, "Introspect", "", .{});
        defer x.deinit();
        const xml = try x.reader.string();
        try testing.expect(std.mem.find(u8, xml, accessible_iface) != null);
        for (more) |want| try testing.expect(std.mem.find(u8, xml, want) != null);
        for ([_][]const u8{ action_iface, text_iface, value_iface }) |other| {
            var listed = false;
            for (more) |want| listed = listed or eql(want, other);
            try testing.expectEqual(listed, std.mem.find(u8, xml, other) != null);
        }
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
    return expectExtentsIn(h, test_view, path, coord_type, want);
}

fn expectExtentsIn(h: *Harness, view: View, path: []const u8, coord_type: u32, want: [4]i32) !void {
    var e = try h.ok(view, path, component_iface, "GetExtents", "u", .{coord_type});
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
    // A label takes no focus.
    var grab = try h.ok(test_view, p_hint, component_iface, "GrabFocus", "", .{});
    defer grab.deinit();
    try testing.expect(!try grab.reader.boolean());
    try testing.expectEqual(0, h.bridge.takeRequests().len);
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
    try f.draw(.{ .push_clip = rect(0, 0, 100, 100) });
    try f.describe(.{ .role = .label, .label = "in", .bounds = rect(50, 50, 10, 10) }); // x_0
    try f.describe(.{ .role = .label, .label = "scrolled off", .bounds = rect(150, 0, 10, 10) }); // x_1
    try f.draw(.{ .push_clip = rect(90, 0, 50, 100) });
    try f.describe(.{ .role = .label, .label = "in the cell, off the view", .bounds = rect(110, 0, 10, 10) }); // x_2
    try f.draw(.pop_clip);
    // A layer starts unclipped.
    try f.pushLayer(.popup);
    try f.describe(.{ .role = .label, .label = "popup", .bounds = rect(200, 200, 10, 10) }); // x_3
    try f.popLayer();
    try f.draw(.pop_clip);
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
    try f.draw(.{ .push_clip = rect(0, 0, 10, 10) });
    try f.draw(.{ .push_clip = rect(20, 0, 10, 10) });
    try f.describe(.{ .role = .label, .label = "between", .bounds = rect(5, 0, 20, 10) }); // x_0
    try f.draw(.pop_clip);
    try f.draw(.pop_clip);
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
    try f.draw(.{ .push_clip = rect(200, 200, 10, 10) });
    try f.describe(.{ .role = .menuitem, .label = "clipped popup item", .bounds = all }); // x_0
    try f.draw(.pop_clip);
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
    // A field's text changing is a text change, by characters.
    try h.expectFrame(.{ .nodes = &field },
        \\000000000000000e Object.PropertyChange accessible-description 0 "Your name"
        \\000000000000000e Object.TextChanged insert 0 +3 "Zo�"
        \\
    );
    // A value in a range goes as a number.
    var bar = [_]semantics.Node{mk(0xf, .progressbar, "Indexing", .{}, null, 0)};
    bar[0].value = "40%";
    bar[0].range = .{ .min = 0, .max = 100, .value = 40 };
    try h.expectFrame(.{ .nodes = &bar },
        \\window Object.ChildrenChanged remove 0 @000000000000000e
        \\window Object.ChildrenChanged add 0 @000000000000000f
        \\
    );
    bar[0].value = "45%";
    bar[0].range.?.value = 45;
    try h.expectFrame(.{ .nodes = &bar },
        \\000000000000000f Object.PropertyChange accessible-value 0 d45
        \\
    );
    // Value text (aria-valuetext) that stays while the value moves: an
    // event for each whole percent of the range it moves, not for less.
    bar[0].value = "3 MB of 10 MB";
    try h.expectFrame(.{ .nodes = &bar },
        \\000000000000000f Object.PropertyChange accessible-value 0 d45
        \\
    );
    bar[0].range.?.value = 45.3;
    try h.expectFrame(.{ .nodes = &bar }, "");
    bar[0].range.?.value = 50;
    try h.expectFrame(.{ .nodes = &bar },
        \\000000000000000f Object.PropertyChange accessible-value 0 d50
        \\
    );
    // A value that isn't a number goes as 0, as CurrentValue reads it.
    bar[0].range.?.value = std.math.nan(f64);
    try h.expectFrame(.{ .nodes = &bar },
        \\000000000000000f Object.PropertyChange accessible-value 0 d0
        \\
    );
    // Of unknown length, no range: its words are the value, sent as
    // text when they change, and only then.
    bar[0].range = null;
    bar[0].value = "3 MB received";
    try h.expectFrame(.{ .nodes = &bar },
        \\000000000000000f Object.PropertyChange accessible-value 0 "3 MB received"
        \\
    );
    try h.expectFrame(.{ .nodes = &bar }, "");
    bar[0].value = "4 MB received";
    try h.expectFrame(.{ .nodes = &bar },
        \\000000000000000f Object.PropertyChange accessible-value 0 "4 MB received"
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

/// Calls `member` on our object at `path` without waiting; the serial.
/// Args as `Harness.ask` takes them, and f64s.
fn callAsync(h: *Harness, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, args: anytype) !u32 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &out);
    inline for (args) |v| switch (@TypeOf(v)) {
        i32 => try w.int32(v),
        u32 => try w.uint32(v),
        f64 => {
            try w.variant("d");
            try w.double(v);
        },
        else => try w.string(v),
    };
    return h.bus.call(.{ .path = path, .interface = iface, .member = member }, .{ .signature = sig, .bytes = out.items });
}

/// Our path for widget `id`.
fn idPath(id: Id, buf: *[max_path]u8) []const u8 {
    return std.fmt.bufPrint(buf, path_prefix ++ "{x:0>16}", .{@backingInt(id)}) catch unreachable;
}

/// The id of the last node `f` described.
fn lastId(f: *const @import("../../core/Ui.zig").Frame) Id {
    const n = f.semantics.nodes.items;
    return n[n.len - 1].id;
}

/// The reply to `serial`, a method return, as a boolean.
fn boolReply(h: *Harness, serial: u32) !bool {
    var r = try replyTo(&h.bus, serial);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(.method_return, r.message.header.kind);
    var reader = r.message.reader();
    return reader.boolean();
}

const TestUi = @import("../../widgets/test_ui.zig").TestUi;
const Headless = @import("../headless/Window.zig");
const widgets = @import("../../widgets/widgets.zig");
const PlainDate = @import("../../time/calendar.zig").PlainDate;

test "DoAction on a button clicks it through the app's input, and says true at once" {
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 200, 60, 1);
    defer w.close();
    w.advance(500);
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.accessibility = &h.bridge;
    const App = struct {
        h: *Harness,
        clicks: u32 = 0,
        serial: u32 = 0,
        name: u32 = 0,
        fn build(app: *@This(), f: *@import("../../core/Ui.zig").Frame) !void {
            if (try widgets.button(f, @src(), .{ .x = 10, .y = 10, .w = 100, .h = 30 }, "Press me", .{})) app.clicks += 1;
            if (app.serial != 0) return;
            var buf: [max_path]u8 = undefined;
            const path = idPath(lastId(f), &buf);
            app.name = try callAsync(app.h, path, action_iface, "GetName", "i", .{@as(i32, 0)});
            app.serial = try callAsync(app.h, path, action_iface, "DoAction", "i", .{@as(i32, 0)});
        }
    };
    var app: App = .{ .h = &h };
    try t.ui.run(testing.io, &w, &app, App.build);
    var name = try replyTo(&h.bus, app.name);
    defer name.deinit(testing.allocator);
    var r = name.message.reader();
    try testing.expectEqualStrings("click", try r.string());
    try testing.expect(try boolReply(&h, app.serial));
    try testing.expectEqual(1, app.clicks);
}

test "DoAction on a checkbox toggles it" {
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 200, 60, 1);
    defer w.close();
    w.advance(500);
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.accessibility = &h.bridge;
    const App = struct {
        h: *Harness,
        on: bool = false,
        serial: u32 = 0,
        fn build(app: *@This(), f: *@import("../../core/Ui.zig").Frame) !void {
            _ = try widgets.checkbox(f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 40 }, "Wrap lines", &app.on, .{});
            if (app.serial != 0) return;
            var buf: [max_path]u8 = undefined;
            app.serial = try callAsync(app.h, idPath(lastId(f), &buf), action_iface, "DoAction", "i", .{@as(i32, 0)});
        }
    };
    var app: App = .{ .h = &h };
    try t.ui.run(testing.io, &w, &app, App.build);
    try testing.expect(try boolReply(&h, app.serial));
    try testing.expect(app.on);
    const got = try h.signals();
    defer testing.allocator.free(got);
    try testing.expect(std.mem.find(u8, got, "Object.StateChanged checked 1 \"0\"\n") != null);
}

test "#431: DoAction on a calendar's day picks it" {
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 300, 300, 1);
    defer w.close();
    w.advance(500);
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.accessibility = &h.bridge;
    const App = struct {
        h: *Harness,
        day: ?PlainDate = .{ .year = 2026, .month = 12, .day = 9 },
        serial: u32 = 0,
        fn build(app: *@This(), f: *@import("../../core/Ui.zig").Frame) !void {
            _ = try widgets.calendar(f, @src(), .{ .x = 0, .y = 0, .w = 280, .h = 280 }, &app.day, .{});
            if (app.serial != 0) return;
            const id = for (f.semantics.nodes.items) |n| {
                if (std.mem.eql(u8, n.label, "Thursday 17 December 2026")) break n.id;
            } else return error.TestUnexpectedResult;
            var buf: [max_path]u8 = undefined;
            app.serial = try callAsync(app.h, idPath(id, &buf), action_iface, "DoAction", "i", .{@as(i32, 0)});
        }
    };
    var app: App = .{ .h = &h };
    try t.ui.run(testing.io, &w, &app, App.build);
    try testing.expect(try boolReply(&h, app.serial));
    try testing.expectEqual(@as(?PlainDate, .{ .year = 2026, .month = 12, .day = 17 }), app.day);
}

test "GrabFocus moves the keyboard focus to the widget" {
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 200, 60, 1);
    defer w.close();
    w.advance(500);
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.accessibility = &h.bridge;
    const App = struct {
        h: *Harness,
        serial: u32 = 0,
        fn build(app: *@This(), f: *@import("../../core/Ui.zig").Frame) !void {
            _ = try widgets.button(f, @src(), .{ .x = 0, .y = 0, .w = 90, .h = 30 }, "A", .{});
            _ = try widgets.button(f, @src(), .{ .x = 100, .y = 0, .w = 90, .h = 30 }, "B", .{});
            if (app.serial != 0) return;
            var buf: [max_path]u8 = undefined;
            app.serial = try callAsync(app.h, idPath(lastId(f), &buf), component_iface, "GrabFocus", "", .{});
        }
    };
    var app: App = .{ .h = &h };
    try t.ui.run(testing.io, &w, &app, App.build);
    try testing.expect(try boolReply(&h, app.serial));
    const nodes = t.ui.semantics;
    try testing.expect(!nodes[0].state.focused);
    try testing.expect(nodes[1].state.focused);
    const got = try h.signals();
    defer testing.allocator.free(got);
    try testing.expect(std.mem.find(u8, got, "Focus.Focus") != null);
}

fn expectDouble(h: *Harness, view: View, path: []const u8, name: []const u8, want: f64) !void {
    var a = try h.ok(view, path, properties_iface, "Get", "ss", .{ value_iface, name });
    defer a.deinit();
    var v = try a.reader.variant();
    try testing.expectEqual(want, try v.double());
}

/// The `GetAttributes` dictionary of the node at `path`, as "k=v;" pairs.
fn attributesOf(h: *Harness, view: View, path: []const u8, buf: []u8) ![]const u8 {
    var a = try h.ok(view, path, accessible_iface, "GetAttributes", "", .{});
    defer a.deinit();
    var dict = try a.reader.array();
    var out: std.Io.Writer = .fixed(buf);
    while (dict.peek() != null) {
        var e = try dict.structure();
        try out.print("{s}={s};", .{ try e.string(), try e.string() });
    }
    return out.buffered();
}

test "value text: a progress bar's is Value's Text and the valuetext attribute, with a range or without" {
    var h = try Harness.init();
    defer h.deinit();
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 60, 1);
    try widgets.progress(&f, .{ .x = 0, .y = 0, .w = 200, .h = 10 }, 0.32, .{ .label = "Downloading", .value_text = "3.2 MB of 10 MB" });
    try widgets.progress(&f, .{ .x = 0, .y = 10, .w = 200, .h = 10 }, null, .{ .label = "Downloading", .value_text = "3.2 MB received" });
    try widgets.progress(&f, .{ .x = 0, .y = 20, .w = 200, .h = 10 }, null, .{ .label = "Searching" });
    try widgets.label(&f, .{ .x = 0, .y = 30, .w = 200, .h = 10 }, "3.2 MB", .{});
    var volume: f32 = 3;
    _ = try widgets.slider(&f, @src(), .{ .x = 0, .y = 40, .w = 200, .h = 20 }, "Volume", &volume, 0, 10, .{ .step = 1 });
    try f.end();
    const view: View = .{ .nodes = f.semantics.nodes.items, .width = 200, .height = 60 };
    var buf: [256]u8 = undefined;
    // With a fraction: the range, and the text in words.
    try expectDouble(&h, view, path_prefix ++ "x_0", "CurrentValue", 32);
    var text = try h.ok(view, path_prefix ++ "x_0", properties_iface, "Get", "ss", .{ value_iface, "Text" });
    defer text.deinit();
    var tv = try text.reader.variant();
    try testing.expectEqualStrings("3.2 MB of 10 MB", try tv.string());
    try testing.expectEqualStrings("toolkit=zui;valuetext=3.2 MB of 10 MB;", try attributesOf(&h, view, path_prefix ++ "x_0", &buf));
    // Indeterminate: no Value interface (no range), the text as the
    // attribute Orca reads first (GTK's `valuetext`).
    try testing.expectEqualStrings("toolkit=zui;valuetext=3.2 MB received;", try attributesOf(&h, view, path_prefix ++ "x_1", &buf));
    try h.fails(view, path_prefix ++ "x_1", properties_iface, "Get", "ss", .{ value_iface, "Text" }, "org.freedesktop.DBus.Error.UnknownInterface");
    // None, or a node whose value isn't one in a range: no attribute.
    try testing.expectEqualStrings("toolkit=zui;", try attributesOf(&h, view, path_prefix ++ "x_2", &buf));
    try testing.expectEqualStrings("toolkit=zui;", try attributesOf(&h, view, path_prefix ++ "x_3", &buf));
    // A slider's value is its number, not words the app gave (GTK sets
    // valuetext only from VALUE_TEXT): none.
    var p: [max_path]u8 = undefined;
    try testing.expectEqualStrings("toolkit=zui;", try attributesOf(&h, view, idPath(f.semantics.nodes.items[4].id, &p), &buf));
}

test "#1046: a heading is ROLE_HEADING with its level in the attributes; a body label stays a label" {
    var h = try Harness.init();
    defer h.deinit();
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 40, 1);
    try widgets.label(&f, .{ .x = 0, .y = 0, .w = 200, .h = 20 }, "Account", .{ .role = .heading });
    try widgets.label(&f, .{ .x = 0, .y = 20, .w = 200, .h = 20 }, "Plain", .{});
    try f.end();
    const view: View = .{ .nodes = f.semantics.nodes.items, .width = 200, .height = 40 };
    var buf: [256]u8 = undefined;
    for ([_][]const u8{ path_prefix ++ "x_0", path_prefix ++ "x_1" }, [_]u32{ 83, 29 }, [_][]const u8{ "heading", "label" }) |p, role, name| {
        var r = try h.ok(view, p, accessible_iface, "GetRole", "", .{});
        defer r.deinit();
        try testing.expectEqual(role, try r.reader.uint32());
        var nm = try h.ok(view, p, accessible_iface, "GetRoleName", "", .{});
        defer nm.deinit();
        try testing.expectEqualStrings(name, try nm.reader.string());
    }
    try testing.expectEqualStrings("toolkit=zui;level=2;", try attributesOf(&h, view, path_prefix ++ "x_0", &buf));
    try testing.expectEqualStrings("toolkit=zui;", try attributesOf(&h, view, path_prefix ++ "x_1", &buf));
    // Its text is its label, as a label's.
    var text = try h.ok(view, path_prefix ++ "x_0", "org.a11y.atspi.Text", "GetText", "ii", .{ @as(i32, 0), @as(i32, -1) });
    defer text.deinit();
    try testing.expectEqualStrings("Account", try text.reader.string());
}

test "Value: a slider's range read, and its value set through the app" {
    var h = try Harness.init();
    defer h.deinit();
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    // Read from a frame built by hand.
    {
        var f = try t.frame(200, 60, 1);
        var volume: f32 = 3;
        _ = try widgets.slider(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, "Volume", &volume, 0, 10, .{ .step = 1 });
        try widgets.progress(&f, .{ .x = 0, .y = 30, .w = 200, .h = 10 }, 0.25, .{ .label = "Indexing" });
        try f.end();
        const view: View = .{ .nodes = f.semantics.nodes.items, .width = 200, .height = 60 };
        var buf: [max_path]u8 = undefined;
        const p = idPath(f.semantics.nodes.items[0].id, &buf);
        try expectDouble(&h, view, p, "MinimumValue", 0);
        try expectDouble(&h, view, p, "MaximumValue", 10);
        try expectDouble(&h, view, p, "MinimumIncrement", 1);
        try expectDouble(&h, view, p, "CurrentValue", 3);
        var text = try h.ok(view, p, properties_iface, "Get", "ss", .{ value_iface, "Text" });
        defer text.deinit();
        var tv = try text.reader.variant();
        try testing.expectEqualStrings("3", try tv.string());
        var all = try h.ok(view, p, properties_iface, "GetAll", "s", .{value_iface});
        defer all.deinit();
        var dict = try all.reader.array();
        var count: usize = 0;
        while (dict.peek() != null) : (count += 1) try dict.skip();
        try testing.expectEqual(5, count);
        // The progress bar's, in percent; read-only.
        try expectDouble(&h, view, path_prefix ++ "x_1", "CurrentValue", 25);
        try h.fails(view, path_prefix ++ "x_1", properties_iface, "Set", "ssv", .{ value_iface, "CurrentValue", @as(f64, 50) }, "org.freedesktop.DBus.Error.PropertyReadOnly");
    }

    var w: Headless = try .open(testing.allocator, 200, 60, 1);
    defer w.close();
    w.advance(500);
    t.ui.accessibility = &h.bridge;
    const App = struct {
        h: *Harness,
        volume: f32 = 3,
        changes: u32 = 0,
        serial: u32 = 0,
        bad: u32 = 0,
        fn build(app: *@This(), f: *@import("../../core/Ui.zig").Frame) !void {
            if (try widgets.slider(f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, "Volume", &app.volume, 0, 10, .{ .step = 1 })) app.changes += 1;
            if (app.serial != 0) return;
            var buf: [max_path]u8 = undefined;
            const p = idPath(lastId(f), &buf);
            app.bad = try callAsync(app.h, p, properties_iface, "Set", "ssv", .{ value_iface, "CurrentValue", std.math.nan(f64) });
            app.serial = try callAsync(app.h, p, properties_iface, "Set", "ssv", .{ value_iface, "CurrentValue", @as(f64, 7.4) });
        }
    };
    var app: App = .{ .h = &h };
    try t.ui.run(testing.io, &w, &app, App.build);
    var bad = try replyTo(&h.bus, app.bad);
    defer bad.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.InvalidArgs", bad.message.header.fields.error_name.?);
    var r = try replyTo(&h.bus, app.serial);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(.method_return, r.message.header.kind);
    try testing.expectEqual(7, app.volume); // snapped to the step
    try testing.expectEqual(1, app.changes); // reported as changed, once
    const got = try h.signals();
    defer testing.allocator.free(got);
    try testing.expect(std.mem.find(u8, got, "Object.PropertyChange accessible-value 0 d7\n") != null);
}

test "typing and arrows send TextChanged and TextCaretMoved, by characters" {
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 200, 60, 1);
    defer w.close();
    w.advance(500);
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.accessibility = &h.bridge;
    const App = struct {
        w: *Headless,
        text: std.ArrayList(u8) = .empty,
        frames: u32 = 0,
        fn build(app: *@This(), f: *@import("../../core/Ui.zig").Frame) !void {
            const r = try widgets.textInput(f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, testing.allocator, &app.text, .{ .label = "Name" });
            app.frames += 1;
            switch (app.frames) {
                1 => {
                    f.focus(r.id);
                    app.w.inject(.{ .text = .init("Zoë") });
                },
                3 => {
                    app.w.inject(.{ .key = .{ .sym = .left, .code = 0, .pressed = true } });
                    app.w.inject(.{ .key = .{ .sym = .left, .code = 0, .pressed = false } });
                },
                5 => {
                    app.w.inject(.{ .key = .{ .sym = .backspace, .code = 0, .pressed = true } });
                    app.w.inject(.{ .key = .{ .sym = .backspace, .code = 0, .pressed = false } });
                },
                else => {},
            }
        }
    };
    var app: App = .{ .w = &w };
    defer app.text.deinit(testing.allocator);
    try t.ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("Zë", app.text.items);
    const got = try h.signals();
    defer testing.allocator.free(got);
    // Only the text events, in order.
    var lines_of: std.Io.Writer.Allocating = .init(testing.allocator);
    defer lines_of.deinit();
    var it = std.mem.tokenizeScalar(u8, got, '\n');
    while (it.next()) |line| if (std.mem.find(u8, line, "Object.Text") != null) {
        try lines_of.writer.print("{s}\n", .{line[std.mem.findScalar(u8, line, ' ').? + 1 ..]});
    };
    try testing.expectEqualStrings(
        \\Object.TextChanged insert 0 +3 "Zoë"
        \\Object.TextCaretMoved  3 i0
        \\Object.TextCaretMoved  2 i0
        \\Object.TextChanged delete 1 +1 "o"
        \\Object.TextCaretMoved  1 i0
        \\
    , lines_of.written());
}

/// A field holding `value` (caret and anchor at bytes), a label, and a
/// multi-line field.
fn textNodes(value: []const u8, caret: u32, anchor: u32, area: []const u8) [3]semantics.Node {
    var nodes = [_]semantics.Node{
        mk(0x1, .text_input, "Name", .{}, null, 0),
        mk(0x2, .label, "hint", .{}, null, 0),
        mk(0x3, .text_input, "Notes", .{ .multiline = true }, null, 0),
    };
    nodes[0].value = value;
    nodes[0].caret = .{ .at = caret, .anchor = anchor };
    nodes[2].value = area;
    nodes[2].caret = .{ .at = 0, .anchor = 0 };
    return nodes;
}

const p_one = path_prefix ++ "0000000000000001";
const p_two = path_prefix ++ "0000000000000002";
const p_three = path_prefix ++ "0000000000000003";

fn expectInt(h: *Harness, view: View, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, args: anytype, want: i32) !void {
    var a = try h.ok(view, path, iface, member, sig, args);
    defer a.deinit();
    try testing.expectEqual(want, try a.reader.int32());
}

fn expectText(h: *Harness, view: View, path: []const u8, from: i32, to: i32, want: []const u8) !void {
    var a = try h.ok(view, path, text_iface, "GetText", "ii", .{ from, to });
    defer a.deinit();
    try testing.expectEqualStrings(want, try a.reader.string());
}

test "Text counts characters, not bytes: count, caret, selection and text" {
    var h = try Harness.init();
    defer h.deinit();
    // "Zoë 🎉 ok": the caret after the 🎉 (byte 9, character 5), the
    // selection from after "Zo" (byte 2).
    const nodes = textNodes("Zoë 🎉 ok", 9, 2, "");
    const view: View = .{ .nodes = &nodes, .width = 400, .height = 300 };
    var count = try h.ok(view, p_one, properties_iface, "Get", "ss", .{ text_iface, "CharacterCount" });
    defer count.deinit();
    var cv = try count.reader.variant();
    try testing.expectEqual(8, try cv.int32());
    var caret = try h.ok(view, p_one, properties_iface, "Get", "ss", .{ text_iface, "CaretOffset" });
    defer caret.deinit();
    var kv = try caret.reader.variant();
    try testing.expectEqual(5, try kv.int32());
    try expectInt(&h, view, p_one, text_iface, "GetCaretOffset", "", .{}, 5);
    try expectInt(&h, view, p_one, text_iface, "GetNSelections", "", .{}, 1);
    var sel = try h.ok(view, p_one, text_iface, "GetSelection", "i", .{@as(i32, 0)});
    defer sel.deinit();
    try testing.expectEqual(2, try sel.reader.int32());
    try testing.expectEqual(5, try sel.reader.int32());
    try expectText(&h, view, p_one, 4, 5, "🎉");
    try expectText(&h, view, p_one, 0, -1, "Zoë 🎉 ok");
    try expectText(&h, view, p_one, 2, 100, "ë 🎉 ok");
    try expectText(&h, view, p_one, 5, 3, "");
    try expectInt(&h, view, p_one, text_iface, "GetCharacterAtOffset", "i", .{@as(i32, 4)}, 0x1F389);
    // A label's text is its name; it has no caret or selection.
    try expectText(&h, view, p_two, 0, -1, "hint");
    try expectInt(&h, view, p_two, text_iface, "GetCaretOffset", "", .{}, 0);
    try expectInt(&h, view, p_two, text_iface, "GetNSelections", "", .{}, 0);
    // A character's extents are the node's, in logical pixels.
    var ext = try h.ok(view, p_one, text_iface, "GetCharacterExtents", "iu", .{ @as(i32, 2), @as(u32, 1) });
    defer ext.deinit();
    for ([_]i32{ 0, 0, 10, 10 }) |v| try testing.expectEqual(v, try ext.reader.int32());
}

fn expectAt(h: *Harness, view: View, path: []const u8, offset: i32, g: atspi_text.Granularity, want: []const u8, from: i32, to: i32) !void {
    var a = try h.ok(view, path, text_iface, "GetStringAtOffset", "iu", .{ offset, @as(u32, @backingInt(g)) });
    defer a.deinit();
    try testing.expectEqualStrings(want, try a.reader.string());
    try testing.expectEqual(from, try a.reader.int32());
    try testing.expectEqual(to, try a.reader.int32());
}

test "GetStringAtOffset gives the character, word and line around an offset" {
    var h = try Harness.init();
    defer h.deinit();
    const nodes = textNodes("", 0, 0, "Héllo wide world\nsecond line");
    const view: View = .{ .nodes = &nodes };
    try expectAt(&h, view, p_three, 1, .char, "é", 1, 2);
    try expectAt(&h, view, p_three, 7, .word, "wide ", 6, 11);
    try expectAt(&h, view, p_three, 5, .word, "Héllo ", 0, 6);
    try expectAt(&h, view, p_three, 3, .line, "Héllo wide world\n", 0, 17);
    try expectAt(&h, view, p_three, 20, .line, "second line", 17, 28);
    try expectAt(&h, view, p_three, 28, .line, "second line", 17, 28); // the end
    try expectAt(&h, view, p_three, 28, .char, "", 28, 28);
}

test "hostile offsets get InvalidArgs, never a crash; a megabyte document is answered within max_reply" {
    var h = try Harness.init();
    defer h.deinit();
    const invalid = "org.freedesktop.DBus.Error.InvalidArgs";
    const nodes = textNodes("Zoë 🎉 ok", 9, 2, "");
    const view: View = .{ .nodes = &nodes };
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);
    try h.fails(view, p_one, text_iface, "GetText", "ii", .{ @as(i32, -5), @as(i32, 3) }, invalid);
    try h.fails(view, p_one, text_iface, "GetText", "ii", .{ @as(i32, 9), @as(i32, 10) }, invalid); // 8 characters
    try h.fails(view, p_one, text_iface, "GetText", "ii", .{ @as(i32, min), @as(i32, min) }, invalid);
    try expectText(&h, view, p_one, 0, max, "Zoë 🎉 ok");
    try expectText(&h, view, p_one, 8, max, "");
    for ([_][2]i32{ .{ max, 1 }, .{ -1, 0 }, .{ 9, 0 }, .{ 0, 99 }, .{ 0, -1 } }) |a|
        try h.fails(view, p_one, text_iface, "GetStringAtOffset", "iu", .{ a[0], @as(u32, @bitCast(a[1])) }, invalid);
    try h.fails(view, p_one, text_iface, "GetSelection", "i", .{@as(i32, 7)}, invalid);
    try h.fails(view, p_one, text_iface, "GetSelection", "i", .{@as(i32, -1)}, invalid);
    try h.fails(view, p_one, text_iface, "GetCharacterAtOffset", "i", .{@as(i32, max)}, invalid);
    try h.fails(view, p_one, text_iface, "GetCharacterExtents", "iu", .{ @as(i32, -1), @as(u32, 0) }, invalid);
    try h.fails(view, p_one, text_iface, "GetRangeExtents", "iiu", .{ @as(i32, 0), @as(i32, 99), @as(u32, 0) }, invalid);
    try h.fails(view, p_one, text_iface, "GetText", "i", .{@as(i32, 0)}, invalid);
    // No Text on a button, no Action on a label.
    try h.fails(test_view, p_b, text_iface, "GetText", "ii", .{ @as(i32, 0), @as(i32, -1) }, "org.freedesktop.DBus.Error.UnknownMethod");
    try h.fails(view, p_two, action_iface, "DoAction", "i", .{@as(i32, 0)}, "org.freedesktop.DBus.Error.UnknownMethod");
    try h.fails(test_view, p_b, action_iface, "DoAction", "i", .{@as(i32, 1)}, invalid);
    try h.fails(test_view, p_b, action_iface, "GetName", "i", .{@as(i32, -1)}, invalid);

    // Two megabytes on one line: the line is too big to send, a word
    // in it isn't, and nothing costs more than a pass over the text.
    const big = try testing.allocator.alloc(u8, 2 << 20);
    defer testing.allocator.free(big);
    for (big, 0..) |*c, i| c.* = if (i % 8 == 7) ' ' else 'a';
    const doc = textNodes("", 0, 0, big);
    const big_view: View = .{ .nodes = &doc };
    const too_big = "org.freedesktop.DBus.Error.LimitsExceeded";
    try h.fails(big_view, p_three, text_iface, "GetStringAtOffset", "iu", .{ @as(i32, 1 << 20), @as(u32, 3) }, too_big);
    try h.fails(big_view, p_three, text_iface, "GetText", "ii", .{ @as(i32, 0), @as(i32, -1) }, too_big);
    try expectAt(&h, big_view, p_three, 1 << 20, .word, "aaaaaaa ", 1 << 20, (1 << 20) + 8);
}

test "DoAction says false for what a user couldn't click, and past max_requests" {
    var h = try Harness.init();
    defer h.deinit();
    for (0..max_requests) |_| {
        var a = try h.ok(test_view, p_b, action_iface, "DoAction", "i", .{@as(i32, 0)});
        defer a.deinit();
        try testing.expect(try a.reader.boolean());
    }
    var full = try h.ok(test_view, p_b, action_iface, "DoAction", "i", .{@as(i32, 0)});
    defer full.deinit();
    try testing.expect(!try full.reader.boolean());
    const asked = h.bridge.takeRequests();
    try testing.expectEqual(max_requests, asked.len);
    // The button's centre, in pixels.
    try testing.expectEqual(Asked{ .request = .{ .click = .{ .x = 30, .y = 20 } } }, asked[0]);
    // Taken: room again.
    var again = try h.ok(test_view, p_b, action_iface, "DoAction", "i", .{@as(i32, 0)});
    defer again.deinit();
    try testing.expect(try again.reader.boolean());
    _ = h.bridge.takeRequests();

    // Disabled, scrolled out of view, or under a dialog: no click.
    var nodes = [_]semantics.Node{
        mk(0x1, .button, "off", .{ .disabled = true }, null, 0),
        mk(0x2, .button, "scrolled", .{ .clipped = true }, null, 0),
        mk(0x3, .button, "covered", .{}, null, 0),
        mk(0x4, .dialog, "Save?", .{}, null, 0),
    };
    nodes[3].layer = 1 << 16;
    const view: View = .{ .nodes = &nodes, .width = 100, .height = 100 };
    for ([_][]const u8{ p_one, p_two, p_three }) |p| {
        var a = try h.ok(view, p, action_iface, "DoAction", "i", .{@as(i32, 0)});
        defer a.deinit();
        try testing.expect(!try a.reader.boolean());
    }
    try testing.expectEqual(0, h.bridge.takeRequests().len);
}

test "relations: by node id, each with its reverse, as GetRelationSet gives them" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = [_]semantics.Node{
        mk(0x1, .tab, "Files", .{ .selected = true }, null, 0),
        mk(0x2, .tab_panel, "", .{}, null, 0),
        mk(0x3, .button, "Save", .{}, null, 0),
        mk(0x4, .tooltip, "Saves it", .{}, null, 0),
        mk(0x5, .text_input, "", .{}, null, 0),
        mk(0x6, .label, "Name", .{}, null, 0),
        mk(0x7, .button, "Gone", .{}, null, 0),
    };
    nodes[0].controls = @fromBackingInt(0x2);
    nodes[2].described_by = @fromBackingInt(0x4);
    nodes[4].labelled_by = @fromBackingInt(0x6);
    nodes[6].controls = @fromBackingInt(0x9); // no such node: left out
    const view: View = .{ .nodes = &nodes };
    const p = path_prefix ++ "000000000000000";
    // Each object: its relations' types (AtspiRelationType) and targets.
    const Want = struct { []const u8, []const u32, []const []const u8 };
    for ([_]Want{
        .{ p ++ "1", &.{3}, &.{p ++ "2"} }, // CONTROLLER_FOR
        .{ p ++ "2", &.{4}, &.{p ++ "1"} }, // CONTROLLED_BY
        .{ p ++ "3", &.{18}, &.{p ++ "4"} }, // DESCRIBED_BY
        .{ p ++ "4", &.{17}, &.{p ++ "3"} }, // DESCRIPTION_FOR
        .{ p ++ "5", &.{2}, &.{p ++ "6"} }, // LABELLED_BY
        .{ p ++ "6", &.{1}, &.{p ++ "5"} }, // LABEL_FOR
        .{ p ++ "7", &.{}, &.{} },
    }) |want| {
        var a = try h.ok(view, want[0], accessible_iface, "GetRelationSet", "", .{});
        defer a.deinit();
        var set = try a.reader.array();
        for (want[1], want[2]) |kind, target| {
            var rel = try set.structure();
            try testing.expectEqual(kind, try rel.uint32());
            var targets = try rel.array();
            try testing.expectEqualStrings(target, try refOf(&targets));
            try testing.expectEqual(null, targets.peek());
        }
        try testing.expectEqual(null, set.peek());
    }
}

test "reverse relations from many id-less siblings: linear, each path right" {
    var h = try Harness.init();
    defer h.deinit();
    const n = 2_000;
    const nodes = try testing.allocator.alloc(semantics.Node, n + 3);
    defer testing.allocator.free(nodes);
    // A group (1) of `n` id-less labels described by a tooltip (4), an
    // id-less root between them, and the tooltip.
    nodes[0] = mk(0x1, .group, "", .{}, null, 0);
    for (nodes[1 .. n + 1]) |*nd| {
        nd.* = mk(0, .label, "", .{}, 0, 1);
        nd.described_by = @fromBackingInt(0x4);
    }
    nodes[n + 1] = mk(0, .label, "", .{}, null, 0);
    nodes[n + 1].described_by = @fromBackingInt(0x4);
    nodes[n + 2] = mk(0x4, .tooltip, "", .{}, null, 0);
    test_scanned = 0;
    var a = try h.ok(.{ .nodes = nodes }, path_prefix ++ "0000000000000004", accessible_iface, "GetRelationSet", "", .{});
    defer a.deinit();
    try testing.expect(test_scanned <= 2 * nodes.len);
    var set = try a.reader.array();
    var rel = try set.structure();
    try testing.expectEqual(17, try rel.uint32()); // DESCRIPTION_FOR
    var targets = try rel.array();
    var buf: [max_path]u8 = undefined;
    for (0..n) |k|
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, path_prefix ++ "0000000000000001_{d}", .{k}), try refOf(&targets));
    try testing.expectEqualStrings(path_prefix ++ "x_1", try refOf(&targets));
    try testing.expectEqual(null, targets.peek());
}

test "events: a row selected, a closed folder opened" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = [_]semantics.Node{mk(0xd, .treeitem, "src", .{ .expandable = true }, null, 0)};
    try h.expectFrame(.{ .nodes = &nodes }, "");
    nodes[0].state.selected = true;
    nodes[0].state.expanded = true;
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000d Object.StateChanged expanded 1 "0"
        \\000000000000000d Object.StateChanged selected 1 "0"
        \\
    );
}

test "a menu item's shortcut is its action's key binding, in GTK's accelerator syntax" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = [_]semantics.Node{
        mk(0x1, .menuitem, "Save As", .{}, null, 0),
        mk(0x2, .menuitem, "Plain", .{}, null, 0),
        mk(0x3, .menuitem, "Odd", .{}, null, 0),
    };
    nodes[0].shortcut = "Ctrl+Shift+S";
    nodes[2].shortcut = "Ctrl+Page Down";
    const view: View = .{ .nodes = &nodes, .width = 100, .height = 100 };
    for ([_][]const u8{ p_one, p_two, path_prefix ++ "0000000000000003" }, [_][]const u8{ ";;<Control><Shift>s", "", ";;<Control>Page_Down" }) |p, want| {
        var a = try h.ok(view, p, action_iface, "GetKeyBinding", "i", .{@as(i32, 0)});
        defer a.deinit();
        try testing.expectEqualStrings(want, try a.reader.string());
        var all = try h.ok(view, p, action_iface, "GetActions", "", .{});
        defer all.deinit();
        var list = try all.reader.array();
        var one = try list.structure();
        _ = try one.string();
        _ = try one.string();
        try testing.expectEqualStrings(want, try one.string());
    }
}

test "key bindings: a plus key, a bare modifier name, and one too long to send" {
    var buf: [max_binding]u8 = undefined;
    try testing.expectEqualStrings(";;<Control>plus", keyBinding("Ctrl++", &buf));
    try testing.expectEqualStrings(";;Ctrl+", keyBinding("Ctrl+", &buf));
    try testing.expectEqualStrings(";;F3", keyBinding("F3", &buf));
    const long: [max_binding]u8 = @splat('k');
    try testing.expectEqualStrings("", keyBinding(&long, &buf));
}

test "key bindings name keys by their GTK keysym names" {
    var buf: [max_binding]u8 = undefined;
    for ([_][2][]const u8{
        .{ "Ctrl+Enter", ";;<Control>Return" },
        .{ "Ctrl+=", ";;<Control>equal" },
        .{ "Ctrl+;", ";;<Control>semicolon" },
        .{ "Alt+Page Up", ";;<Alt>Page_Up" },
        .{ "Esc", ";;Escape" },
        .{ "Shift+Backspace", ";;<Shift>BackSpace" },
        .{ "Ctrl+Space", ";;<Control>space" },
        .{ "Ctrl+Num 5", ";;<Control>KP_5" },
        .{ "Ctrl+Num +", ";;<Control>KP_Add" },
        .{ "Ctrl+[", ";;<Control>bracketleft" },
        .{ "Ctrl+Shift+S", ";;<Control><Shift>s" },
        .{ "Delete", ";;Delete" },
        .{ "F12", ";;F12" },
        .{ "Ctrl+1", ";;<Control>1" },
    }) |c| try testing.expectEqualStrings(c[1], keyBinding(c[0], &buf));
}

test "#427: an editable combobox (a caret) is a combo box with text, editable, sending its edits; a dropdown isn't editable" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = [_]semantics.Node{
        mk(0x1, .combobox, "Country", .{ .focused = true }, null, 0),
        mk(0x2, .combobox, "Size", .{}, null, 0),
    };
    nodes[0].value = "Ke";
    nodes[0].caret = .{ .at = 2, .anchor = 2 };
    nodes[1].value = "Large";
    const s = roles.nodeStates(nodes[0]);
    for ([_]roles.State{ .editable, .single_line, .selectable_text, .focusable, .expandable }) |st| try testing.expect(s.has(st));
    try testing.expect(!roles.nodeStates(nodes[1]).has(.editable));
    try h.expectFrame(.{ .nodes = &nodes }, "");
    try expectText(&h, .{ .nodes = &nodes }, p_one, 0, -1, "Ke");
    nodes[0].value = "Ken";
    nodes[0].caret = .{ .at = 3, .anchor = 3 };
    try h.expectFrame(.{ .nodes = &nodes },
        \\0000000000000001 Object.TextChanged insert 2 +1 "n"
        \\0000000000000001 Object.TextCaretMoved  3 i0
        \\
    );
}

test "#427: a combobox's active option takes the focus event; hiding the list gives it back to the field" {
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 300, 300, 1);
    defer w.close();
    w.advance(500);
    var t: TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.accessibility = &h.bridge;
    const App = struct {
        w: *Headless,
        text: std.ArrayList(u8) = .empty,
        frames: u32 = 0,
        fn press(app: *@This(), k: @import("../key.zig").Key) void {
            app.w.inject(.{ .key = .{ .sym = k, .code = 0, .pressed = true } });
            app.w.inject(.{ .key = .{ .sym = k, .code = 0, .pressed = false } });
        }
        fn build(app: *@This(), f: *@import("../../core/Ui.zig").Frame) !void {
            const opts = [_][]const u8{ "Kenya", "Uganda" };
            const r = try widgets.combobox(f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, testing.allocator, &app.text, &opts, .{ .label = "Country" });
            app.frames += 1;
            switch (app.frames) {
                1 => {
                    f.focus(r.id);
                    app.press(.down); // opens on Kenya
                },
                3 => app.press(.down), // Uganda
                5 => app.press(.escape), // the list goes while Uganda is active
                else => {},
            }
        }
    };
    var app: App = .{ .w = &w };
    defer app.text.deinit(testing.allocator);
    try t.ui.run(testing.io, &w, &app, App.build);
    const got = try h.signals();
    defer testing.allocator.free(got);
    // Only the focus events: the object each went to.
    var focus: std.ArrayList([]const u8) = .empty;
    defer focus.deinit(testing.allocator);
    var it = std.mem.tokenizeScalar(u8, got, '\n');
    while (it.next()) |line| if (std.mem.find(u8, line, "Focus.Focus") != null) {
        try focus.append(testing.allocator, line[0..std.mem.findScalar(u8, line, ' ').?]);
    };
    try testing.expectEqual(3, focus.items.len);
    // The two options (paths under the list's), then the field again.
    try testing.expect(std.mem.findScalar(u8, focus.items[0], '_') != null);
    try testing.expect(std.mem.findScalar(u8, focus.items[1], '_') != null);
    try testing.expect(!std.mem.eql(u8, focus.items[0], focus.items[1]));
    try testing.expect(std.mem.findScalar(u8, focus.items[2], '_') == null);
}

/// A second window, as `Ui` opens one from the same build function: the
/// same widgets, the same ids, its own title and size.
const other_view: View = .{ .nodes = &test_nodes, .title = "Settings", .width = 200, .height = 160, .scale = 1, .window = 3 };
const two_view: View = blk: {
    var v = test_view;
    v.others = &.{other_view};
    break :blk v;
};
const w3 = path_prefix ++ "3/window";
const w3_a = path_prefix ++ "3/000000000000000a";
const w3_b = path_prefix ++ "3/000000000000000b";
const w3_c = path_prefix ++ "3/000000000000000c";
const w3_bad = path_prefix ++ "3/x_2";

fn expectChildrenIn(h: *Harness, view: View, path: []const u8, want: []const []const u8) !void {
    var a = try h.ok(view, path, accessible_iface, "GetChildren", "", .{});
    defer a.deinit();
    var list = try a.reader.array();
    for (want) |p| try testing.expectEqualStrings(p, try refOf(&list));
    try testing.expectEqual(null, list.peek());
    var count = try h.ok(view, path, properties_iface, "Get", "ss", .{ accessible_iface, "ChildCount" });
    defer count.deinit();
    var v = try count.reader.variant();
    try testing.expectEqual(@as(i32, @intCast(want.len)), try v.int32());
}

fn expectParentIn(h: *Harness, view: View, path: []const u8, want: []const u8, index: i32) !void {
    var a = try h.ok(view, path, properties_iface, "Get", "ss", .{ accessible_iface, "Parent" });
    defer a.deinit();
    var v = try a.reader.variant();
    try testing.expectEqualStrings(want, try refOf(&v));
    var i = try h.ok(view, path, accessible_iface, "GetIndexInParent", "", .{});
    defer i.deinit();
    try testing.expectEqual(index, try i.reader.int32());
}

test "#561: every window is a frame of the application, its nodes at paths of its own" {
    var h = try Harness.init();
    defer h.deinit();
    try expectChildrenIn(&h, two_view, root_path, &.{ window_path, w3 });
    try expectChildrenIn(&h, two_view, w3, &.{ w3_a, w3_c, w3_bad });
    try expectChildrenIn(&h, two_view, w3_a, &.{ w3_b, w3_a ++ "_1" });
    try expectParentIn(&h, two_view, w3, root_path, 1);
    try expectParentIn(&h, two_view, w3_a, w3, 0);
    try expectParentIn(&h, two_view, w3_a ++ "_1_0", w3_a ++ "_1", 0);
    // The main window's are as they were.
    try expectChildrenIn(&h, two_view, window_path, &.{ p_a, p_c, p_bad });
    try expectParentIn(&h, two_view, window_path, root_path, 0);
    // Its title, role and size.
    var name = try h.ok(two_view, w3, properties_iface, "Get", "ss", .{ accessible_iface, "Name" });
    defer name.deinit();
    var v = try name.reader.variant();
    try testing.expectEqualStrings("Settings", try v.string());
    var role = try h.ok(two_view, w3, accessible_iface, "GetRole", "", .{});
    defer role.deinit();
    try testing.expectEqual(@backingInt(roles.Role.frame), try role.reader.uint32());
    // Component in that window: scale 1 there, 2 in the main one.
    try expectExtentsIn(&h, two_view, w3_b, 1, .{ 10, 10, 40, 20 });
    try expectExtentsIn(&h, two_view, p_b, 1, .{ 5, 5, 20, 10 });
    // A window not open, or past the others: no object.
    try h.fails(two_view, path_prefix ++ "4/window", accessible_iface, "GetRole", "", .{}, "org.freedesktop.DBus.Error.UnknownMethod");
    try h.fails(two_view, path_prefix ++ "0/window", accessible_iface, "GetRole", "", .{}, "org.freedesktop.DBus.Error.UnknownMethod");
    try h.fails(two_view, path_prefix ++ "3/root", accessible_iface, "GetRole", "", .{}, "org.freedesktop.DBus.Error.UnknownMethod");
    try h.fails(test_view, w3, accessible_iface, "GetRole", "", .{}, "org.freedesktop.DBus.Error.UnknownMethod");
}

test "#561: what a screen reader asks of another window's node names that window" {
    var h = try Harness.init();
    defer h.deinit();
    var a = try h.ok(two_view, w3_b, action_iface, "DoAction", "i", .{@as(i32, 0)});
    defer a.deinit();
    try testing.expect(try a.reader.boolean());
    var g = try h.ok(two_view, w3_c, component_iface, "GrabFocus", "", .{});
    defer g.deinit();
    var m = try h.ok(two_view, p_b, action_iface, "DoAction", "i", .{@as(i32, 0)});
    defer m.deinit();
    const asked = h.bridge.takeRequests();
    try testing.expectEqual(3, asked.len);
    // The button's centre in that window's pixels (scale 1).
    try testing.expectEqual(Asked{ .window = 3, .request = .{ .click = .{ .x = 30, .y = 20 } } }, asked[0]);
    try testing.expectEqual(Asked{ .window = 3, .request = .{ .focus = @fromBackingInt(0xc) } }, asked[1]);
    try testing.expectEqual(Asked{ .window = 0, .request = .{ .click = .{ .x = 30, .y = 20 } } }, asked[2]);
}

test "#561 events: each window's from its own paths, Activate following the focus; windows coming and going are the application's children" {
    var h = try Harness.init();
    defer h.deinit();
    const main = toolbar(1, "");
    const settings = toolbar(0, "");
    const focused = toolbar(2, "");
    var others = [_]View{.{ .nodes = &settings, .window = 3 }};
    // The first frame: nothing, for either window.
    try h.expectFrame(.{ .nodes = &main, .others = &others }, "");
    // The focus moves in the other window: its paths.
    others[0].nodes = &focused;
    try h.expectFrame(.{ .nodes = &main, .others = &others },
        \\3/000000000000000c Object.StateChanged focused 1 "0"
        \\3/000000000000000c Focus.Focus  0 "0"
        \\
    );
    // The keyboard goes to it: the main one deactivated, it activated.
    others[0].active = true;
    try h.expectFrame(.{ .nodes = &main, .others = &others },
        \\3/window Object.StateChanged active 1 "0"
        \\3/window Window.Activate  0 "0"
        \\
    );
    // It closes, deactivated first; another opens.
    try h.expectFrame(.{ .nodes = &main },
        \\3/window Object.StateChanged active 0 "0"
        \\3/window Window.Deactivate  0 "0"
        \\root Object.ChildrenChanged remove 1 @3/window
        \\
    );
    const about = [_]View{.{ .nodes = &settings, .window = 5 }};
    try h.expectFrame(.{ .nodes = &main, .others = &about },
        \\root Object.ChildrenChanged add 1 @5/window
        \\
    );
    // Its tree is new: nothing for it until it changes.
    try h.expectFrame(.{ .nodes = &main, .others = &about }, "");
}

const w6 = path_prefix ++ "6/window";
const w7 = path_prefix ++ "7/window";

test "#926: the application's children in View.main_at's order: lock surfaces, then the main window, then the others" {
    var h = try Harness.init();
    defer h.deinit();
    const others = [_]View{
        .{ .nodes = &test_nodes, .title = "Lock Screen", .window = 7 },
        .{ .nodes = &test_nodes, .title = "Lock Screen", .window = 6 },
        other_view,
    };
    var view = test_view;
    view.others = &others;
    view.main_at = 2;
    try expectChildrenIn(&h, view, root_path, &.{ w7, w6, window_path, w3 });
    try expectParentIn(&h, view, w7, root_path, 0);
    try expectParentIn(&h, view, w6, root_path, 1);
    try expectParentIn(&h, view, window_path, root_path, 2);
    try expectParentIn(&h, view, w3, root_path, 3);
    var at = try h.ok(view, root_path, accessible_iface, "GetChildAtIndex", "i", .{@as(i32, 2)});
    defer at.deinit();
    try testing.expectEqualStrings(window_path, try refOf(&at.reader));
    // Past the others: the main window last.
    view.main_at = 9;
    try expectChildrenIn(&h, view, root_path, &.{ w7, w6, w3, window_path });
    try expectParentIn(&h, view, window_path, root_path, 3);
    try expectParentIn(&h, view, w3, root_path, 2);
}

test "#926: main_at null: the main window isn't the application's child, its paths unknown" {
    var h = try Harness.init();
    defer h.deinit();
    var view = two_view;
    view.main_at = null;
    try expectChildrenIn(&h, view, root_path, &.{w3});
    try expectParentIn(&h, view, w3, root_path, 0);
    try h.fails(view, window_path, accessible_iface, "GetRole", "", .{}, "org.freedesktop.DBus.Error.UnknownMethod");
    try h.fails(view, p_b, accessible_iface, "GetRole", "", .{}, "org.freedesktop.DBus.Error.UnknownMethod");
    try h.fails(view, p_b, action_iface, "DoAction", "i", .{@as(i32, 0)}, "org.freedesktop.DBus.Error.UnknownMethod");
    try testing.expectEqual(0, h.bridge.takeRequests().len);
    // The application still answers.
    var role = try h.ok(view, root_path, accessible_iface, "GetRole", "", .{});
    defer role.deinit();
    try testing.expectEqual(@backingInt(roles.Role.application), try role.reader.uint32());
}

test "#926 events: locked, the lock surfaces come first, the focused one first of all; unlocked, the order is back" {
    var h = try Harness.init();
    defer h.deinit();
    const main = toolbar(1, "");
    const settings = toolbar(0, "");
    const lock = toolbar(0, "");
    try h.expectFrame(.{ .nodes = &main, .others = &.{.{ .nodes = &settings, .window = 3 }} }, "");
    // Locked: two lock surfaces before the main window.
    var locked = [_]View{ .{ .nodes = &lock, .window = 6 }, .{ .nodes = &lock, .window = 7 }, .{ .nodes = &settings, .window = 3 } };
    try h.expectFrame(.{ .nodes = &main, .others = &locked, .main_at = 2 },
        \\root Object.ChildrenChanged add 0 @6/window
        \\root Object.ChildrenChanged add 1 @7/window
        \\
    );
    // The keyboard goes to the second: it moves to the front.
    std.mem.swap(View, &locked[0], &locked[1]);
    locked[0].active = true;
    try h.expectFrame(.{ .nodes = &main, .others = &locked, .main_at = 2 },
        \\root Object.ChildrenChanged remove 1 @7/window
        \\root Object.ChildrenChanged add 0 @7/window
        \\7/window Object.StateChanged active 1 "0"
        \\7/window Window.Activate  0 "0"
        \\
    );
    try expectChildrenIn(&h, .{ .nodes = &main, .others = &locked, .main_at = 2 }, root_path, &.{ w7, w6, window_path, w3 });
    // Unlocked: the lock surfaces go (the one with the keyboard
    // deactivated first), the main window first again.
    try h.expectFrame(.{ .nodes = &main, .others = &.{.{ .nodes = &settings, .window = 3 }} },
        \\7/window Object.StateChanged active 0 "0"
        \\7/window Window.Deactivate  0 "0"
        \\root Object.ChildrenChanged remove 0 @7/window
        \\root Object.ChildrenChanged remove 0 @6/window
        \\
    );
    try expectChildrenIn(&h, .{ .nodes = &main, .others = &.{.{ .nodes = &settings, .window = 3 }} }, root_path, &.{ window_path, w3 });
}

test "review of #926 events: the keyboard moving between windows: the one losing it deactivated before the other activated" {
    var h = try Harness.init();
    defer h.deinit();
    const main = toolbar(0, "");
    const settings = toolbar(0, "");
    var others = [_]View{.{ .nodes = &settings, .window = 3, .active = true }};
    try h.expectFrame(.{ .nodes = &main, .others = &others },
        \\3/window Object.StateChanged active 1 "0"
        \\3/window Window.Activate  0 "0"
        \\
    );
    // To the main window, whose tree goes first.
    others[0].active = false;
    try h.expectFrame(.{ .nodes = &main, .others = &others, .active = true },
        \\3/window Object.StateChanged active 0 "0"
        \\3/window Window.Deactivate  0 "0"
        \\window Object.StateChanged active 1 "0"
        \\window Window.Activate  0 "0"
        \\
    );
    // Locked: the keyboard on a lock surface, then on the other, which
    // moves to the front after the first is deactivated.
    var locked = [_]View{ .{ .nodes = &settings, .window = 6, .active = true }, .{ .nodes = &settings, .window = 7 }, others[0] };
    try h.expectFrame(.{ .nodes = &main, .others = &locked, .main_at = 2 },
        \\window Object.StateChanged active 0 "0"
        \\window Window.Deactivate  0 "0"
        \\root Object.ChildrenChanged add 0 @6/window
        \\root Object.ChildrenChanged add 1 @7/window
        \\6/window Object.StateChanged active 1 "0"
        \\6/window Window.Activate  0 "0"
        \\
    );
    std.mem.swap(View, &locked[0], &locked[1]);
    locked[0].active = true;
    locked[1].active = false;
    try h.expectFrame(.{ .nodes = &main, .others = &locked, .main_at = 2 },
        \\6/window Object.StateChanged active 0 "0"
        \\6/window Window.Deactivate  0 "0"
        \\root Object.ChildrenChanged remove 1 @7/window
        \\root Object.ChildrenChanged add 0 @7/window
        \\7/window Object.StateChanged active 1 "0"
        \\7/window Window.Activate  0 "0"
        \\
    );
}

test "review of #926 events: a window taken away with the keyboard is deactivated first: a lock surface, the main window" {
    var h = try Harness.init();
    defer h.deinit();
    const main = toolbar(0, "");
    const settings = toolbar(0, "");
    const others = [_]View{.{ .nodes = &settings, .window = 3 }};
    try h.expectFrame(.{ .nodes = &main, .others = &others }, "");
    const locked = [_]View{ .{ .nodes = &settings, .window = 7, .active = true }, others[0] };
    try h.expectFrame(.{ .nodes = &main, .others = &locked, .main_at = 1 },
        \\root Object.ChildrenChanged add 0 @7/window
        \\7/window Object.StateChanged active 1 "0"
        \\7/window Window.Activate  0 "0"
        \\
    );
    // Unlocked, the keyboard nowhere yet.
    try h.expectFrame(.{ .nodes = &main, .others = &others },
        \\7/window Object.StateChanged active 0 "0"
        \\7/window Window.Deactivate  0 "0"
        \\root Object.ChildrenChanged remove 0 @7/window
        \\
    );
    try h.expectFrame(.{ .nodes = &main, .others = &others, .active = true },
        \\window Object.StateChanged active 1 "0"
        \\window Window.Activate  0 "0"
        \\
    );
    // The main window closed (#563) with the keyboard: its view's
    // `active` no longer counts.
    try h.expectFrame(.{ .nodes = &main, .others = &others, .main_at = null, .active = true },
        \\window Object.StateChanged active 0 "0"
        \\window Window.Deactivate  0 "0"
        \\root Object.ChildrenChanged remove 0 @window
        \\
    );
}

test "review of #926 events: a window's removal dropped (the bus not reading) has the application's children read again" {
    var h = try Harness.init();
    defer h.deinit();
    const main = toolbar(0, "");
    const settings = toolbar(0, "");
    const two = [_]View{ .{ .nodes = &settings, .window = 3 }, .{ .nodes = &settings, .window = 5 } };
    try h.expectFrame(.{ .nodes = &main, .others = &two }, "");
    // Signals the bus hasn't read: the socket full, then the connection's
    // queue within a removal of its limit.
    const big = try testing.allocator.alloc(u8, 32 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const out = &h.bridge.conn.out;
    while (out.items.len == 0) try h.bridge.emit(.{ .kind = .property, .path = window_path, .detail = "accessible-name", .data = .{ .text = big[0 .. 64 << 10] } });
    const before = out.items.len;
    try h.bridge.emit(.{ .kind = .property, .path = window_path, .detail = "accessible-name", .data = .{ .text = big[0..100] } });
    const overhead = out.items.len - before - 100;
    out.shrinkRetainingCapacity(before);
    const limit = wire.default_max_message_len;
    try h.bridge.emit(.{ .kind = .property, .path = window_path, .detail = "accessible-name", .data = .{ .text = big[0 .. limit - 60 - before - overhead] } });
    try testing.expect(out.items.len <= limit and out.items.len > limit - 80);
    // Window 3 closes: its removal can't be queued.
    const one = [_]View{two[1]};
    const view: View = .{ .nodes = &main, .others = &one };
    _ = try h.bridge.frame(view);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const deadline = nowMs() + 10_000;
    while (h.bridge.conn.wantsWrite() and nowMs() < deadline) {
        try h.bridge.conn.flush();
        const s = try h.signals();
        defer testing.allocator.free(s);
        try got.appendSlice(testing.allocator, s);
    }
    try testing.expect(!h.bridge.conn.wantsWrite());
    try testing.expect(std.mem.find(u8, got.items, "remove") == null);
    // The next polls, no frame: the application's children are read
    // again (libatspi drops them at an add at -1), not left one too many.
    while (try h.bridge.poll(view)) {}
    const again = try h.signals();
    defer testing.allocator.free(again);
    try testing.expectEqualStrings("root Object.ChildrenChanged add -1 @window\n", again);
    try h.expectFrame(view, "");
}

test "review of #926: the main window closed while another stays (#563): screen readers hear it go at once" {
    const Ui = @import("../../core/Ui.zig");
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.accessibility = &h.bridge;
    const App = struct {
        fn build(_: *@This(), f: *Ui.Frame) !void {
            try f.describe(.{ .id = f.id(@src(), 0), .role = .button, .label = "OK", .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 2 } });
        }
    };
    var app: App = .{};
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(testing.io, &w, &app, App.build);
    const before = try h.signals();
    testing.allocator.free(before);
    w.inject(.close);
    w.advance(1000);
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(w.retired);
    const got = try h.signals();
    defer testing.allocator.free(got);
    try testing.expect(std.mem.find(u8, got, "root Object.ChildrenChanged remove 0 @window\n") != null);
}

test "#926 events: the main window taken away (main_at null) and back; nothing from its tree meanwhile" {
    var h = try Harness.init();
    defer h.deinit();
    const main = toolbar(1, "");
    const moved = toolbar(2, "");
    const settings = toolbar(0, "");
    const others = [_]View{.{ .nodes = &settings, .window = 3 }};
    try h.expectFrame(.{ .nodes = &main, .others = &others }, "");
    try h.expectFrame(.{ .nodes = &main, .others = &others, .main_at = null },
        \\root Object.ChildrenChanged remove 0 @window
        \\
    );
    // Its focus moves: not exported, nothing sent.
    try h.expectFrame(.{ .nodes = &moved, .others = &others, .main_at = null }, "");
    try h.expectFrame(.{ .nodes = &moved, .others = &others },
        \\root Object.ChildrenChanged add 0 @window
        \\
    );
    // Its tree is new: nothing for it until it changes.
    try h.expectFrame(.{ .nodes = &moved, .others = &others }, "");
}

test "#926: the first frame without a main window sends nothing; its tree isn't the frame's" {
    var h = try Harness.init();
    defer h.deinit();
    const main = toolbar(1, "");
    const moved = toolbar(2, "");
    const lock = toolbar(0, "");
    const others = [_]View{.{ .nodes = &lock, .window = 2 }};
    try h.expectFrame(.{ .nodes = &main, .others = &others, .main_at = null }, "");
    try h.expectFrame(.{ .nodes = &moved, .others = &others, .main_at = null }, "");
    try expectChildrenIn(&h, .{ .nodes = &moved, .others = &others, .main_at = null }, root_path, &.{path_prefix ++ "2/window"});
}

test "#926: past max_windows others, only max_windows exported, the main window after them" {
    var h = try Harness.init();
    defer h.deinit();
    var many: [max_windows + 1]View = undefined;
    for (&many, 0..) |*v, i| v.* = .{ .nodes = &test_nodes, .window = @intCast(i + 1) };
    const view: View = .{ .nodes = &test_nodes, .others = &many, .main_at = max_windows + 1 };
    var count = try h.ok(view, root_path, properties_iface, "Get", "ss", .{ accessible_iface, "ChildCount" });
    defer count.deinit();
    var v = try count.reader.variant();
    try testing.expectEqual(@as(i32, max_windows + 1), try v.int32());
    try expectParentIn(&h, view, window_path, root_path, max_windows);
    try h.fails(view, path_prefix ++ "17/window", accessible_iface, "GetRole", "", .{}, "org.freedesktop.DBus.Error.UnknownMethod");
}

test "#561: Ui.run exports every window; a click asked in another reaches that window's widget" {
    const Ui = @import("../../core/Ui.zig");
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 40, 20, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.accessibility = &h.bridge;
    const App = struct {
        clicks: [2]u32 = .{ 0, 0 },
        id: Id = .none,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            const r: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
            const id = f.id(@src(), 0);
            const k: usize = if (f.window_id == .main) 0 else 1;
            if ((try f.interact(id, r, .{ .click = true })).clicked) app.clicks[k] += 1;
            try f.describe(.{ .id = id, .role = .button, .label = if (k == 0) "OK" else "Apply", .bounds = r });
            app.id = id;
        }
    };
    var app: App = .{};
    const other = try ui.openWindow(.{ .title = "Settings", .width = 20, .height = 20 });
    w.advance(1000);
    try ui.run(testing.io, &w, &app, App.build);
    var buf: [max_path]u8 = undefined;
    const win_path = try std.fmt.bufPrint(&buf, path_prefix ++ "{d}/window", .{@backingInt(other)});
    // Asked through the bus while the app waits; answered by its loop.
    var args: std.ArrayList(u8) = .empty;
    defer args.deinit(testing.allocator);
    var wr: wire.Writer = .init(testing.allocator, &args);
    try wr.int32(0);
    var nbuf: [max_path]u8 = undefined;
    const button = try std.fmt.bufPrint(&nbuf, path_prefix ++ "{d}/{x:0>16}", .{ @backingInt(other), @backingInt(app.id) });
    const serial = try h.bus.call(.{ .path = button, .interface = action_iface, .member = "DoAction" }, .{ .signature = "i", .bytes = args.items });
    const children = try h.bus.call(.{ .path = root_path, .interface = accessible_iface, .member = "GetChildren" }, .{});
    w.advance(1000);
    try ui.run(testing.io, &w, &app, App.build);
    var r = try replyTo(&h.bus, serial);
    defer r.deinit(testing.allocator);
    var reader = r.message.reader();
    try testing.expect(try reader.boolean());
    try testing.expectEqual([2]u32{ 0, 1 }, app.clicks);
    var c = try replyTo(&h.bus, children);
    defer c.deinit(testing.allocator);
    var cr = c.message.reader();
    var list = try cr.array();
    try testing.expectEqualStrings(window_path, try refOf(&list));
    try testing.expectEqualStrings(win_path, try refOf(&list));
    try testing.expectEqual(null, list.peek());
}

test "#561: Ui.run sends another window's changes from its paths" {
    const Ui = @import("../../core/Ui.zig");
    var h = try Harness.init();
    defer h.deinit();
    var w: Headless = try .open(testing.allocator, 40, 20, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.accessibility = &h.bridge;
    // The other window's label changes on its third frame.
    const App = struct {
        frames: u32 = 0,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            var label: []const u8 = "Main";
            if (f.window_id != .main) {
                app.frames += 1;
                label = if (app.frames < 3) "Saved" else "Unsaved";
                if (app.frames < 4) f.redrawIn(10);
            }
            try f.describe(.{ .id = @fromBackingInt(0x5), .role = .label, .label = label, .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 } });
        }
    };
    var app: App = .{};
    const other = try ui.openWindow(.{ .title = "Settings", .width = 20, .height = 20 });
    w.advance(1000);
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.frames >= 3);
    var buf: [64]u8 = undefined;
    const got = try h.signals();
    defer testing.allocator.free(got);
    const want = try std.fmt.bufPrint(&buf, "{d}/0000000000000005 Object.PropertyChange accessible-name", .{@backingInt(other)});
    try testing.expect(std.mem.indexOf(u8, got, want) != null);
}

/// A document of `line_count` lines "line 0000012\n" (13 characters
/// each), read from anywhere (#747): about a billion characters, made
/// up as asked.
const BigDoc = struct {
    const line_len = 13;
    const line_count = 76_923_076;
    const total: u32 = line_len * line_count;
    reads: u32 = 0,
    /// Answers with a slice not of `out`: refused.
    stray: bool = false,

    fn char(k: u32) u8 {
        const col = k % line_len;
        if (col == line_len - 1) return '\n';
        if (col < 5) return "line "[col];
        var n = k / line_len;
        for (0..line_len - 2 - col) |_| n /= 10;
        return '0' + @as(u8, @intCast(n % 10));
    }

    fn read(ctx: *anyopaque, _: u32, _: semantics.Id, from: u32, to: u32, out: []u8) ?[]const u8 {
        const d: *BigDoc = @ptrCast(@alignCast(ctx));
        d.reads += 1;
        if (d.stray) return "line";
        const n = @min(to - from, out.len);
        for (out[0..n], 0..) |*b, i| b.* = char(from + @as(u32, @intCast(i)));
        return out[0..n];
    }

    /// Lines `first` up to `first + n`, as the window holds them.
    fn window(buf: []u8, first: u32, n: u32) []const u8 {
        for (buf[0 .. n * line_len], 0..) |*b, i| b.* = char(first * line_len + @as(u32, @intCast(i)));
        return buf[0 .. n * line_len];
    }
};

test "#747: a large document's window: count, caret and selection in the whole, text in and outside the window, by line and character" {
    var h = try Harness.init();
    defer h.deinit();
    var doc: BigDoc = .{};
    var buf: [50 * BigDoc.line_len]u8 = undefined;
    var nodes = [_]semantics.Node{mk(0x1, .document, "Notes", .{ .multiline = true }, null, 0)};
    const start = 10_000 * BigDoc.line_len;
    nodes[0].value = BigDoc.window(&buf, 10_000, 50);
    nodes[0].window = .{ .start = start, .total = BigDoc.total, .caret = start + 20, .anchor = start + 15 };
    var view: View = .{ .nodes = &nodes, .width = 400, .height = 300 };
    var count = try h.ok(view, p_one, properties_iface, "Get", "ss", .{ text_iface, "CharacterCount" });
    defer count.deinit();
    var cv = try count.reader.variant();
    try testing.expectEqual(@as(i32, @intCast(BigDoc.total)), try cv.int32());
    try expectInt(&h, view, p_one, text_iface, "GetCaretOffset", "", .{}, start + 20);
    var sel = try h.ok(view, p_one, text_iface, "GetSelection", "i", .{@as(i32, 0)});
    defer sel.deinit();
    try testing.expectEqual(start + 15, try sel.reader.int32());
    try testing.expectEqual(start + 20, try sel.reader.int32());
    // In the window: no read.
    try expectText(&h, view, p_one, start + 13, start + 25, "line 0010001");
    try expectAt(&h, view, p_one, start + 20, .line, "line 0010001\n", start + 13, start + 26);
    try testing.expectEqual(0, doc.reads);
    // Outside it, nothing to read from: unavailable.
    const invalid = "org.freedesktop.DBus.Error.InvalidArgs";
    try h.fails(view, p_one, text_iface, "GetText", "ii", .{ @as(i32, 13), @as(i32, 25) }, invalid);
    // Read from the app.
    view.source = .{ .ctx = &doc, .read = BigDoc.read };
    try expectText(&h, view, p_one, 13, 25, "line 0000001");
    const far: i32 = 60_000_000 * BigDoc.line_len + 7;
    // Seven digits: line 60,000,000 reads 0000000.
    try expectAt(&h, view, p_one, far, .line, "line 0000000\n", far - 7, far + 6);
    try expectAt(&h, view, p_one, far, .word, "0000000\n", far - 2, far + 6);
    try expectInt(&h, view, p_one, text_iface, "GetCharacterAtOffset", "i", .{far}, '0');
    try expectInt(&h, view, p_one, text_iface, "GetCharacterAtOffset", "i", .{@as(i32, @intCast(BigDoc.total))}, 0);
    // Asked past its end: up to it.
    try expectText(&h, view, p_one, @as(i32, @intCast(BigDoc.total)) - 3, @as(i32, @intCast(BigDoc.total)) + 100, "75\n");
    // A text's end read across the window's.
    try expectText(&h, view, p_one, start + 50 * 13 - 5, start + 50 * 13 + 4, "0049\nline");
    // Past the end, too much at once, and a read that isn't the app's.
    try h.fails(view, p_one, text_iface, "GetText", "ii", .{ @as(i32, @intCast(BigDoc.total)) + 1, @as(i32, -1) }, invalid);
    try h.fails(view, p_one, text_iface, "GetText", "ii", .{ @as(i32, 0), @as(i32, -1) }, "org.freedesktop.DBus.Error.LimitsExceeded");
    doc.stray = true;
    try h.fails(view, p_one, text_iface, "GetText", "ii", .{ @as(i32, 13), @as(i32, 25) }, invalid);
}

test "review of #762: a large text's pieces are whole: the character at the window's end read, words and lines past its edges found or refused" {
    var h = try Harness.init();
    defer h.deinit();
    const Doc = struct {
        text: []const u8,
        window: u32 = 99,
        fn read(ctx: *anyopaque, window: u32, _: semantics.Id, from: u32, to: u32, out: []u8) ?[]const u8 {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            d.window = window;
            const got = d.text[from..@min(to, d.text.len)];
            @memcpy(out[0..got.len], got);
            return out[0..got.len];
        }
    };
    var doc: Doc = .{ .text = "hello world\nnext" };
    var nodes = [_]semantics.Node{mk(0x1, .document, "Notes", .{ .multiline = true }, null, 0)};
    nodes[0].value = "lo wor";
    nodes[0].window = .{ .start = 3, .total = 16, .caret = 3, .anchor = 3 };
    var view: View = .{ .nodes = &nodes, .width = 400, .height = 300, .source = .{ .ctx = &doc, .read = Doc.read } };
    try expectAt(&h, view, p_one, 9, .char, "l", 9, 10);
    try expectAt(&h, view, p_one, 4, .word, "hello ", 0, 6);
    try expectAt(&h, view, p_one, 8, .line, "hello world\n", 0, 12);
    try expectAt(&h, view, p_one, 16, .char, "", 16, 16);
    try testing.expectEqual(0, doc.window); // the main window's node
    // Another window's view: its number.
    doc.window = 99;
    view.window = 3;
    try expectAt(&h, view, p_one, 9, .char, "l", 9, 10);
    try testing.expectEqual(3, doc.window);
    view.window = 0;
    // A line longer than is read at once, asked in its middle: refused,
    // never cut at what was read.
    const long = try testing.allocator.alloc(u8, 5000);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    var big: Doc = .{ .text = long };
    nodes[0].value = "xxxx";
    nodes[0].window = .{ .start = 0, .total = 5000, .caret = 0, .anchor = 0 };
    view.source = .{ .ctx = &big, .read = Doc.read };
    try h.fails(view, p_one, text_iface, "GetStringAtOffset", "iu", .{ @as(i32, 3000), @as(u32, @backingInt(atspi_text.Granularity.line)) }, "org.freedesktop.DBus.Error.LimitsExceeded");
    // In its window, read around again, still cut: refused too.
    nodes[0].value = long[2900..3100];
    nodes[0].window = .{ .start = 2900, .total = 5000, .caret = 2900, .anchor = 2900 };
    try h.fails(view, p_one, text_iface, "GetStringAtOffset", "iu", .{ @as(i32, 3000), @as(u32, @backingInt(atspi_text.Granularity.line)) }, "org.freedesktop.DBus.Error.LimitsExceeded");
}

test "review of #762: a large text's edits go once per generation, past the budget over turns; its caret compared in characters across modes" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = [_]semantics.Node{mk(0xe, .document, "Notes", .{ .multiline = true }, null, 0)};
    nodes[0].value = "ëx";
    nodes[0].caret = .{ .at = 2, .anchor = 2 }; // byte 2: character 1
    try h.expectFrame(.{ .nodes = &nodes }, "");
    try h.expectFrame(.{ .nodes = &nodes }, "");
    // Now a large text, its caret at character 2.
    nodes[0].window = .{ .total = 2, .caret = 2, .anchor = 2 };
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000e Object.TextCaretMoved  2 i0
        \\
    );
    // And back: byte 2 is character 1, a move (2 as both, not one).
    nodes[0].window = null;
    nodes[0].caret = .{ .at = 2, .anchor = 2 };
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000e Object.TextCaretMoved  1 i0
        \\
    );
    nodes[0].caret = .{ .at = 3, .anchor = 3 };
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000e Object.TextCaretMoved  2 i0
        \\
    );
    // One frame's edits, its tree sent twice: told once.
    const one = [_]semantics.TextEdit{.{ .at = 0, .inserted = "a" }};
    nodes[0].caret = null;
    nodes[0].window = .{ .total = 3, .caret = 2, .anchor = 2, .edits = &one, .generation = 5 };
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000e Object.TextChanged insert 0 +1 "a"
        \\
    );
    try h.expectFrame(.{ .nodes = &nodes }, "");
    // The same edit, another frame's: told again.
    nodes[0].window.?.generation = 6;
    nodes[0].window.?.total = 4;
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000e Object.TextChanged insert 0 +1 "a"
        \\
    );
    // More than a turn takes: all of them, once, over turns.
    var lots: [events.max_events + 1]semantics.TextEdit = @splat(.{ .at = 0, .inserted = "b" });
    nodes[0].window.?.edits = &lots;
    nodes[0].window.?.generation = 7;
    while (try h.bridge.frame(.{ .nodes = &nodes })) _ = try h.bridge.poll(.{ .nodes = &nodes });
    const got = try h.signals();
    defer testing.allocator.free(got);
    try testing.expectEqual(lots.len, std.mem.count(u8, got, "insert 0 +1"));
}

test "#747: a large document's caret moves and the app's edits go as events, its window scrolling sends none" {
    var h = try Harness.init();
    defer h.deinit();
    var buf: [50 * BigDoc.line_len]u8 = undefined;
    var nodes = [_]semantics.Node{mk(0xe, .document, "Notes", .{ .multiline = true }, null, 0)};
    nodes[0].value = BigDoc.window(&buf, 0, 50);
    nodes[0].window = .{ .total = BigDoc.total, .caret = 3, .anchor = 3 };
    try h.expectFrame(.{ .nodes = &nodes }, "");
    // Scrolled far down, the caret with it: a caret move, no text change.
    var buf2: [50 * BigDoc.line_len]u8 = undefined;
    nodes[0].value = BigDoc.window(&buf2, 60_000_000, 50);
    nodes[0].window = .{ .start = 60_000_000 * BigDoc.line_len, .total = BigDoc.total, .caret = 780_000_005, .anchor = 780_000_005 };
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000e Object.TextCaretMoved  780000005 i0
        \\
    );
    // An edit: what the app says, not a diff; a selection made.
    const edits = [_]semantics.TextEdit{.{ .at = 780_000_005, .removed = 2, .inserted = "zë" }};
    nodes[0].window.?.edits = &edits;
    nodes[0].window.?.caret = 780_000_007;
    try h.expectFrame(.{ .nodes = &nodes },
        \\000000000000000e Object.TextChanged delete 780000005 +2 ""
        \\000000000000000e Object.TextChanged insert 780000005 +2 "zë"
        \\000000000000000e Object.TextCaretMoved  780000007 i0
        \\000000000000000e Object.TextSelectionChanged  0 ""
        \\
    );
}

test "#831: a point on a node's part scrolled out finds what's under it, not the node" {
    var h = try Harness.init();
    defer h.deinit();
    // The button half scrolled out: shown only on its right half.
    var nodes = test_nodes;
    nodes[1].shown = rect(30, 10, 20, 20);
    const view: View = .{ .nodes = &nodes, .title = "Test", .width = 400, .height = 320, .scale = 2, .active = true };
    // (12, 10) logical is (24, 20) pixels: the button's hidden half.
    var hidden = try h.ok(view, window_path, component_iface, "GetAccessibleAtPoint", "iiu", .{ @as(i32, 12), @as(i32, 10), @as(u32, 1) });
    defer hidden.deinit();
    try testing.expectEqualStrings(path_prefix ++ "000000000000000a", try hidden.ref());
    var shown = try h.ok(view, window_path, component_iface, "GetAccessibleAtPoint", "iiu", .{ @as(i32, 20), @as(i32, 10), @as(u32, 1) });
    defer shown.deinit();
    try testing.expectEqualStrings(p_b, try shown.ref());
}

test "#831 review: DoAction on a node half scrolled out clicks its shown part" {
    var h = try Harness.init();
    defer h.deinit();
    var nodes = test_nodes;
    nodes[1].shown = rect(30, 10, 20, 20); // the button's right half
    const view: View = .{ .nodes = &nodes, .title = "Test", .width = 400, .height = 320, .scale = 2, .active = true };
    var a = try h.ok(view, p_b, action_iface, "DoAction", "i", .{@as(i32, 0)});
    defer a.deinit();
    try testing.expect(try a.reader.boolean());
    const asked = h.bridge.takeRequests();
    try testing.expectEqual(Asked{ .request = .{ .click = .{ .x = 40, .y = 20 } } }, asked[0]);
}
