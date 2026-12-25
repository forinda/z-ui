// SPDX-License-Identifier: MIT

//! The app's line to the desktop portals (xdg-desktop-portal): one
//! session bus connection, owned by `Ui` (`Ui.desktop`) and polled by
//! `Ui.run`, that every portal zui talks to goes over (`call` sends to
//! the portal's object). It carries the Settings portal (the desktop's
//! color scheme, accent, contrast, reduced motion, caret blink and
//! double-click time, read once and then followed as they change), the
//! OpenURI portal (`openUri`, `openFile`, `openDirectory`), the
//! FileChooser portal (`chooseFile`: open, save and folder dialogs,
//! answered like an open, with the paths chosen), the Screenshot portal
//! (`pickColor`: the desktop's eyedropper, answered like an open, with
//! the color; `canPickColor` asks its version once, lazily), the Print
//! portal (`preparePrint`: the print dialog, answered like an open, with
//! its settings, page setup and token; `printPdf`: a PDF in a sealed
//! memfd sent to print, answered like an open), the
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
//! The keyring (`storeSecret`, `lookUpSecret`, `deleteSecret`):
//! the Secret Service API's ops, one at a time, answered in
//! `keyring.answers` (SecretService.zig).
//!
//! Single instance (`claim`, application.zig): the app id asked of the
//! bus at startup (blocking, `claim_timeout_ms`); the first instance
//! answers `org.freedesktop.Application` at the id's path, every call
//! checked, and keeps what other launches ask for the next frame; a
//! second launch calls the owner's `Open` or `Activate` and goes.
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Settings.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.FileChooser.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Screenshot.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Print.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Inhibit.html;
//! https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Notification.html;
//! https://specifications.freedesktop.org/notification-spec/latest/;
//! https://specifications.freedesktop.org/desktop-entry-spec/latest/dbus.html;
//! https://specifications.freedesktop.org/secret-service-spec/latest/;
//! https://dbus.freedesktop.org/doc/dbus-specification.html (match rules).
//!
//! Linux only (the D-Bus client is).

const std = @import("std");
const linux = std.os.linux;
const Connection = @import("../dbus/Connection.zig");
const wire = @import("../dbus/wire.zig");
const settings = @import("settings.zig");
const open_uri = @import("open_uri.zig");
const file_chooser = @import("file_chooser.zig");
const screenshot = @import("screenshot.zig");
const print = @import("print.zig");
const Inhibit = @import("inhibit.zig").Inhibit;
const notification = @import("notification.zig");
const application = @import("application.zig");
const TrayItem = @import("TrayItem.zig");
const GlobalShortcuts = @import("GlobalShortcuts.zig");
const SecretService = @import("SecretService.zig");
const secrets = @import("secrets.zig");
const tray_wire = @import("tray.zig");
const app_id = @import("../app_id.zig");
const System = settings.System;
const log = std.log.scoped(.portal);

const Desktop = @This();

gpa: std.mem.Allocator,
/// The parent window portal calls name (`setParent`, `setParentIn`):
/// `wayland:<handle>` or `x11:<xid>`, or empty for none.
parent_buf: [8 + 255]u8 = undefined,
parent_len: usize = 0,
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
/// Opens and file dialogs sent and not yet answered (`openUri`,
/// `openFile`, `openDirectory`, `chooseFile`).
opens: std.ArrayList(Open) = .empty,
/// Opens answered, oldest first, for the next frame (`Frame.opened`
/// takes them).
opened: std.ArrayList(open_uri.Opened) = .empty,
/// File dialogs answered, oldest first, for the next frame
/// (`Frame.chosen` takes them); their paths in `chosen_arena`.
chosen: std.ArrayList(file_chooser.Chosen) = .empty,
chosen_arena: std.heap.ArenaAllocator.State = .init,
/// Colors picked from the screen (`pickColor`) answered, oldest first,
/// for the next frame (`Frame.picked_colors` takes them).
picked: std.ArrayList(screenshot.Picked) = .empty,
/// Print dialogs (`preparePrint`) answered, oldest first, for the next
/// frame (`Frame.print_setups` takes them); their strings in
/// `prepared_arena`.
prepared: std.ArrayList(print.Prepared) = .empty,
prepared_arena: std.heap.ArenaAllocator.State = .init,
/// Pages sent to print (`printPdf`) answered, oldest first, for the
/// next frame (`Frame.printed`).
printed: std.ArrayList(print.Printed) = .empty,
/// Whether the Screenshot portal can pick colors (`canPickColor`).
pick_color: PickColor = .unknown,
/// `Properties.Get` of the Screenshot portal's version, on its way; 0
/// when none is.
pick_color_serial: u32 = 0,
/// `pick_color` changed since `Ui.run` last looked: a frame shows it.
pick_color_news: bool = false,
/// The id the next open or file dialog gets; never 0.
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
/// Notifications sent and not withdrawn or closed, oldest first: at most
/// `max_notes` live, and the stale ones whose call is still on its way.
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

/// The path `org.freedesktop.Application` is exported at (`claim`, the
/// first instance); empty when it isn't.
app_path_buf: [application.max_path]u8 = undefined,
app_path_len: u16 = 0,
/// Calls from other launches, oldest first, for the next frame
/// (`Frame.activations` takes them); at most `max_activations`, in
/// `activation_arena`.
activations: std.ArrayList(application.Activation) = .empty,
/// How many of `activations` had their token given to the window
/// (`Ui.run`, as they come: a hidden window draws no frame to take
/// them); 0 again when they're cleared.
activated: usize = 0,
activation_arena: std.heap.ArenaAllocator.State = .init,
/// The app's URL schemes (`Ui.url_schemes`), borrowed: URIs with them
/// are taken in `Open` as they came, and a second launch hands them on
/// as they are (`application.isAppUri`).
url_schemes: []const []const u8 = &.{},
/// #666: the launch's environment (`KEY=value`), handed to the running
/// instance with the working folder by `claim` (`Ui.singleInstance`
/// sets it); borrowed.
hand_off_environ: []const []const u8 = &.{},
/// #931: the launch's X11 startup id (`DESKTOP_STARTUP_ID`), handed to
/// the running instance as `desktop-startup-id` by `claim`
/// (`Ui.singleInstance` sets it); borrowed.
hand_off_startup_id: []const u8 = "",
/// The tray icon (`setTray`, `Frame.tray`): its item, whether a tray
/// shows it, what the user did with it (`tray.events`).
tray: TrayItem,
/// Shortcuts bound system wide (`setShortcuts`, `Frame.globalShortcuts`):
/// the session, and the presses heard (`shortcuts.activated`).
shortcuts: GlobalShortcuts,
/// The keyring (`storeSecret`, `lookUpSecret`, `deleteSecret`): the
/// Secret Service's ops and their answers.
keyring: SecretService,

/// What is known of the Screenshot portal's `PickColor`: not asked yet,
/// asked, there (version 2 or later), or not.
pub const PickColor = enum { unknown, asking, ready, none };

/// What `claim` found.
pub const Instance = application.Instance;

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
    /// While a replacement's Notify is on its way: the default action of
    /// the notification the server still shows, which a click on it
    /// reports (the server's signals keep their order with its reply).
    /// Owned.
    replaced_default: ?[]u8 = null,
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
    /// What it is: an open, a file dialog (the most paths its answer
    /// gives), a color pick, a print dialog or pages sent to print.
    kind: Kind = .open,
};

/// What a Request was made for.
const Kind = union(enum) { open, chooser: usize, color, prepare, print };

/// The portal's bus name.
pub const bus_name = "org.freedesktop.portal.Desktop";
/// The object every portal interface is on.
pub const object_path = "/org/freedesktop/portal/desktop";
const settings_iface = "org.freedesktop.portal.Settings";
const open_uri_iface = "org.freedesktop.portal.OpenURI";
const file_chooser_iface = "org.freedesktop.portal.FileChooser";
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
/// oldest is taken off the screen.
// ponytail: an app with more live notifications than this loses the
// oldest; a hash map by id if one needs more.
const max_notes = 32;
/// The most actions kept between frames; more are dropped.
const max_actions = 32;
const request_match = "type='signal',sender='" ++ bus_name ++ "',interface='" ++ request_iface ++ "',member='Response'";
const match_rule = "type='signal',sender='" ++ bus_name ++ "',path='" ++ object_path ++ "',interface='" ++ settings_iface ++ "',member='SettingChanged'";
/// How long `claim` waits for the bus to answer RequestName, and for
/// the running instance to take the arguments.
// ponytail: a running instance that hangs makes a second launch wait
// this long, then run as an instance of its own (without the name).
const claim_timeout_ms = 2000;
/// The most activations kept between frames; past it calls are refused
/// (`LimitsExceeded`).
const max_activations = 16;
const introspectable_iface = "org.freedesktop.DBus.Introspectable";
const app_introspection =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
    \\ "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\  <interface name="org.freedesktop.Application">
    \\    <method name="Activate"><arg type="a{sv}" name="platform_data" direction="in"/></method>
    \\    <method name="Open"><arg type="as" name="uris" direction="in"/><arg type="a{sv}" name="platform_data" direction="in"/></method>
    \\    <method name="ActivateAction"><arg type="s" name="action_name" direction="in"/><arg type="av" name="parameter" direction="in"/><arg type="a{sv}" name="platform_data" direction="in"/></method>
    \\  </interface>
    \\  <interface name="org.freedesktop.DBus.Introspectable"/>
    \\  <interface name="org.freedesktop.DBus.Peer"/>
    \\</node>
    \\
;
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
        if (d.settings_serial == 0 or d.gone or left <= 0) break;
        var fds = [_]linux.pollfd{.{ .fd = d.conn.fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, @intCast(left));
    }
    return d;
}

/// Takes `conn`, connected to a bus, and sends the AddMatch for
/// `SettingChanged`, then `ReadAll`; `poll` takes their answers. Closes
/// `conn` on failure.
pub fn start(gpa: std.mem.Allocator, conn: Connection) Connection.Error!Desktop {
    var d: Desktop = .{ .gpa = gpa, .conn = conn, .tray = .{ .gpa = gpa }, .shortcuts = .{ .gpa = gpa }, .keyring = .{ .gpa = gpa } };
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

/// Stores `secret` for `key` in the keyring's default collection,
/// replacing one there, `label` naming it in the keyring's UI
/// (SecretService.zig). Returns the op's id at once; its answer comes
/// later in `keyring.answers` (`Frame.secrets`).
pub fn storeSecret(d: *Desktop, key: secrets.Key, secret: []const u8, label: []const u8) secrets.StartError!u32 {
    return d.secretOp(.store, key, label, secret);
}

/// Looks up `key`'s secret, unlocked through the desktop's prompt when
/// it must be; as `storeSecret`.
pub fn lookUpSecret(d: *Desktop, key: secrets.Key) secrets.StartError!u32 {
    return d.secretOp(.look_up, key, "", "");
}

/// Deletes every item filed under `key`; as `storeSecret`.
pub fn deleteSecret(d: *Desktop, key: secrets.Key) secrets.StartError!u32 {
    return d.secretOp(.delete, key, "", "");
}

fn secretOp(d: *Desktop, op: secrets.Op, key: secrets.Key, label: []const u8, secret: []const u8) secrets.StartError!u32 {
    if (d.gone) return error.NoKeyring;
    const id = d.next_id;
    d.keyring.start(&d.conn, id, op, key, label, secret) catch |e| switch (e) {
        error.OutOfMemory, error.InvalidKey, error.TooLarge, error.Busy => |se| return se,
        else => |ce| {
            _ = try d.lose(ce);
            return error.NoKeyring;
        },
    };
    d.next_id +%= 1;
    if (d.next_id == 0) d.next_id = 1;
    return id;
}

/// Hangs up and frees everything.
pub fn deinit(d: *Desktop) void {
    for (d.opens.items) |o| d.freeOpen(o);
    d.opens.deinit(d.gpa);
    for (d.inhibits.items) |i| d.gpa.free(i.handle);
    d.inhibits.deinit(d.gpa);
    d.opened.deinit(d.gpa);
    d.chosen.deinit(d.gpa);
    d.chosen_arena.promote(d.gpa).deinit();
    d.picked.deinit(d.gpa);
    d.prepared.deinit(d.gpa);
    d.prepared_arena.promote(d.gpa).deinit();
    d.printed.deinit(d.gpa);
    for (d.notes.items) |n| d.freeNote(n);
    d.notes.deinit(d.gpa);
    d.actions.deinit(d.gpa);
    d.activations.deinit(d.gpa);
    d.activation_arena.promote(d.gpa).deinit();
    d.tray.deinit();
    d.shortcuts.deinit();
    d.keyring.deinit();
    d.conn.deinit();
    d.* = undefined;
}

/// The fd a frame loop waits on: readable when a message came. -1 once
/// the bus is gone (and the connection closed).
pub fn fd(d: *const Desktop) linux.fd_t {
    return if (d.gone) -1 else d.conn.fd;
}

/// Whether calls wait to be sent (the bus is slow to read): `poll`
/// sends them, so poll again soon.
pub fn wantsWrite(d: *const Desktop) bool {
    return !d.gone and d.conn.wantsWrite();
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
    writeOpen(&w, d.parentWindow(), uri) catch |e| return if (e == error.Invalid) error.UnsafeUri else error.OutOfMemory; // UTF-8 without NULs: check said so
    return d.request(open_uri_iface, "OpenURI", .{ .signature = "ssa{sv}", .bytes = body.items }, .open);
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

/// The window portal dialogs open over (their `parent_window`): an
/// xdg-foreign handle (`Window.exportHandle`) as `wayland:<handle>`; null
/// for none (an empty parent: the dialog a window of its own). `Ui.run`
/// sets it to the handle of the window each frame is built for.
pub fn setParent(d: *Desktop, handle: ?[]const u8) void {
    d.setParentIn("wayland", handle);
}

/// `setParent` for a window of another kind (`kind`: the handle's
/// prefix, the portal spec's "Parent window identifiers"): `x11` with
/// an X11 window's XID in hex (`x11/Window.exportHandle`), `wayland`
/// as `setParent`. A handle that doesn't fit: none.
pub fn setParentIn(d: *Desktop, kind: []const u8, handle: ?[]const u8) void {
    const h = handle orelse "";
    if (h.len == 0 or kind.len + 1 + h.len > d.parent_buf.len) {
        d.parent_len = 0;
        return;
    }
    @memcpy(d.parent_buf[0..kind.len], kind);
    d.parent_buf[kind.len] = ':';
    @memcpy(d.parent_buf[kind.len + 1 ..][0..h.len], h);
    d.parent_len = kind.len + 1 + h.len;
}

/// What `setParent` set: the parent window portal calls send.
fn parentWindow(d: *const Desktop) []const u8 {
    return d.parent_buf[0..d.parent_len];
}

/// Shows the desktop's file dialog for `mode` (`FileChooser`). Returns at
/// once with the dialog's id; what the user chose comes later in
/// `chosen` (`Frame.chosen`). `InvalidOptions` when `options` can't be
/// sent (`file_chooser.write`): nothing is sent.
pub fn chooseFile(d: *Desktop, mode: file_chooser.Mode, options: file_chooser.Options) file_chooser.Error!u32 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    file_chooser.write(&w, d.parentWindow(), mode, options) catch |e| return if (e == error.Invalid) error.InvalidOptions else error.OutOfMemory;
    const max: usize = if (options.multiple and mode != .save) file_chooser.max_paths else 1;
    return d.request(file_chooser_iface, file_chooser.member(mode), .{ .signature = "ssa{sv}", .bytes = body.items }, .{ .chooser = max });
}

/// Asks the Screenshot portal for a color from anywhere on screen
/// (`PickColor`: the desktop's own eyedropper). Returns at once with
/// the pick's id; the color (or cancelled, failed) comes later in
/// `picked` (`Frame.picked_colors`). `NoPortal` once the bus is gone.
pub fn pickColor(d: *Desktop) error{ OutOfMemory, NoPortal }!u32 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    w.string(d.parentWindow()) catch return error.OutOfMemory; // printable ASCII or "": a D-Bus string
    w.endArray(w.beginArray('{') catch return error.OutOfMemory) catch return error.OutOfMemory;
    return d.request(screenshot.interface, "PickColor", .{ .signature = "sa{sv}", .bytes = body.items }, .color);
}

/// Whether the Screenshot portal can pick colors. The first call asks
/// for its version (nothing waited for) and says false; a later one says
/// what it answered (`pick_color_news` set when it comes). Out of memory
/// it isn't asked, and is the next time.
// ponytail: the version is the portal frontend's: a backend without
// PickColor (some wlroots setups) still says 2, and every pick fails
// (GTK reads it the same way).
pub fn canPickColor(d: *Desktop) error{OutOfMemory}!bool {
    if (d.gone) return false;
    if (d.pick_color == .unknown) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(d.gpa);
        var w: wire.Writer = .init(d.gpa, &body);
        w.string(screenshot.interface) catch return error.OutOfMemory; // D-Bus strings: only memory fails
        w.string("version") catch return error.OutOfMemory;
        d.pick_color_serial = d.conn.call(.{ .destination = bus_name, .path = object_path, .interface = "org.freedesktop.DBus.Properties", .member = "Get" }, .{ .signature = "ss", .bytes = body.items }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // This call alone: no picking, the rest goes on.
            error.NoFdPassing, error.Invalid => {
                log.info("the session bus can't take the Screenshot portal's version ({t})", .{e});
                d.pick_color = .none;
                return false;
            },
            else => return d.lose(e),
        };
        d.pick_color = .asking;
    }
    return d.pick_color == .ready;
}

/// Shows the desktop's print dialog (the Print portal's
/// `PreparePrint`). Returns at once with the dialog's id; what the user
/// chose comes later in `prepared` (`Frame.print_setups`).
/// `InvalidOptions` when a string isn't a D-Bus string: nothing is sent.
pub fn preparePrint(d: *Desktop, options: print.Options) print.Error!u32 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    print.writePrepare(&w, d.parentWindow(), options) catch |e| return if (e == error.Invalid) error.InvalidOptions else error.OutOfMemory;
    return d.request(print.interface, "PreparePrint", .{ .signature = "ssa{sv}a{sv}a{sv}", .bytes = body.items }, .prepare);
}

/// Sends `pdf` to print (the Print portal's `Print`) as a sealed memfd,
/// with the `token` a print dialog answered (none: the portal asks
/// first). Returns at once with the job's id; how it went comes later
/// in `printed` (`Frame.printed`). `NoPortal` once the bus is gone,
/// when it can't pass fds or when the memfd can't be made but for want
/// of memory (`OutOfMemory`).
pub fn printPdf(d: *Desktop, title: []const u8, token: ?u32, modal: bool, pdf: []const u8) print.Error!u32 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    print.writePrint(&w, d.parentWindow(), title, token, modal) catch |e| return if (e == error.Invalid) error.InvalidOptions else error.OutOfMemory;
    if (d.gone) return error.NoPortal;
    const file = try sealedFile(pdf);
    defer _ = linux.close(file); // the connection sends a copy
    return d.request(print.interface, "Print", .{ .signature = "ssha{sv}", .bytes = body.items, .fds = &.{file} }, .print);
}

/// Whether pages can be sent to print (`printPdf`): the bus is there
/// and passes fds. `Frame.printPages` asks before it writes the PDF.
pub fn canPrint(d: *const Desktop) bool {
    return !d.gone and d.conn.unix_fds;
}

/// `bytes` in a memfd sealed against writes, growing and shrinking,
/// read from its start: what the portal reads can't change under it.
/// `memfdError` (logged at info) when it can't be made.
// ponytail: the whole PDF in memory twice (the frame's and the memfd);
// write it into the memfd as it's made if documents get big.
fn sealedFile(bytes: []const u8) print.Error!linux.fd_t {
    const rc = linux.memfd_create("zui-print", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
    if (linux.errno(rc) != .SUCCESS) {
        log.info("no memfd for the pages to print ({t})", .{linux.errno(rc)});
        return memfdError(linux.errno(rc));
    }
    const file: linux.fd_t = @intCast(rc);
    var done: usize = 0;
    while (done < bytes.len) {
        const n = linux.write(file, bytes[done..].ptr, bytes.len - done);
        switch (linux.errno(n)) {
            .SUCCESS => done += n,
            .INTR => {},
            else => |e| {
                log.info("the pages to print can't be written ({t})", .{e});
                _ = linux.close(file);
                return memfdError(e);
            },
        }
    }
    const seals = linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_WRITE | linux.F.SEAL_SEAL;
    if (linux.errno(linux.fcntl(file, linux.F.ADD_SEALS, seals)) != .SUCCESS or linux.errno(linux.lseek(file, 0, linux.SEEK.SET)) != .SUCCESS) {
        log.info("the pages to print can't be sealed", .{});
        _ = linux.close(file);
        return error.NoPortal;
    }
    return file;
}

/// How a memfd that can't be made or filled fails: out of memory, or no
/// way to hand the portal the pages.
fn memfdError(e: linux.E) print.Error {
    return if (e == .NOMEM) error.OutOfMemory else error.NoPortal;
}

/// Forgets the answered print dialogs and jobs (`Frame.print_setups`
/// and `Frame.printed` copied them).
pub fn clearPrints(d: *Desktop) void {
    d.prepared.clearRetainingCapacity();
    d.printed.clearRetainingCapacity();
    var arena = d.prepared_arena.promote(d.gpa);
    _ = arena.reset(.retain_capacity);
    d.prepared_arena = arena.state;
}

/// Forgets the answered picks (`Frame.picked_colors` copied them).
pub fn clearPicked(d: *Desktop) void {
    d.picked.clearRetainingCapacity();
}

/// Forgets the answered dialogs (`Frame.chosen` copied them).
pub fn clearChosen(d: *Desktop) void {
    d.chosen.clearRetainingCapacity();
    var arena = d.chosen_arena.promote(d.gpa);
    _ = arena.reset(.retain_capacity);
    d.chosen_arena = arena.state;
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
    if (reuse == null) {
        // Full: the oldest is taken off the screen, which only its record
        // can do, before the new one comes.
        // ponytail: notes past the cap stay while their Notify's reply is
        // on its way (to close them then); each is a call the bus has.
        var live: usize = 0;
        var oldest: ?usize = null;
        for (d.notes.items, 0..) |note, k| if (!note.stale) {
            live += 1;
            if (oldest == null) oldest = k;
        };
        if (live >= max_notes) try d.takeAway(oldest.?);
        try d.notes.ensureUnusedCapacity(d.gpa, 1);
    }
    const id: []u8 = if (reuse == null) try d.gpa.dupe(u8, n.id) else &.{};
    errdefer d.gpa.free(id);
    const serial = (switch (d.notifier) {
        .portal => d.call(notification_iface, "AddNotification", .{ .signature = "sa{sv}", .bytes = body.items }),
        .server => d.callServer("Notify", .{ .signature = "susssasa{sv}i", .bytes = body.items }),
    }) catch |e| return d.notifyFailed(e);
    if (reuse) |i| {
        const note = &d.notes.items[i];
        if (note.replaced_default == null) note.replaced_default = note.default_action else d.gpa.free(note.default_action);
        note.default_action = default_action;
        note.serial = serial;
        return;
    }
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
    try d.takeAway(i);
}

/// Takes note `i` off the screen and forgets it; the server's one not
/// numbered yet is closed when its number comes.
fn takeAway(d: *Desktop, i: usize) notification.Error!void {
    const note = &d.notes.items[i];
    if (d.notifier == .portal) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(d.gpa);
        var w: wire.Writer = .init(d.gpa, &body);
        w.string(note.id) catch return error.OutOfMemory; // checked when it was sent
        _ = d.call(notification_iface, "RemoveNotification", .{ .signature = "s", .bytes = body.items }) catch |e| return d.notifyFailed(e);
        d.freeNote(d.notes.orderedRemove(i));
        return;
    }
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
    if (note.replaced_default) |a| d.gpa.free(a);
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
    if (note.replaced_default) |a| { // the server shows the replacement now
        d.gpa.free(a);
        note.replaced_default = null;
    }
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
        try d.addAction(note.id, if (std.mem.eql(u8, action, notification.fdo_default)) note.replaced_default orelse note.default_action else action);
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

/// The window the portal's dialogs (an app chooser, a file dialog)
/// belong to: none.
// ponytail: no xdg-activation token (`activation_token`) yet, so the app
// an open starts may not get the focus.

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
    writeOpen(&w, d.parentWindow(), null) catch |e| return if (e == error.Invalid) error.UnsafeUri else error.OutOfMemory;
    return d.request(open_uri_iface, member, .{ .signature = "sha{sv}", .bytes = body.items, .fds = &.{file} }, .open);
}

/// Sends an open to the OpenURI portal, a file dialog (`chooser`: the
/// most paths taken) to the FileChooser portal or a pick to the
/// Screenshot portal, after the AddMatch for
/// the `Response` its Request will send (the bus applies a connection's
/// messages in order, so the rule is in place before the portal sees
/// the call). Returns the open's id.
// ponytail: no `handle_token`, so a Response sent before the call's reply
// names its Request is dropped (the call then never answers); predict
// the path from our name and a token, as GlobalShortcuts does, if a
// portal is seen doing that.
fn request(d: *Desktop, interface: []const u8, member: []const u8, body: Connection.Body, kind: Kind) error{ OutOfMemory, NoPortal }!u32 {
    if (d.gone) return error.NoPortal;
    if (!d.watching_requests) {
        d.sendAddMatch(request_match) catch |e| return d.sendFailed(e);
        d.watching_requests = true;
    }
    try d.opens.ensureUnusedCapacity(d.gpa, 1);
    const serial = d.call(interface, member, body) catch |e| return d.sendFailed(e);
    const id = d.next_id;
    d.next_id +%= 1;
    if (d.next_id == 0) d.next_id = 1;
    d.opens.appendAssumeCapacity(.{ .id = id, .serial = serial, .kind = kind });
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
/// What failed to go out (out of memory) is tried again on the next
/// call, the same or not: `Ui` calls it every frame.
// ponytail: a new reason alone isn't sent; send it again if apps show
// progress in it.
pub fn inhibit(d: *Desktop, what: Inhibit, reason: []const u8) error{OutOfMemory}!void {
    try d.hold(what, reason);
    d.awake = what; // only once it all went out
}

fn hold(d: *Desktop, what: Inhibit, reason: []const u8) error{OutOfMemory}!void {
    if (d.gone) return;
    if (what != d.awake) for (d.inhibits.items) |*held| {
        held.stale = true;
    };
    // Stale Requests are closed; those still on their way when theirs
    // names them.
    var i: usize = 0;
    while (i < d.inhibits.items.len) {
        const held = d.inhibits.items[i];
        if (!held.stale or held.handle.len == 0) {
            i += 1;
        } else if (!try d.release(i)) return;
    }
    if (what == d.awake or what.none()) return;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    writeInhibit(&w, d.parentWindow(), what, reason) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            body.clearRetainingCapacity();
            writeInhibit(&w, d.parentWindow(), what, "") catch return error.OutOfMemory;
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
fn writeInhibit(w: *wire.Writer, parent: []const u8, what: Inhibit, reason: []const u8) wire.Writer.Error!void {
    try w.string(parent);
    try w.uint32(what.bits());
    const options = try w.beginArray('{');
    try w.structure();
    try w.string("reason");
    try w.variant("s");
    try w.string(reason);
    try w.endArray(options);
}

/// Closes inhibition `i`'s Request and forgets it; kept when the Close
/// couldn't be queued (out of memory), to be tried again. False when
/// the bus went (`lose` forgot them all).
fn release(d: *Desktop, i: usize) error{OutOfMemory}!bool {
    _ = d.conn.call(.{ .destination = bus_name, .path = d.inhibits.items[i].handle, .interface = request_iface, .member = "Close" }, .{}) catch |e| {
        _ = try d.lose(e);
        return false;
    };
    d.gpa.free(d.inhibits.swapRemove(i).handle);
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
fn writeOpen(w: *wire.Writer, parent: []const u8, uri: ?[]const u8) wire.Writer.Error!void {
    try w.string(parent);
    if (uri) |u| try w.string(u) else try w.unixFd(0);
    try w.endArray(try w.beginArray('{'));
}

fn sendFailed(d: *Desktop, e: Connection.Error) error{ OutOfMemory, NoPortal } {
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
        log.info("the portal refused an open or a file dialog ({s})", .{h.fields.error_name orelse "?"});
        return d.finish(i, .failed);
    }
    var r = m.reader();
    const handle = r.objectPath() catch {
        log.info("the portal's reply to an open or a file dialog isn't (o)", .{});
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
    if (response == 0) switch (d.opens.items[i].kind) {
        .open => {},
        .chooser => |max| return d.takeChosen(i, &r, max),
        .color => return d.takePicked(i, &r),
        .prepare => return d.takePrepared(i, &r),
        .print => {},
    };
    try d.finish(i, switch (response) {
        0 => .opened,
        1 => .cancelled,
        else => .failed,
    });
}

/// File dialog `i` answered with what the user chose: the local paths in
/// `results`, at most `max`. None, or results we can't read, is a
/// failure; so is no memory for the paths (the dialog isn't lost).
fn takeChosen(d: *Desktop, i: usize, results: *wire.Reader, max: usize) error{OutOfMemory}!void {
    try d.chosen.ensureUnusedCapacity(d.gpa, 1);
    var arena = d.chosen_arena.promote(d.gpa);
    defer d.chosen_arena = arena.state;
    const paths = file_chooser.readPaths(arena.allocator(), results, max) catch |e| {
        log.info("the file chooser's answer can't be read ({t})", .{e});
        return d.finish(i, .failed);
    };
    if (paths.len == 0) {
        log.info("the file chooser gave no local file", .{});
        return d.finish(i, .failed);
    }
    const o = d.opens.swapRemove(i);
    d.freeOpen(o);
    d.chosen.appendAssumeCapacity(.{ .id = o.id, .result = .chosen, .paths = paths });
}

/// Open `i` is answered: its result goes to `opened`, a file dialog's
/// to `chosen`, a pick's to `picked` (never `.opened`: `takeChosen` and
/// `takePicked` take those). Kept on
/// `OutOfMemory`.
fn finish(d: *Desktop, i: usize, result: open_uri.Result) error{OutOfMemory}!void {
    const o = d.opens.items[i];
    switch (o.kind) {
        .open => try d.opened.append(d.gpa, .{ .id = o.id, .result = result }),
        .chooser => try d.chosen.append(d.gpa, .{ .id = o.id, .result = if (result == .cancelled) .cancelled else .failed }),
        .color => try d.picked.append(d.gpa, .{ .id = o.id, .result = if (result == .cancelled) .cancelled else .failed }),
        .prepare => try d.prepared.append(d.gpa, .{ .id = o.id, .result = if (result == .cancelled) .cancelled else .failed }),
        .print => try d.printed.append(d.gpa, .{ .id = o.id, .result = switch (result) {
            .opened => .printed,
            .cancelled => .cancelled,
            .failed => .failed,
        } }),
    }
    _ = d.opens.swapRemove(i);
    d.freeOpen(o);
}

/// Pick `i` answered with a color: its `color` in `results`, else (no
/// color, another type, out of range) a failure.
fn takePicked(d: *Desktop, i: usize, results: *wire.Reader) error{OutOfMemory}!void {
    const color = screenshot.readColor(results) catch |e| {
        log.info("the color picker's answer can't be read ({t})", .{e});
        return d.finish(i, .failed);
    };
    try d.picked.ensureUnusedCapacity(d.gpa, 1);
    const o = d.opens.swapRemove(i);
    d.freeOpen(o);
    d.picked.appendAssumeCapacity(.{ .id = o.id, .result = .picked, .color = color });
}

/// Print dialog `i` answered: the settings, page setup and token in
/// `results` (`print.readPrepared`), else (no token, unreadable, no
/// memory for them) a failure.
fn takePrepared(d: *Desktop, i: usize, results: *wire.Reader) error{OutOfMemory}!void {
    try d.prepared.ensureUnusedCapacity(d.gpa, 1);
    var arena = d.prepared_arena.promote(d.gpa);
    defer d.prepared_arena = arena.state;
    const got = print.readPrepared(arena.allocator(), results) catch |e| {
        log.info("the print dialog's answer can't be read ({t})", .{e});
        return d.finish(i, .failed);
    };
    const o = d.opens.swapRemove(i);
    d.freeOpen(o);
    d.prepared.appendAssumeCapacity(.{ .id = o.id, .result = .prepared, .token = got.token, .settings = got.settings, .page_setup = got.page_setup });
}

/// The Screenshot portal's version (`Properties.Get`'s reply), or an
/// error: whether it can pick colors. True when `m` was that reply.
fn takeVersionReply(d: *Desktop, m: wire.Message) bool {
    const h = m.header;
    if (d.pick_color_serial == 0 or h.fields.reply_serial != d.pick_color_serial) return false;
    d.pick_color_serial = 0;
    d.pick_color_news = true;
    d.pick_color = .none;
    if (h.kind == .@"error") {
        log.info("no Screenshot portal ({s}): no color picking from the screen", .{h.fields.error_name orelse "?"});
        return true;
    }
    var r = m.reader();
    const version = screenshot.readVersion(&r) catch {
        log.info("the Screenshot portal's version isn't a u: no color picking from the screen", .{});
        return true;
    };
    if (version < screenshot.min_version) {
        log.info("the Screenshot portal is version {d}: PickColor needs {d}", .{ version, screenshot.min_version });
        return true;
    }
    d.pick_color = .ready;
    return true;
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
    d.shortcuts.checkAnswer(nowMs());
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
    if (try d.tray.take(&d.conn, m)) return;
    if (try d.shortcuts.take(&d.conn, m)) return;
    if (try d.keyring.take(&d.conn, m)) return;
    const h = m.header;
    const f = h.fields;
    switch (h.kind) {
        .method_return, .@"error" => {
            if (d.settings_serial == 0 or f.reply_serial != d.settings_serial) {
                if (d.takeVersionReply(m)) return;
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
        .method_call => try d.serve(m),
        _ => {},
    }
}

/// Makes this launch the app's one instance, or hands its arguments to
/// the one running. Asks the bus for `id` (an app id, which is a D-Bus
/// name) without queueing: owned, the app exports
/// `org.freedesktop.Application` at the path made from it and is the
/// `first`; taken, `args` (files, relative to `cwd`, or URIs; those
/// with one of `url_schemes` as they are) go to
/// the owner's `Open` (`Activate` when there are none), with the
/// launcher's activation `token`, and the result is `handed_off`. Not
/// an app id, a bus that doesn't answer within `claim_timeout_ms`, or an
/// owner that refuses: `first` without the name (logged at info), so
/// the app still runs. Blocks; call it before the window opens.
pub fn claim(d: *Desktop, id: []const u8, args: []const []const u8, cwd: []const u8, token: []const u8) error{OutOfMemory}!Instance {
    if (!app_id.valid(id) or !wire.validBusName(id)) {
        log.info("{s} isn't an app id: running as an instance of its own", .{id});
        return .first;
    }
    if (d.gone) return .first;
    const got = d.conn.requestName(id, .{ .do_not_queue = true }, claim_timeout_ms) catch |e| return d.alone(id, e);
    switch (got) {
        .primary_owner, .already_owner => {
            d.exportApp(id);
            return .first;
        },
        .exists => {},
        else => {
            log.info("the bus didn't give {s} ({d}): running as an instance of its own", .{ id, @backingInt(got) });
            return .first;
        },
    }
    var taken: usize = 0;
    d.handOff(id, args, cwd, token, &taken) catch |e| {
        if (taken == 0) return d.alone(id, e);
        // The owner has some of them: running with them all would open
        // those twice. A refused batch wasn't taken; one that timed out
        // may have been (the owner slow, not gone): no answer can tell.
        const how = if (refused(e, d.conn.errorName())) "wasn't" else "may not have been";
        // Indexes only: an argument may be a sign-in's redirect, with its code.
        for (taken..args.len) |i| log.info("argument {d} {s} handed to {s}'s running instance ({t})", .{ i, how, id, e });
        return .handed_off;
    };
    return .handed_off;
}

/// Whether a failed call is known not to have been taken: an error
/// reply, but not the bus's own for an answer that never came (NoReply,
/// or a timeout), which the owner may yet have acted on.
fn refused(e: Connection.Error, error_name: []const u8) bool {
    if (e != error.CallFailed) return false;
    const unanswered = [_][]const u8{ "org.freedesktop.DBus.Error.NoReply", "org.freedesktop.DBus.Error.Timeout", "org.freedesktop.DBus.Error.TimedOut" };
    for (unanswered) |n| if (std.mem.eql(u8, error_name, n)) return false;
    return true;
}

test "a call is refused only by an error reply that isn't the bus giving up on the answer" {
    try testing.expect(refused(error.CallFailed, "org.freedesktop.DBus.Error.LimitsExceeded"));
    try testing.expect(refused(error.CallFailed, "org.freedesktop.DBus.Error.ServiceUnknown"));
    try testing.expect(!refused(error.CallFailed, "org.freedesktop.DBus.Error.NoReply"));
    try testing.expect(!refused(error.CallFailed, "org.freedesktop.DBus.Error.Timeout"));
    try testing.expect(!refused(error.CallFailed, "org.freedesktop.DBus.Error.TimedOut"));
    try testing.expect(!refused(error.Timeout, ""));
}

fn alone(d: *Desktop, id: []const u8, e: Connection.Error) error{OutOfMemory}!Instance {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    log.info("{s} isn't handed to its running instance ({t} {s}): running as an instance of its own", .{ id, e, if (e == error.CallFailed) d.conn.errorName() else "" });
    return .first;
}

/// Answers `org.freedesktop.Application` at `id`'s path from now on.
fn exportApp(d: *Desktop, id: []const u8) void {
    const path = application.objectPath(id, &d.app_path_buf);
    d.app_path_len = @intCast(path.len);
}

/// Calls the running instance's `Open` with `args` as URIs, at most
/// `application.max_files` a call (`Activate` when there are none),
/// waiting for each answer; `taken`: the index in `args` up to which
/// every batch was confirmed (arguments skipped as unusable included:
/// they were logged and never sent).
// ponytail: a call that times out may still have been taken (the owner
// slow, not gone), and D-Bus can't tell: a first batch then opens here
// too (twice rather than lost); a later one is logged as maybe not
// handed on. An owner that answers with what it opened would settle it.
fn handOff(d: *Desktop, id: []const u8, args: []const []const u8, cwd: []const u8, launch_token: []const u8, taken: *usize) Connection.Error!void {
    // #931: a token or startup id the owner wouldn't take (not ASCII, a
    // space: not even a D-Bus string) left out, not the whole hand-off.
    const token = if (application.passable(launch_token)) launch_token else "";
    const startup_id = if (application.passable(d.hand_off_startup_id)) d.hand_off_startup_id else "";
    var path_buf: [application.max_path]u8 = undefined;
    const method: Connection.Method = .{ .destination = id, .path = application.objectPath(id, &path_buf), .interface = application.interface, .member = "Open" };
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(d.gpa);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(d.gpa);
    var w: wire.Writer = .init(d.gpa, &body);
    if (args.len == 0) {
        try application.writePlatformDataWith(&w, .{ .token = token, .cwd = cwd, .environ = d.hand_off_environ, .startup_id = startup_id });
        var r = try d.conn.callWait(.{ .destination = method.destination, .path = method.path, .interface = method.interface, .member = "Activate" }, .{ .signature = "a{sv}", .bytes = body.items }, claim_timeout_ms);
        r.deinit(d.gpa);
        return;
    }
    var i: usize = 0;
    while (i < args.len) {
        var ends: [application.max_files]usize = undefined;
        var n: usize = 0;
        text.clearRetainingCapacity();
        while (i < args.len and n < application.max_files) : (i += 1) {
            const from = text.items.len;
            application.appendUriFor(d.gpa, &text, cwd, args[i], d.url_schemes) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotAppUri => {
                    // Not printed: a callback's URI carries codes.
                    log.info("argument {d} isn't handed on: a URI of the app's scheme with characters a URI can't have", .{i});
                    continue;
                },
            };
            const uri = text.items[from..];
            if (uri.len > application.max_uri or !wire.validString(uri)) {
                // Not printed: it may carry a code.
                log.info("argument {d} isn't handed on: not a file or a URI the app takes", .{i});
                text.shrinkRetainingCapacity(from);
                continue;
            }
            ends[n] = text.items.len;
            n += 1;
        }
        var uris: [application.max_files][]const u8 = undefined;
        for (0..n) |k| uris[k] = text.items[if (k == 0) 0 else ends[k - 1]..ends[k]];
        body.clearRetainingCapacity();
        w = .init(d.gpa, &body);
        try application.writeOpenWith(&w, uris[0..n], .{ .token = token, .cwd = cwd, .environ = d.hand_off_environ, .startup_id = startup_id });
        var r = try d.conn.callWait(method, .{ .signature = "asa{sv}", .bytes = body.items }, claim_timeout_ms);
        r.deinit(d.gpa);
        taken.* = i;
    }
}

/// A method call to us: `org.freedesktop.Application` on the exported
/// path (anyone may call it: `application.read` checks the call), its
/// introspection, else Peer or UnknownMethod (`replyDefault`).
fn serve(d: *Desktop, m: wire.Message) Connection.Error!void {
    const f = m.header.fields;
    if (d.app_path_len == 0 or !std.mem.eql(u8, f.path orelse "", d.app_path_buf[0..d.app_path_len])) return d.conn.replyDefault(m);
    const iface = f.interface orelse "";
    const member = f.member orelse return;
    if ((iface.len == 0 or std.mem.eql(u8, iface, introspectable_iface)) and std.mem.eql(u8, member, "Introspect") and f.signature.len == 0) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(d.gpa);
        var w: wire.Writer = .init(d.gpa, &body);
        try w.string(app_introspection);
        return d.conn.reply(m, .{ .signature = "s", .bytes = body.items });
    }
    if (iface.len != 0 and !std.mem.eql(u8, iface, application.interface)) return d.conn.replyDefault(m);
    // Read in an arena of its own: a refused call leaves nothing behind.
    var tmp: std.heap.ArenaAllocator = .init(d.gpa);
    defer tmp.deinit();
    const a = application.readFor(tmp.allocator(), m, d.url_schemes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownMethod => return d.conn.replyDefault(m),
        error.Invalid => {
            log.info("a call of {s}.{s} with arguments we don't take, from {s}: refused", .{ application.interface, member, f.sender orelse "?" });
            return d.conn.replyError(m, "org.freedesktop.DBus.Error.InvalidArgs", "arguments past the limits or of the wrong types");
        },
    };
    if (d.activations.items.len >= max_activations) {
        log.info("{d} activations wait for a frame: {s} refused", .{ d.activations.items.len, member });
        return d.conn.replyError(m, "org.freedesktop.DBus.Error.LimitsExceeded", "too many activations waiting");
    }
    var arena = d.activation_arena.promote(d.gpa);
    defer d.activation_arena = arena.state;
    try d.activations.ensureUnusedCapacity(d.gpa, 1);
    d.activations.appendAssumeCapacity(try a.dupe(arena.allocator()));
    try d.conn.reply(m, .{});
}

/// Shows `item` in the tray, or takes the tray icon away (null): the
/// first item registers with the StatusNotifierWatcher, later ones send
/// what changed (TrayItem.zig). Without a watcher it isn't shown
/// (`tray.shown`), logged at info. `Ui` calls it after each frame of the
/// main window with what the frame asked (`Frame.tray`).
pub fn setTray(d: *Desktop, item: ?tray_wire.Item) error{OutOfMemory}!void {
    if (d.gone) return;
    d.tray.set(&d.conn, item) catch |e| {
        _ = try d.lose(e);
    };
}

/// Binds `list` system wide through the GlobalShortcuts portal, or
/// none (empty): a new list opens a new session, the same one sends
/// nothing (GlobalShortcuts.zig). Without the portal nothing is bound,
/// logged at info. `Ui` calls it after each frame of the window that
/// hears the desktop with what the frame asked (`Frame.globalShortcuts`).
pub fn setShortcuts(d: *Desktop, list: []const GlobalShortcuts.Shortcut) error{OutOfMemory}!void {
    if (d.gone) return;
    d.shortcuts.set(&d.conn, list) catch |e| {
        _ = try d.lose(e);
    };
}

/// Forgets the activations (`Frame.activations` copied them).
pub fn clearActivations(d: *Desktop) void {
    d.activations.clearRetainingCapacity();
    d.activated = 0;
    var arena = d.activation_arena.promote(d.gpa);
    _ = arena.reset(.retain_capacity);
    d.activation_arena = arena.state;
}

fn lose(d: *Desktop, e: Connection.Error) error{OutOfMemory}!bool {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    log.info("the session bus is gone ({t}): the desktop's settings aren't followed", .{e});
    d.gone = true;
    // Hung up on our side too (a bus that stopped reading is still
    // there): the bus drops our name and the portal our holds.
    d.conn.deinit();
    d.conn = .{ .gpa = d.gpa, .fd = -1, .unix_fds = false, .guid = @splat('0') };
    // The portal drops a caller's inhibitions when it leaves the bus.
    for (d.inhibits.items) |i| d.gpa.free(i.handle);
    d.inhibits.clearRetainingCapacity();
    // Notifications stay on the screen; their actions aren't heard.
    for (d.notes.items) |n| d.freeNote(n);
    d.notes.clearRetainingCapacity();
    // The bus dropped the tray item's name, and the item with it.
    d.tray.lose();
    // Our shortcuts' session went with our connection.
    d.shortcuts.lose();
    // The keyring's ops won't hear back.
    d.keyring.lose();
    // No more picking: an eyedropper shown goes.
    if (d.pick_color == .ready) d.pick_color_news = true;
    d.pick_color = .none;
    // Opens on their way won't hear back. Last: the only part that
    // allocates, so out of memory leaves the rest done.
    while (d.opens.items.len > 0) try d.finish(d.opens.items.len - 1, .failed);
    return false;
}

/// Whether the app runs in a Flatpak sandbox (the file Flatpak puts at
/// the root): its notifications go through the portal.
// ponytail: Flatpak only; a Snap talks to the notification server, which
// its `desktop` plug allows.
fn sandboxed() bool {
    return linux.errno(linux.access("/.flatpak-info", linux.F_OK)) == .SUCCESS;
}

/// Milliseconds until an unanswered global shortcuts call is due to be
/// logged (`GlobalShortcuts.checkAnswer`), for the loop's wait; null
/// when none waits.
pub fn shortcutsWaitMs(d: *const Desktop) ?i32 {
    const at = d.shortcuts.answerDeadline() orelse return null;
    return @intCast(std.math.clamp(at - nowMs(), 0, std.math.maxInt(i32)));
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

test "the bus given up while still connected: the connection is closed, deinit after is fine" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    _ = try p.desktop.lose(error.OutputFull);
    try testing.expectEqual(-1, p.desktop.fd());
    // The bus sees us leave: our name and holds go with us.
    try testing.expectError(error.Disconnected, p.bus.receive());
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

test "the bus gone with an open on its way and out of memory: the keyring's ops are still answered NoKeyring" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    _ = try p.desktop.openUri("https://example.org");
    const key: secrets.Key = .{ .app_id = "com.example.App", .account = "alice" };
    const id = try p.desktop.lookUpSecret(key);
    p.bus.deinit();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.desktop.gpa = failing.allocator();
    var s: System = .{};
    try testing.expectError(error.OutOfMemory, p.desktop.poll(&s));
    p.desktop.gpa = testing.allocator;
    try testing.expectEqual(1, p.desktop.keyring.answers.items.len);
    try testing.expectEqual(id, p.desktop.keyring.answers.items[0].id);
    try testing.expectError(error.NoKeyring, p.desktop.keyring.answers.items[0].result);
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

test "keeping awake: a hold that couldn't be sent is sent on the next ask" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.desktop.gpa = failing.allocator();
    try testing.expectError(error.OutOfMemory, p.desktop.inhibit(.{ .idle = true }, "Exporting"));
    p.desktop.gpa = testing.allocator;
    try expectQuiet(&p);
    try p.desktop.inhibit(.{ .idle = true }, "Exporting"); // the same again: sent this time
    try testing.expectEqual(1, p.desktop.inhibits.items.len);
    var a = try takeInhibit(&p, 8, "Exporting");
    defer a.deinit(testing.allocator);
}

test "keeping awake: a Close that couldn't be queued keeps the Request, closed on the next ask" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try p.desktop.inhibit(.{ .idle = true }, "x");
    var a = try takeInhibit(&p, 8, "x");
    defer a.deinit(testing.allocator);
    try p.answerOpen(a.message, handle_a);
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    // The Close can't be queued: out of memory.
    p.desktop.conn.out.clearAndFree(testing.allocator);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.desktop.conn.gpa = failing.allocator();
    try testing.expectError(error.OutOfMemory, p.desktop.inhibit(.{}, ""));
    p.desktop.conn.gpa = testing.allocator;
    try testing.expectEqual(1, p.desktop.inhibits.items.len);
    try p.desktop.inhibit(.{ .sleep = true }, "y");
    try takeClose(&p, handle_a);
    var b = try takeInhibit(&p, 4, "y");
    defer b.deinit(testing.allocator);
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

test "server: a click on a notification being replaced reports the action it showed" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try p.desktop.notify(build_done);
    try takeMatch(&p, server_match);
    var m = try takeCall(&p, server_path, server_iface, "Notify");
    defer m.deinit(testing.allocator);
    try answerNotify(&p, m.message, 41);
    try expectActions(&p, &.{});
    var review = build_done;
    review.default_action = "review";
    try p.desktop.notify(review);
    var again = try takeCall(&p, server_path, server_iface, "Notify");
    defer again.deinit(testing.allocator);
    try serverSignal(&p, 41, "default"); // sent before the server took the replacement
    try expectActions(&p, &.{.{ "build-done", "show" }});
    try answerNotify(&p, again.message, 41);
    try serverSignal(&p, 41, "default");
    try expectActions(&p, &.{.{ "build-done", "review" }});
}

test "server: past max_notes the oldest is closed, not left on the screen out of reach" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var id_buf: [8]u8 = undefined;
    for (0..max_notes) |k| {
        var n = build_done;
        n.id = try std.fmt.bufPrint(&id_buf, "n{d}", .{k});
        try p.desktop.notify(n);
        if (k == 0) try takeMatch(&p, server_match);
        var m = try takeCall(&p, server_path, server_iface, "Notify");
        defer m.deinit(testing.allocator);
        try answerNotify(&p, m.message, @intCast(k + 1));
        try expectActions(&p, &.{});
    }
    var n = build_done;
    n.id = "one-more";
    try p.desktop.notify(n);
    var close = try takeCall(&p, server_path, server_iface, "CloseNotification");
    defer close.deinit(testing.allocator);
    var cr = close.message.reader();
    try testing.expectEqual(1, try cr.uint32()); // n0's
    var m = try takeCall(&p, server_path, server_iface, "Notify");
    defer m.deinit(testing.allocator);
    try testing.expectEqual(max_notes, p.desktop.notes.items.len);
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

test "live: a test-labelled tray item, registered, read by the host, then taken away (ZUI_TRAY_LIVE=1)" {
    if (testing.environ.getPosix("ZUI_TRAY_LIVE") == null) return error.SkipZigTest;
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var s: System = .{};
    var d = (try open(testing.allocator, &env, &s)) orelse return error.SkipZigTest;
    defer d.deinit();
    const menu = [_]tray_wire.Entry{.{ .label = "zui test entry", .action = "test", .item = 0 }};
    try d.setTray(.{ .id = "zui-test", .title = "zui test", .icon_name = "dialog-information", .tooltip = "zui test", .menu = &menu });
    // Long enough for the host to read the item and its menu.
    const until = nowMs() + 3000;
    while (nowMs() < until) {
        var fds = [_]linux.pollfd{.{ .fd = d.fd(), .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 100);
        _ = try d.poll(&s);
    }
    std.debug.print("\ntray live: {t} as {s}, events {d}\n", .{ d.tray.phase, d.tray.name_buf[0..d.tray.name_len], d.tray.events.items.len });
    try testing.expect(d.tray.shown());
    try d.setTray(null);
    const after = nowMs() + 300;
    while (nowMs() < after) {
        var fds = [_]linux.pollfd{.{ .fd = d.fd(), .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 100);
        _ = try d.poll(&s);
    }
}

/// Calls `member` of org.freedesktop.Application at `path` on the
/// desktop as another app would, lets it poll, and returns its answer.
/// Caller frees.
fn callApp(p: *Pair, path: []const u8, interface: []const u8, member: []const u8, body: Connection.Body) !Connection.Received {
    const serial = try p.bus.call(.{ .path = path, .interface = interface, .member = member }, body);
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    const m = try test_bus.waitMessage(&p.bus);
    try testing.expectEqual(serial, m.message.header.fields.reply_serial.?);
    return m;
}

fn openArgs(body: *std.ArrayList(u8), uris: []const []const u8, token: []const u8) !Connection.Body {
    body.clearRetainingCapacity();
    var w: wire.Writer = .init(testing.allocator, body);
    try application.writeOpen(&w, uris, token);
    return .{ .signature = "asa{sv}", .bytes = body.items };
}

test "the first instance's object takes Open, Activate and ActivateAction, for the next frame" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    p.desktop.exportApp("org.example.App");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var r1 = try callApp(&p, "/org/example/App", application.interface, "Open", try openArgs(&body, &.{"file:///tmp/a%20b"}, "tok"));
    defer r1.deinit(testing.allocator);
    try testing.expectEqual(.method_return, r1.message.header.kind);
    body.clearRetainingCapacity();
    var w: wire.Writer = .init(testing.allocator, &body);
    try application.writePlatformData(&w, "");
    var r2 = try callApp(&p, "/org/example/App", application.interface, "Activate", .{ .signature = "a{sv}", .bytes = body.items });
    defer r2.deinit(testing.allocator);
    try testing.expectEqual(.method_return, r2.message.header.kind);
    const got = p.desktop.activations.items;
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(.open, got[0].kind);
    try testing.expectEqualStrings("/tmp/a b", got[0].files[0]);
    try testing.expectEqualStrings("tok", got[0].token);
    try testing.expectEqual(.activate, got[1].kind);
    p.desktop.clearActivations();
    try testing.expectEqual(0, p.desktop.activations.items.len);
}

test "calls the object can't take are refused, and leave nothing for the app" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    // Not exported yet: nobody's object.
    var r0 = try callApp(&p, "/org/example/App", application.interface, "Activate", .{});
    defer r0.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.UnknownMethod", r0.message.header.fields.error_name.?);
    p.desktop.exportApp("org.example.App");
    var r1 = try callApp(&p, "/org/example/App", application.interface, "Open", .{ .signature = "s", .bytes = "\x01\x00\x00\x00a\x00" });
    defer r1.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.InvalidArgs", r1.message.header.fields.error_name.?);
    var r2 = try callApp(&p, "/org/example/App", application.interface, "Quit", .{});
    defer r2.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.UnknownMethod", r2.message.header.fields.error_name.?);
    var r3 = try callApp(&p, "/org/example/Other", application.interface, "Open", try openArgs(&body, &.{"file:///a"}, ""));
    defer r3.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.UnknownMethod", r3.message.header.fields.error_name.?);
    try testing.expectEqual(0, p.desktop.activations.items.len);
    // Introspect and Ping are answered.
    var r4 = try callApp(&p, "/org/example/App", "org.freedesktop.DBus.Introspectable", "Introspect", .{});
    defer r4.deinit(testing.allocator);
    var rr = r4.message.reader();
    try testing.expect(std.mem.indexOf(u8, try rr.string(), application.interface) != null);
    var r5 = try callApp(&p, "/org/example/App", "org.freedesktop.DBus.Peer", "Ping", .{});
    defer r5.deinit(testing.allocator);
    try testing.expectEqual(.method_return, r5.message.header.kind);
}

test "activations past the cap are refused, not kept" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    p.desktop.exportApp("org.example.App");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..max_activations) |_| {
        var r = try callApp(&p, "/org/example/App", application.interface, "Open", try openArgs(&body, &.{"file:///a"}, ""));
        r.deinit(testing.allocator);
    }
    var r = try callApp(&p, "/org/example/App", application.interface, "Open", try openArgs(&body, &.{"file:///a"}, ""));
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.LimitsExceeded", r.message.header.fields.error_name.?);
    try testing.expectEqual(max_activations, p.desktop.activations.items.len);
}

/// Two instances on one fake bus: the test thread plays the bus,
/// relaying the second instance's call to the first.
const Two = struct {
    first: Pair,
    /// The second instance and the bus's end of its connection.
    second: Desktop,
    bus2: Connection,
    result: ?error{OutOfMemory}!Instance = null,
    args: []const []const u8 = &.{},
    token: []const u8 = "tok-2",

    fn init() !Two {
        var t: Two = .{ .first = try .init(), .second = undefined, .bus2 = undefined };
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
        t.second = .{ .gpa = testing.allocator, .conn = .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') }, .tray = .{ .gpa = testing.allocator }, .shortcuts = .{ .gpa = testing.allocator }, .keyring = .{ .gpa = testing.allocator } };
        t.bus2 = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
        return t;
    }

    fn claimSecond(t: *Two) void {
        t.result = t.second.claim("org.example.App", t.args, "/home/me", t.token);
    }

    fn deinit(t: *Two) void {
        t.first.deinit();
        t.second.deinit();
        t.bus2.deinit();
    }
};

test "a second launch hands a URI of the app's scheme to the first as it is" {
    var t: Two = try .init();
    defer t.deinit();
    var read = try t.first.takeCalls();
    defer read.deinit(testing.allocator);
    t.first.desktop.exportApp("org.example.App");
    t.first.desktop.url_schemes = &.{"com.example.App"};
    t.second.url_schemes = &.{"com.example.App"};
    t.args = &.{ "com.example.App:/callback?state=s", "notes.txt" };
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join();
        try answerRequestName(&t.bus2, "org.example.App", .exists);
        var open_call = try test_bus.waitMessage(&t.bus2);
        defer open_call.deinit(testing.allocator);
        const f = open_call.message.header.fields;
        var answer = try callApp(&t.first, f.path.?, f.interface.?, f.member.?, .{ .signature = f.signature, .bytes = open_call.message.body });
        defer answer.deinit(testing.allocator);
        try t.bus2.reply(open_call.message, .{});
    }
    try testing.expectEqual(.handed_off, try t.result.?);
    const got = t.first.desktop.activations.items;
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(2, got[0].files.len);
    try testing.expectEqualStrings("com.example.app:/callback?state=s", got[0].files[0]);
    try testing.expectEqualStrings("/home/me/notes.txt", got[0].files[1]);
}

test "the first instance drops schemes it didn't declare and URIs that aren't clean" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    p.desktop.exportApp("org.example.App");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    // None declared: the app's own scheme is dropped too.
    var r0 = try callApp(&p, "/org/example/App", application.interface, "Open", try openArgs(&body, &.{"com.example.App:/x"}, ""));
    defer r0.deinit(testing.allocator);
    p.desktop.url_schemes = &.{"com.example.App"};
    var r1 = try callApp(&p, "/org/example/App", application.interface, "Open", try openArgs(&body, &.{ "org.other.App:/x", "com.example.App:/\x01", "com.example.App:/ok" }, ""));
    defer r1.deinit(testing.allocator);
    try testing.expectEqual(.method_return, r1.message.header.kind);
    const got = p.desktop.activations.items;
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(0, got[0].files.len);
    try testing.expectEqual(1, got[1].files.len);
    try testing.expectEqualStrings("com.example.app:/ok", got[1].files[0]);
    // Past max_uri: refused whole.
    const long: [application.max_uri]u8 = @splat('a');
    var r2 = try callApp(&p, "/org/example/App", application.interface, "Open", try openArgs(&body, &.{"com.example.App:/" ++ long}, ""));
    defer r2.deinit(testing.allocator);
    try testing.expectEqual(.@"error", r2.message.header.kind);
    try testing.expectEqual(2, p.desktop.activations.items.len);
}

/// Answers a RequestName on `bus` with `code`, after checking it asks
/// for `name` without queueing.
fn answerRequestName(bus: *Connection, name: []const u8, code: Connection.RequestNameReply) !void {
    var m = try test_bus.waitMessage(bus);
    defer m.deinit(testing.allocator);
    try testing.expectEqualStrings("RequestName", m.message.header.fields.member.?);
    var r = m.message.reader();
    try testing.expectEqualStrings(name, try r.string());
    try testing.expectEqual(@as(u32, @bitCast(Connection.NameFlags{ .do_not_queue = true })), try r.uint32());
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.uint32(@backingInt(code));
    try bus.reply(m.message, .{ .signature = "u", .bytes = body.items });
}

test "#931: a second X11 launch hands its startup id to the first, which hears it as the activation's token" {
    var t: Two = try .init();
    defer t.deinit();
    var read = try t.first.takeCalls();
    defer read.deinit(testing.allocator);
    t.first.desktop.exportApp("org.example.App");
    t.token = "";
    t.second.hand_off_startup_id = "launcher-2_TIME9";
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join();
        try answerRequestName(&t.bus2, "org.example.App", .exists);
        var relayed = try test_bus.waitMessage(&t.bus2);
        defer relayed.deinit(testing.allocator);
        const f = relayed.message.header.fields;
        try testing.expectEqualStrings("Activate", f.member.?);
        var answer = try callApp(&t.first, f.path.?, f.interface.?, f.member.?, .{ .signature = f.signature, .bytes = relayed.message.body });
        defer answer.deinit(testing.allocator);
        try t.bus2.reply(relayed.message, .{});
    }
    try testing.expectEqual(.handed_off, try t.result.?);
    const got = t.first.desktop.activations.items;
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("launcher-2_TIME9", got[0].token);
}

/// The next message on `c`, null when none comes within `ms`.
fn messageWithin(c: *Connection, ms: i64) !?Connection.Received {
    const end = nowMs() + ms;
    while (nowMs() < end) {
        if (try c.next()) |m| return m;
        try c.receive();
    }
    return null;
}

test "#931: a launch whose token and startup id the owner wouldn't take still hands off, without them" {
    var t: Two = try .init();
    defer t.deinit();
    var read = try t.first.takeCalls();
    defer read.deinit(testing.allocator);
    t.first.desktop.exportApp("org.example.App");
    t.token = "tok\xff";
    t.second.hand_off_startup_id = "caf\xc3_TIME9";
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join();
        try answerRequestName(&t.bus2, "org.example.App", .exists);
        var relayed = (try messageWithin(&t.bus2, 2000)) orelse return error.NothingHandedOff;
        defer relayed.deinit(testing.allocator);
        const f = relayed.message.header.fields;
        var answer = try callApp(&t.first, f.path.?, f.interface.?, f.member.?, .{ .signature = f.signature, .bytes = relayed.message.body });
        defer answer.deinit(testing.allocator);
        try t.bus2.reply(relayed.message, .{});
    }
    try testing.expectEqual(.handed_off, try t.result.?);
    const got = t.first.desktop.activations.items;
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("", got[0].token);
    try testing.expectEqualStrings("", got[0].startup_id);
}

test "a second instance hands its files to the first, which hears them in its next frame" {
    var t: Two = try .init();
    defer t.deinit();
    var read = try t.first.takeCalls();
    defer read.deinit(testing.allocator);
    // The first instance: the name is its own.
    t.first.desktop.exportApp("org.example.App");
    // The second: the name is taken; its Open goes to the owner.
    t.args = &.{ "notes.txt", "/tmp/x y" };
    t.second.hand_off_environ = &.{ "PATH=/opt/sdk/bin:/usr/bin", "DIRENV_DIR=-/home/me" };
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join(); // before `t` goes, whatever fails here
        try answerRequestName(&t.bus2, "org.example.App", .exists);
        var open_call = try test_bus.waitMessage(&t.bus2);
        defer open_call.deinit(testing.allocator);
        const f = open_call.message.header.fields;
        try testing.expectEqualStrings("org.example.App", f.destination.?);
        try testing.expectEqualStrings("/org/example/App", f.path.?);
        try testing.expectEqualStrings("Open", f.member.?);
        // Relayed to the first instance, its answer back.
        var answer = try callApp(&t.first, f.path.?, f.interface.?, f.member.?, .{ .signature = f.signature, .bytes = open_call.message.body });
        defer answer.deinit(testing.allocator);
        try t.bus2.reply(open_call.message, .{});
    }
    try testing.expectEqual(.handed_off, try t.result.?);
    const got = t.first.desktop.activations.items;
    try testing.expectEqual(1, got.len);
    try testing.expectEqualSlices(u8, "/home/me/notes.txt", got[0].files[0]);
    try testing.expectEqualSlices(u8, "/tmp/x y", got[0].files[1]);
    try testing.expectEqualStrings("tok-2", got[0].token);
    // #666: where it was launched from, and with what environment.
    try testing.expectEqualStrings("/home/me", got[0].cwd);
    try testing.expectEqual(2, got[0].environ.len);
    try testing.expectEqualStrings("PATH=/opt/sdk/bin:/usr/bin", got[0].environ[0]);
    try testing.expectEqualStrings("DIRENV_DIR=-/home/me", got[0].environ[1]);
}

test "a second launch with no files activates the first" {
    var t: Two = try .init();
    defer t.deinit();
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join();
        try answerRequestName(&t.bus2, "org.example.App", .exists);
        var call_ = try test_bus.waitMessage(&t.bus2);
        defer call_.deinit(testing.allocator);
        try testing.expectEqualStrings("Activate", call_.message.header.fields.member.?);
        try testing.expectEqualStrings("a{sv}", call_.message.header.fields.signature);
        try t.bus2.reply(call_.message, .{});
    }
    try testing.expectEqual(.handed_off, try t.result.?);
}

test "the name is ours: the first instance; the owner refusing: an instance of its own" {
    var t: Two = try .init();
    defer t.deinit();
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join();
        try answerRequestName(&t.bus2, "org.example.App", .primary_owner);
    }
    try testing.expectEqual(.first, try t.result.?);
    try testing.expectEqualStrings("/org/example/App", t.second.app_path_buf[0..t.second.app_path_len]);
    // Again (another app id would be refused): the owner answers an error.
    t.second.app_path_len = 0;
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join();
        try answerRequestName(&t.bus2, "org.example.App", .exists);
        var call_ = try test_bus.waitMessage(&t.bus2);
        defer call_.deinit(testing.allocator);
        try t.bus2.replyError(call_.message, "org.freedesktop.DBus.Error.NoReply", "hung");
    }
    try testing.expectEqual(.first, try t.result.?);
    try testing.expectEqual(0, t.second.app_path_len);
}

test "a second launch whose later batch is refused: handed off, not run again with them all" {
    var t: Two = try .init();
    defer t.deinit();
    var args: [application.max_files + 1][]const u8 = undefined;
    for (&args) |*a| a.* = "notes.txt";
    t.args = &args;
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join();
        try answerRequestName(&t.bus2, "org.example.App", .exists);
        var first = try test_bus.waitMessage(&t.bus2);
        defer first.deinit(testing.allocator);
        try t.bus2.reply(first.message, .{}); // the first 64 taken
        var second = try test_bus.waitMessage(&t.bus2);
        defer second.deinit(testing.allocator);
        try testing.expectEqualStrings("Open", second.message.header.fields.member.?);
        try t.bus2.replyError(second.message, "org.freedesktop.DBus.Error.LimitsExceeded", "too many");
    }
    try testing.expectEqual(.handed_off, try t.result.?);
}

test "a second launch whose later batch gets the bus's NoReply: handed off, the rest unconfirmed" {
    var t: Two = try .init();
    defer t.deinit();
    var args: [application.max_files + 1][]const u8 = undefined;
    for (&args) |*a| a.* = "notes.txt";
    t.args = &args;
    {
        const thread = try std.Thread.spawn(.{}, Two.claimSecond, .{&t});
        defer thread.join();
        try answerRequestName(&t.bus2, "org.example.App", .exists);
        var first = try test_bus.waitMessage(&t.bus2);
        defer first.deinit(testing.allocator);
        try t.bus2.reply(first.message, .{}); // the first 64 taken
        var second = try test_bus.waitMessage(&t.bus2);
        defer second.deinit(testing.allocator);
        try t.bus2.replyError(second.message, "org.freedesktop.DBus.Error.NoReply", "no answer");
    }
    try testing.expectEqual(.handed_off, try t.result.?);
    try testing.expect(!refused(error.CallFailed, t.second.conn.errorName()));
}

test "an app id that isn't one is an instance of its own, nothing asked" {
    var t: Two = try .init();
    defer t.deinit();
    try testing.expectEqual(.first, try t.second.claim("swala", &.{}, "/", ""));
    try testing.expectEqual(0, t.second.app_path_len);
    var fds = [_]linux.pollfd{.{ .fd = t.bus2.fd, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(0, linux.poll(&fds, 1, 0));
}

/// Reads a file dialog: a call of `member` on the FileChooser portal,
/// with an empty parent window and `title`. Caller frees.
fn takeChooser(p: *Pair, member: []const u8, title: []const u8) !Connection.Received {
    var m = try takeCall(p, object_path, file_chooser_iface, member);
    errdefer m.deinit(testing.allocator);
    try testing.expectEqualStrings(bus_name, m.message.header.fields.destination.?);
    try testing.expectEqualStrings("ssa{sv}", m.message.header.fields.signature);
    var r = m.message.reader();
    try testing.expectEqualStrings("", try r.string()); // no parent set
    try testing.expectEqualStrings(title, try r.string());
    return m;
}

/// The portal's `Response` on `handle`: `response`, and `uris` under the
/// type `sig` ("as", or "s" for a malformed one).
fn respondUris(p: *Pair, handle: []const u8, response: u32, sig: []const u8, uris: []const []const u8) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.uint32(response);
    const dict = try w.beginArray('{');
    try w.structure();
    try w.string("uris");
    try w.variant(sig);
    if (std.mem.eql(u8, sig, "s")) try w.string(uris[0]) else {
        const a = try w.beginArray('s');
        for (uris) |u| try w.string(u);
        try w.endArray(a);
    }
    try w.endArray(dict);
    try p.bus.signal(handle, request_iface, "Response", .{ .signature = "ua{sv}", .bytes = body.items });
}

/// Polls once and expects `want` among the answered dialogs, taking them.
fn expectChosen(p: *Pair, want: []const file_chooser.Chosen) !void {
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    const got = p.desktop.chosen.items;
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(w.id, g.id);
        try testing.expectEqual(w.result, g.result);
        try testing.expectEqual(w.paths.len, g.paths.len);
        for (w.paths, g.paths) |a, b| try testing.expectEqualStrings(a, b);
    }
    p.desktop.clearChosen();
}

test "open: OpenFile on the FileChooser with the options; the Response's uris are the paths chosen" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const id = try p.desktop.chooseFile(.open, .{ .title = "Open", .multiple = true, .filters = &.{.{ .name = "Text", .globs = &.{"*.txt"} }} });
    try p.takeRequestMatch(); // before the call, so no Response is missed
    var m = try takeChooser(&p, "OpenFile", "Open");
    defer m.deinit(testing.allocator);
    try expectChosen(&p, &.{});
    try p.answerOpen(m.message, handle_a);
    try expectChosen(&p, &.{});
    try respondUris(&p, handle_a, 0, "as", &.{ "file:///home/me/a%20b.txt", "file:///run/user/1000/doc/9f/c.txt" });
    try expectChosen(&p, &.{.{ .id = id, .result = .chosen, .paths = &.{ "/home/me/a b.txt", "/run/user/1000/doc/9f/c.txt" } }});
    try testing.expectEqual(0, p.desktop.opens.items.len);
    try testing.expectEqual(0, p.desktop.opened.items.len); // not an open's answer
}

test "cancelled, malformed, nothing local, an error reply: each dialog hears its own" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var ids: [4]u32 = undefined;
    var calls: [4]Connection.Received = undefined;
    for (&ids, &calls, 0..) |*id, *call_, k| {
        id.* = try p.desktop.chooseFile(.folder, .{});
        if (k == 0) try p.takeRequestMatch(); // one AddMatch for all
        call_.* = try takeChooser(&p, "OpenFile", "");
    }
    defer for (&calls) |*c| c.deinit(testing.allocator);
    const handles = [_][]const u8{ handle_a, handle_b, "/org/freedesktop/portal/desktop/request/1_42/c" };
    for (handles, calls[0..3]) |h, c| try p.answerOpen(c.message, h);
    try p.bus.replyError(calls[3].message, "org.freedesktop.DBus.Error.UnknownMethod", "no FileChooser");
    try expectChosen(&p, &.{.{ .id = ids[3], .result = .failed }});
    try respondUris(&p, "/org/freedesktop/portal/desktop/request/1_42/other", 0, "as", &.{"file:///x"}); // not ours
    try respondUris(&p, handle_a, 1, "as", &.{"file:///x"}); // cancelled: the uris don't count
    try respondUris(&p, handle_b, 0, "s", &.{"file:///x"}); // uris not `as`
    try respondUris(&p, handles[2], 0, "as", &.{ "https://example.org/x", "file://elsewhere/x" });
    try expectChosen(&p, &.{
        .{ .id = ids[0], .result = .cancelled },
        .{ .id = ids[1], .result = .failed },
        .{ .id = ids[2], .result = .failed },
    });
    try testing.expectEqual(0, p.desktop.opens.items.len);
}

test "save: SaveFile with the name; one path even when the portal gives more" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const id = try p.desktop.chooseFile(.save, .{ .title = "Save", .current_name = "notes.txt" });
    try p.takeRequestMatch();
    var m = try takeChooser(&p, "SaveFile", "Save");
    defer m.deinit(testing.allocator);
    try p.answerOpen(m.message, handle_a);
    try respondUris(&p, handle_a, 0, "as", &.{ "file:///tmp/notes.txt", "file:///etc/passwd" });
    try expectChosen(&p, &.{.{ .id = id, .result = .chosen, .paths = &.{"/tmp/notes.txt"} }});
}

test "options that can't be sent send nothing; the bus gone fails the dialogs on their way" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try testing.expectError(error.InvalidOptions, p.desktop.chooseFile(.open, .{ .title = "a\x00b" }));
    try testing.expectError(error.InvalidOptions, p.desktop.chooseFile(.save, .{ .current_folder = "here" }));
    try expectQuiet(&p);
    const id = try p.desktop.chooseFile(.open, .{});
    p.bus.deinit();
    var s0: System = .{};
    _ = try p.desktop.poll(&s0); // the AddMatch's reply, read first; the hangup next
    try expectChosen(&p, &.{.{ .id = id, .result = .failed }});
    try testing.expectEqual(0, p.desktop.opened.items.len);
    try testing.expectError(error.NoPortal, p.desktop.chooseFile(.open, .{}));
}

test "out of memory: a dialog not sent leaves nothing waiting; one whose paths can't be kept failed" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    // Sending: whatever fails, a dialog is waited on only if it went out.
    var sent: usize = 0;
    for (0..8) |k| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = k });
        p.desktop.gpa = failing.allocator();
        defer p.desktop.gpa = testing.allocator;
        if (p.desktop.chooseFile(.open, .{ .title = "t", .filters = &.{.{ .name = "x", .globs = &.{"*"} }} })) |_| sent += 1 else |e| try testing.expectEqual(error.OutOfMemory, e);
        try testing.expectEqual(sent, p.desktop.opens.items.len);
    }
    try testing.expect(sent > 0);
    try p.takeRequestMatch();
    var m = try takeChooser(&p, "OpenFile", "t");
    defer m.deinit(testing.allocator);
    // Reading the answer: the paths can't be kept, the dialog failed.
    try p.answerOpen(m.message, handle_a);
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try respondUris(&p, handle_a, 0, "as", &.{"file:///a"});
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try p.desktop.chosen.ensureTotalCapacity(testing.allocator, 1);
    p.desktop.gpa = failing.allocator();
    _ = try p.desktop.poll(&s);
    p.desktop.gpa = testing.allocator;
    try testing.expectEqual(1, p.desktop.chosen.items.len);
    try testing.expectEqual(.failed, p.desktop.chosen.items[0].result);
    p.desktop.clearChosen();
    for (p.desktop.opens.items) |o| p.desktop.freeOpen(o); // the others never answered
    p.desktop.opens.clearRetainingCapacity();
}

test "the keyring through the desktop: its replies routed to it; the bus gone, ops answered NoKeyring and refused after" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    var read = try p.takeCalls();
    read.deinit(testing.allocator);
    const key: secrets.Key = .{ .app_id = "com.example.App", .account = "alice" };
    try testing.expectError(error.InvalidKey, p.desktop.lookUpSecret(.{ .app_id = "nope", .account = "a" }));
    const id = try p.desktop.lookUpSecret(key);
    var m = try takeCall(&p, secrets.service_path, secrets.service_iface, "OpenSession");
    defer m.deinit(testing.allocator);
    try p.bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqual(1, p.desktop.keyring.answers.items.len);
    try testing.expectError(error.NoKeyring, p.desktop.keyring.answers.items[0].result);
    p.desktop.keyring.answers.clearRetainingCapacity();
    const waiting = try p.desktop.storeSecret(key, "s3cret", "Example");
    try testing.expect(waiting != id);
    p.bus.deinit();
    _ = try p.desktop.poll(&s);
    try testing.expectEqual(-1, p.desktop.fd());
    try testing.expectEqual(waiting, p.desktop.keyring.answers.items[0].id);
    try testing.expectError(error.NoKeyring, p.desktop.keyring.answers.items[0].result);
    try testing.expectError(error.NoKeyring, p.desktop.deleteSecret(key));
}

/// The portal's `Response` on `handle`: `response`, and `color` under
/// the type `sig` with `ds` (doubles).
fn respondColor(p: *Pair, handle: []const u8, response: u32, sig: []const u8, ds: []const f64) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.uint32(response);
    const dict = try w.beginArray('{');
    try w.structure();
    try w.string("color");
    try w.variant(sig);
    try w.structure();
    for (ds) |x| try w.double(x);
    try w.endArray(dict);
    try p.bus.signal(handle, request_iface, "Response", .{ .signature = "ua{sv}", .bytes = body.items });
}

/// Reads a PickColor call: no parent window, no options. Caller frees.
fn takePick(p: *Pair) !Connection.Received {
    var m = try takeCall(p, object_path, screenshot.interface, "PickColor");
    errdefer m.deinit(testing.allocator);
    try testing.expectEqualStrings(bus_name, m.message.header.fields.destination.?);
    try testing.expectEqualStrings("sa{sv}", m.message.header.fields.signature);
    var r = m.message.reader();
    try testing.expectEqualStrings("", try r.string());
    var options = try r.array();
    try testing.expect(options.peek() == null);
    return m;
}

/// Polls once and expects `want` among the answered picks, taking them.
fn expectPicked(p: *Pair, want: []const screenshot.Picked) !void {
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqualSlices(screenshot.Picked, want, p.desktop.picked.items);
    p.desktop.clearPicked();
}

test "#685: with a parent set, file dialogs, color picks and opens name it as wayland:<handle>; none, empty" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    p.desktop.setParent("abc123");
    _ = try p.desktop.chooseFile(.open, .{ .title = "Open" });
    try p.takeRequestMatch();
    var m = try takeCall(&p, object_path, file_chooser_iface, "OpenFile");
    defer m.deinit(testing.allocator);
    var r = m.message.reader();
    try testing.expectEqualStrings("wayland:abc123", try r.string());
    _ = try p.desktop.pickColor();
    var m2 = try takeCall(&p, object_path, screenshot.interface, "PickColor");
    defer m2.deinit(testing.allocator);
    r = m2.message.reader();
    try testing.expectEqualStrings("wayland:abc123", try r.string());
    _ = try p.desktop.openUri("https://example.org/");
    var m3 = try takeCall(&p, object_path, open_uri_iface, "OpenURI");
    defer m3.deinit(testing.allocator);
    r = m3.message.reader();
    try testing.expectEqualStrings("wayland:abc123", try r.string());
    // A handle too long for a parent: none.
    const long: [300]u8 = @splat('x');
    p.desktop.setParent(&long);
    _ = try p.desktop.pickColor();
    var m4 = try takeCall(&p, object_path, screenshot.interface, "PickColor");
    defer m4.deinit(testing.allocator);
    r = m4.message.reader();
    try testing.expectEqualStrings("", try r.string());
    p.desktop.setParent(null);
    _ = try p.desktop.pickColor();
    var m5 = try takeCall(&p, object_path, screenshot.interface, "PickColor");
    defer m5.deinit(testing.allocator);
    r = m5.message.reader();
    try testing.expectEqualStrings("", try r.string());
}

test "#791: an X11 window's handle names the parent as x11:<xid>" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    p.desktop.setParentIn("x11", "4a00001");
    _ = try p.desktop.pickColor();
    try p.takeRequestMatch();
    var m = try takeCall(&p, object_path, screenshot.interface, "PickColor");
    defer m.deinit(testing.allocator);
    var r = m.message.reader();
    try testing.expectEqualStrings("x11:4a00001", try r.string());
    p.desktop.setParentIn("wayland", "abc");
    try testing.expectEqualStrings("wayland:abc", p.desktop.parentWindow());
    const long: [300]u8 = @splat('x');
    p.desktop.setParentIn("x11", &long);
    try testing.expectEqualStrings("", p.desktop.parentWindow());
    p.desktop.setParentIn("x11", null);
    try testing.expectEqualStrings("", p.desktop.parentWindow());
}

test "#569: PickColor on the Screenshot portal; the Response's color is what was picked" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const id = try p.desktop.pickColor();
    try p.takeRequestMatch(); // before the call, so no Response is missed
    var m = try takePick(&p);
    defer m.deinit(testing.allocator);
    try expectPicked(&p, &.{});
    try p.answerOpen(m.message, handle_a);
    try expectPicked(&p, &.{});
    try respondColor(&p, handle_a, 0, "(ddd)", &.{ 1, 0.5, 0 });
    try expectPicked(&p, &.{.{ .id = id, .result = .picked, .color = .{ .r = 255, .g = 128, .b = 0, .a = 255 } }});
    try testing.expectEqual(0, p.desktop.opens.items.len);
    try testing.expectEqual(0, p.desktop.opened.items.len); // not an open's answer
    try testing.expectEqual(0, p.desktop.chosen.items.len);
}

test "#569: cancelled, a color of another type or out of range, an error reply: each pick hears its own" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var ids: [4]u32 = undefined;
    var calls: [4]Connection.Received = undefined;
    for (&ids, &calls, 0..) |*id, *call_, k| {
        id.* = try p.desktop.pickColor();
        if (k == 0) try p.takeRequestMatch(); // one AddMatch for all
        call_.* = try takePick(&p);
    }
    defer for (&calls) |*c| c.deinit(testing.allocator);
    const handles = [_][]const u8{ handle_a, handle_b, "/org/freedesktop/portal/desktop/request/1_42/c" };
    for (handles, calls[0..3]) |h, c| try p.answerOpen(c.message, h);
    try p.bus.replyError(calls[3].message, "org.freedesktop.DBus.Error.UnknownMethod", "no Screenshot");
    try expectPicked(&p, &.{.{ .id = ids[3], .result = .failed }});
    try respondColor(&p, "/org/freedesktop/portal/desktop/request/1_42/other", 0, "(ddd)", &.{ 0, 0, 0 }); // not ours
    try respondColor(&p, handle_a, 1, "(ddd)", &.{ 0, 0, 0 }); // cancelled: the color doesn't count
    try respondColor(&p, handle_b, 0, "(dd)", &.{ 0, 0 });
    try respondColor(&p, handles[2], 0, "(ddd)", &.{ 0, 2, 0 });
    try expectPicked(&p, &.{
        .{ .id = ids[0], .result = .cancelled },
        .{ .id = ids[1], .result = .failed },
        .{ .id = ids[2], .result = .failed },
    });
    try testing.expectEqual(0, p.desktop.opens.items.len);
}

/// Reads the `Properties.Get` of the Screenshot portal's version.
fn takeVersionGet(p: *Pair) !Connection.Received {
    var m = try takeCall(p, object_path, "org.freedesktop.DBus.Properties", "Get");
    errdefer m.deinit(testing.allocator);
    try testing.expectEqualStrings(bus_name, m.message.header.fields.destination.?);
    var r = m.message.reader();
    try testing.expectEqualStrings(screenshot.interface, try r.string());
    try testing.expectEqualStrings("version", try r.string());
    return m;
}

/// Answers `m` with a variant of `sig` holding `version`.
fn answerVersion(p: *Pair, m: wire.Message, sig: []const u8, version: u32) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.variant(sig);
    if (std.mem.eql(u8, sig, "u")) try w.uint32(version) else try w.string("2");
    try p.bus.reply(m, .{ .signature = "v", .bytes = body.items });
}

test "#569: canPickColor asks the Screenshot portal's version once; 2 or later can pick" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try testing.expect(!try p.desktop.canPickColor());
    try testing.expect(!try p.desktop.canPickColor()); // asked once
    var m = try takeVersionGet(&p);
    defer m.deinit(testing.allocator);
    try expectQuiet(&p);
    try expectPicked(&p, &.{});
    try testing.expect(!p.desktop.pick_color_news);
    try answerVersion(&p, m.message, "u", 2);
    try expectPicked(&p, &.{});
    try testing.expect(p.desktop.pick_color_news);
    try testing.expect(try p.desktop.canPickColor());
    try expectQuiet(&p);
}

test "#569: version 1, another type or an error reply: no picking, and not asked again" {
    const Answer = enum { old, string, err };
    for ([_]Answer{ .old, .string, .err }) |a| {
        var p: Pair = try .init();
        defer p.deinit();
        var read = try p.takeCalls();
        defer read.deinit(testing.allocator);
        _ = try p.desktop.canPickColor();
        var m = try takeVersionGet(&p);
        defer m.deinit(testing.allocator);
        switch (a) {
            .old => try answerVersion(&p, m.message, "u", 1),
            .string => try answerVersion(&p, m.message, "s", 0),
            .err => try p.bus.replyError(m.message, "org.freedesktop.DBus.Error.UnknownInterface", "no Screenshot"),
        }
        try expectPicked(&p, &.{});
        try testing.expectEqual(.none, p.desktop.pick_color);
        try testing.expect(!try p.desktop.canPickColor());
        try expectQuiet(&p);
        try testing.expect(!p.desktop.gone);
    }
}

test "#569: the bus gone: a pick on its way failed, none can be made, and none is offered" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    const id = try p.desktop.pickColor();
    p.bus.deinit();
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqualSlices(screenshot.Picked, &.{.{ .id = id, .result = .failed }}, p.desktop.picked.items);
    try testing.expectError(error.NoPortal, p.desktop.pickColor());
    try testing.expect(!try p.desktop.canPickColor());
}

test "review of #569: out of memory sending a pick leaves nothing waiting; asking the version out of memory asks again later" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var sent: usize = 0;
    for (0..6) |k| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = k });
        p.desktop.gpa = failing.allocator();
        defer p.desktop.gpa = testing.allocator;
        if (p.desktop.pickColor()) |_| sent += 1 else |e| try testing.expectEqual(error.OutOfMemory, e);
        try testing.expectEqual(sent, p.desktop.opens.items.len);
    }
    try testing.expect(sent > 0);
    for (p.desktop.opens.items) |o| p.desktop.freeOpen(o); // never answered
    p.desktop.opens.clearRetainingCapacity();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.desktop.gpa = failing.allocator();
    try testing.expectError(error.OutOfMemory, p.desktop.canPickColor());
    p.desktop.gpa = testing.allocator;
    try testing.expectEqual(.unknown, p.desktop.pick_color);
    try testing.expect(!try p.desktop.canPickColor());
    try testing.expectEqual(.asking, p.desktop.pick_color);
}

test "review of #569: the bus gone while the version is asked: no picking, and nothing to show" {
    var p: Pair = try .init();
    defer p.desktop.deinit();
    try testing.expect(!try p.desktop.canPickColor());
    p.bus.deinit();
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expect(p.desktop.gone);
    try testing.expectEqual(.none, p.desktop.pick_color);
    try testing.expect(!p.desktop.pick_color_news);
    try testing.expect(!try p.desktop.canPickColor());
}

/// Sends `body` as the bus would deliver it: `header`, with a serial and
/// the sender it names.
fn sendFrom(p: *Pair, header: wire.Header, body: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var h = header;
    h.serial = 9000;
    try wire.encode(testing.allocator, &out, .{ .header = h, .body = body });
    try test_bus.writeAll(p.bus.fd, out.items);
}

/// A `PreparePrint` Response on `handle` from `from`: `response`, and
/// for 0 the settings, an A5 landscape page setup and `token`.
fn respondPrepared(p: *Pair, handle: []const u8, from: ?[]const u8, response: u32, token: ?u32) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.uint32(response);
    const dict = try w.beginArray('{');
    try w.structure();
    try w.string("settings");
    try w.variant("a{sv}");
    const s = try w.beginArray('{');
    try w.structure();
    try w.string("n-copies");
    try w.variant("s");
    try w.string("2");
    try w.endArray(s);
    try w.structure();
    try w.string("page-setup");
    try w.variant("a{sv}");
    const ps = try w.beginArray('{');
    for ([_][]const u8{ "Width", "Height" }, [_]f64{ 148, 210 }) |k, v| {
        try w.structure();
        try w.string(k);
        try w.variant("d");
        try w.double(v);
    }
    try w.structure();
    try w.string("Orientation");
    try w.variant("s");
    try w.string("landscape");
    try w.endArray(ps);
    if (token) |t| {
        try w.structure();
        try w.string("token");
        try w.variant("u");
        try w.uint32(t);
    }
    try w.endArray(dict);
    try sendFrom(p, .{ .kind = .signal, .serial = 0, .fields = .{ .path = handle, .interface = request_iface, .member = "Response", .sender = from, .signature = "ua{sv}" } }, body.items);
}

/// The portal answers `call` from `from` with its Request object `handle`.
fn answerFrom(p: *Pair, call_: wire.Message, from: []const u8, handle: []const u8) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.objectPath(handle);
    try sendFrom(p, .{ .kind = .method_return, .serial = 0, .fields = .{ .reply_serial = call_.header.serial, .sender = from, .signature = "o" } }, body.items);
}

test "#812: PreparePrint on the Print portal after the one AddMatch; each dialog hears its own Response" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var ids: [4]u32 = undefined;
    var calls: [4]Connection.Received = undefined;
    for (&ids, &calls, 0..) |*id, *c, k| {
        id.* = try p.desktop.preparePrint(.{ .title = "Report" });
        if (k == 0) try p.takeRequestMatch();
        c.* = try takeCall(&p, object_path, print.interface, "PreparePrint");
        try testing.expectEqualStrings(bus_name, c.message.header.fields.destination.?);
        try testing.expectEqualStrings("ssa{sv}a{sv}a{sv}", c.message.header.fields.signature);
        var r = c.message.reader();
        try testing.expectEqualStrings("", try r.string());
        try testing.expectEqualStrings("Report", try r.string());
    }
    defer for (&calls) |*c| c.deinit(testing.allocator);
    const handles = [_][]const u8{ handle_a, handle_b, "/org/freedesktop/portal/desktop/request/1_42/c" };
    for (handles, calls[0..3]) |h, c| try p.answerOpen(c.message, h);
    try p.bus.replyError(calls[3].message, "org.freedesktop.DBus.Error.UnknownMethod", "no Print portal");
    try respondPrepared(&p, handle_a, null, 0, 17);
    try respondPrepared(&p, handle_b, null, 1, 18); // cancelled
    try respondPrepared(&p, handles[2], null, 0, null); // no token: failed
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    const got = p.desktop.prepared.items;
    try testing.expectEqual(4, got.len);
    try testing.expectEqual(ids[3], got[0].id);
    try testing.expectEqual(.failed, got[0].result);
    try testing.expectEqual(ids[0], got[1].id);
    try testing.expectEqual(.prepared, got[1].result);
    try testing.expectEqual(17, got[1].token);
    try testing.expectEqualStrings("2", got[1].settings[0].value);
    try testing.expectEqual(.landscape, got[1].page_setup.orientation);
    try testing.expectEqual(148, got[1].page_setup.width);
    try testing.expectEqual(.cancelled, got[2].result);
    try testing.expectEqual(.failed, got[3].result);
    try testing.expectEqual(0, p.desktop.opens.items.len);
    try testing.expectEqual(0, p.desktop.opened.items.len);
    p.desktop.clearPrints();
    try testing.expectEqual(0, p.desktop.prepared.items.len);
}

test "#812: a Response from another sender than the portal that answered isn't heard" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const id = try p.desktop.preparePrint(.{});
    try p.takeRequestMatch();
    var m = try takeCall(&p, object_path, print.interface, "PreparePrint");
    defer m.deinit(testing.allocator);
    try answerFrom(&p, m.message, ":1.5", handle_a);
    try respondPrepared(&p, handle_a, ":1.9", 0, 1); // a stranger on our path
    try respondPrepared(&p, handle_a, null, 0, 1);
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqual(0, p.desktop.prepared.items.len);
    try respondPrepared(&p, handle_a, ":1.5", 0, 5);
    _ = try p.desktop.poll(&s);
    try testing.expectEqual(1, p.desktop.prepared.items.len);
    try testing.expectEqual(id, p.desktop.prepared.items[0].id);
    try testing.expectEqual(5, p.desktop.prepared.items[0].token);
    p.desktop.clearPrints();
}

test "#812: Print sends the PDF as a sealed memfd with the token; the Response says how it went" {
    var p: Pair = try .initFds(true);
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const pdf = "%PDF-1.7\n% a test\n";
    const ids = [_]u32{ try p.desktop.printPdf("Report", 17, true, pdf), try p.desktop.printPdf("Report", null, false, pdf), try p.desktop.printPdf("x", 1, true, pdf) };
    try p.takeRequestMatch();
    const handles = [_][]const u8{ handle_a, handle_b, "/org/freedesktop/portal/desktop/request/1_42/c" };
    for (handles, 0..) |h, k| {
        var m = try takeCall(&p, object_path, print.interface, "Print");
        defer m.deinit(testing.allocator);
        try testing.expectEqualStrings("ssha{sv}", m.message.header.fields.signature);
        var r = m.message.reader();
        _ = try r.string();
        _ = try r.string();
        const got = m.takeFd(try r.unixFd()) orelse return error.TestNoFd;
        defer _ = linux.close(got);
        var buf: [64]u8 = undefined;
        const n = linux.read(got, &buf, buf.len);
        try testing.expectEqualStrings(pdf, buf[0..n]); // from the start
        const seals = linux.fcntl(got, linux.F.GET_SEALS, 0);
        try testing.expect(seals & linux.F.SEAL_WRITE != 0 and seals & linux.F.SEAL_SHRINK != 0 and seals & linux.F.SEAL_GROW != 0);
        var o = try r.array();
        var token: ?u32 = null;
        while (o.peek() != null) {
            var e = try o.structure();
            const key = try e.string();
            var v = try e.variant();
            if (std.mem.eql(u8, key, "token")) token = try v.uint32();
        }
        const want: [3]?u32 = .{ 17, null, 1 };
        try testing.expectEqual(want[k], token);
        try p.answerOpen(m.message, h);
        try p.respond(h, @intCast(k));
    }
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqualSlices(print.Printed, &.{
        .{ .id = ids[0], .result = .printed },
        .{ .id = ids[1], .result = .cancelled },
        .{ .id = ids[2], .result = .failed },
    }, p.desktop.printed.items);
    p.desktop.clearPrints();
}

test "#812: a bus that can't pass fds can't print: NoPortal, nothing waiting; invalid options send nothing" {
    var p: Pair = try .init();
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    try testing.expectError(error.NoPortal, p.desktop.printPdf("Report", 1, true, "%PDF-1.7\n"));
    try testing.expectEqual(0, p.desktop.opens.items.len);
    try testing.expect(!p.desktop.gone);
    try p.takeRequestMatch();
    try testing.expectError(error.InvalidOptions, p.desktop.preparePrint(.{ .title = "a\x00b" }));
    try testing.expectError(error.InvalidOptions, p.desktop.printPdf("a\x00b", null, true, "%PDF-1.7\n"));
    try expectQuiet(&p);
}

test "#812: out of memory: a dialog or job not sent leaves nothing waiting; an answer that can't be kept failed" {
    var p: Pair = try .initFds(true);
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    var sent: usize = 0;
    for (0..16) |k| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = k });
        p.desktop.gpa = failing.allocator();
        defer p.desktop.gpa = testing.allocator;
        if (p.desktop.preparePrint(.{ .title = "t", .accept_label = "_Print" })) |_| sent += 1 else |e| try testing.expectEqual(error.OutOfMemory, e);
        try testing.expectEqual(sent, p.desktop.opens.items.len);
        if (p.desktop.printPdf("t", 3, true, "%PDF-1.7\n")) |_| sent += 1 else |e| try testing.expectEqual(error.OutOfMemory, e);
        try testing.expectEqual(sent, p.desktop.opens.items.len);
    }
    try testing.expect(sent > 0);
    try p.takeRequestMatch();
    for (p.desktop.opens.items) |o| p.desktop.freeOpen(o); // never answered
    p.desktop.opens.clearRetainingCapacity();
    // Drain what went out.
    while (true) {
        try p.bus.receive();
        var m = try p.bus.next() orelse break;
        m.deinit(testing.allocator);
    }
    const id = try p.desktop.preparePrint(.{});
    var m = try takeCall(&p, object_path, print.interface, "PreparePrint");
    defer m.deinit(testing.allocator);
    try p.answerOpen(m.message, handle_a);
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try respondPrepared(&p, handle_a, null, 0, 2);
    try p.desktop.prepared.ensureTotalCapacity(testing.allocator, 1);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.desktop.gpa = failing.allocator();
    _ = try p.desktop.poll(&s);
    p.desktop.gpa = testing.allocator;
    try testing.expectEqual(1, p.desktop.prepared.items.len);
    try testing.expectEqual(id, p.desktop.prepared.items[0].id);
    try testing.expectEqual(.failed, p.desktop.prepared.items[0].result);
    p.desktop.clearPrints();
}

test "#812: a memfd that can't be made for want of memory is OutOfMemory; for any other reason (no memfd, no sealing, no fds left) NoPortal" {
    try testing.expectEqual(error.OutOfMemory, memfdError(.NOMEM));
    for ([_]linux.E{ .MFILE, .NFILE, .NOSYS, .INVAL, .PERM, .NOSPC, .FBIG }) |e| try testing.expectEqual(error.NoPortal, memfdError(e));
}

test "#812: printing needs the bus and fds passed" {
    {
        var p: Pair = try .init();
        defer p.deinit();
        try testing.expect(!p.desktop.canPrint());
    }
    var p: Pair = try .initFds(true);
    defer p.desktop.deinit();
    try testing.expect(p.desktop.canPrint());
    p.bus.deinit();
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expect(!p.desktop.canPrint());
}

test "#812: an error reply to Print itself is the job failed" {
    var p: Pair = try .initFds(true);
    defer p.deinit();
    var read = try p.takeCalls();
    defer read.deinit(testing.allocator);
    const id = try p.desktop.printPdf("Report", 3, true, "%PDF-1.7\n");
    try p.takeRequestMatch();
    var m = try takeCall(&p, object_path, print.interface, "Print");
    defer m.deinit(testing.allocator);
    if (m.takeFd(0)) |got| _ = linux.close(got);
    try p.bus.replyError(m.message, "org.freedesktop.portal.Error.Failed", "no printer");
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqualSlices(print.Printed, &.{.{ .id = id, .result = .failed }}, p.desktop.printed.items);
    try testing.expectEqual(0, p.desktop.opens.items.len);
    p.desktop.clearPrints();
}

test "#812: the bus gone: a dialog and a job on their way failed, and none can be made" {
    var p: Pair = try .initFds(true);
    defer p.desktop.deinit();
    const a = try p.desktop.preparePrint(.{});
    const b = try p.desktop.printPdf("t", null, true, "%PDF-1.7\n");
    p.bus.deinit();
    var s: System = .{};
    _ = try p.desktop.poll(&s);
    try testing.expectEqual(1, p.desktop.prepared.items.len);
    try testing.expectEqual(a, p.desktop.prepared.items[0].id);
    try testing.expectEqual(.failed, p.desktop.prepared.items[0].result);
    try testing.expectEqualSlices(print.Printed, &.{.{ .id = b, .result = .failed }}, p.desktop.printed.items);
    try testing.expectError(error.NoPortal, p.desktop.preparePrint(.{}));
    try testing.expectError(error.NoPortal, p.desktop.printPdf("t", null, true, "%PDF-1.7\n"));
    p.desktop.clearPrints();
}
