// SPDX-License-Identifier: MIT

//! The debug server: lets a test, a script or an agent drive a running
//! app. JSON-RPC 2.0 (https://www.jsonrpc.org/specification) over a Unix
//! socket, one request or reply per line. Only the user can open the
//! socket (mode 0600); there is no network listener. Apps start it only
//! when asked (swala: `-Ddebug-server`), and set `Ui.debug`.
//!
//! Methods (positions in pixels, as events have them):
//!
//! - `screenshot` → `{"png": base64, "width", "height"}`: the next frame,
//!   drawn whole.
//! - `tree` → the semantic tree: `[{role, label, value, state, bounds,
//!   parent, depth}]`, as `Frame.describe` built it last frame.
//! - `click {x, y, button?}`: pointer moves there, presses, releases.
//! - `type {text}`: text events, as a keyboard or input method sends.
//! - `key {key, mods?}`: a key press and release (`zui.Key` names;
//!   `mods` of "ctrl", "shift", "alt", "super"). No text comes with it.
//! - `scroll {x, y, dx?, dy?, mods?}`: pointer moves there, then a scroll
//!   by (dx, dy) pixels with `mods` held, as `key`'s (Ctrl+wheel zooms).
//! - `audit` → the next frame's accessibility findings
//!   (`zui.testing.audit`, #684): `[{rule, criterion, role, label,
//!   bounds, detail}]`, an empty array when it found nothing.
//! - `wait_idle`: answers once the app has handled everything (no events
//!   left, no frame to draw).
//! - `stats` → performance numbers (`Ui.Stats`): frames shown and the
//!   percentiles of the last ones' times (µs), the caches' sizes and
//!   hits, and what the app adds under `app`.
//! - `windows` → the app's open windows (#562): `[{id, title, width,
//!   height, focused}]`, the main one's id 0.
//! - `logs {level?, scopes?, last?, follow?}` → the app's log lines kept
//!   (#942, `log.zig`'s ring): `[{seq, time, level, scope, text}]`, oldest
//!   first, at `level` ("error", "warning", "info", "debug"; the least
//!   kept, `debug` by default) or more severe, of `scopes` (at most 16
//!   names; all when left out), the `last` (at most 10000) of them. With
//!   `follow: true` later lines come as `log` notifications (`{"method":
//!   "log", "params": {seq, time, level, scope, text}}`) until the
//!   connection ends or another `logs` replaces it; lines the ring let go
//!   before a slow client read them are a `dropped` notification
//!   (`{stream: "logs", count}`). `time` is ms since 1970.
//! - `events {kinds?, window?, last?, follow?}` → what the app heard and
//!   did lately (#943, `events.zig`): `[{seq, time, kind, window, ...}]`,
//!   oldest first, of `kinds` (pointer, scroll, key, text, touch, pen,
//!   gesture, resize, close, drag, paste, frame, focus, window, action,
//!   message, portal; all but `text` when left out) in `window` (all when
//!   left out), the `last` of them; with `follow: true` later ones come as
//!   `event` notifications, as `logs` streams lines (`dropped` with
//!   `{stream: "events", count}`). Input as frames take it (an event's
//!   `type` and fields: no clipboard or drop data, a drag its types),
//!   frames shown (build, render and present ns, damage), focus moving
//!   (role, label), windows opening and closing, actions fired, the
//!   builder's messages (their tag), portal answers (what and outcome
//!   only). Text typed, preedits and keys that type (no Ctrl, Alt or
//!   Super held; a letter, digit, space, punctuation or a key with no
//!   name: kind `text`; shortcuts and Enter, Tab, arrows... stay `key`)
//!   are kept only while a client follows `text`, never in a reply's
//!   backlog; nothing routed to a password
//!   field is kept, its keys included.
//!
//! - `about` → `{app_id, pid, version, title, windows}` (#944): which
//!   app this is (its id, as its socket is named), zui's version, the
//!   main window's title and how many windows are open.
//! - The console (#946): `actions {window?}` → the app's actions as the
//!   window's last frame dispatched them (`action.dispatchAt`): `[{name,
//!   label, shortcut, enabled, checked}]`; `fire {name, window?}` runs
//!   one in the window's next frame, as `Frame.fire` would (unknown or
//!   disabled refused, at most `max_fired` waiting). It is checked
//!   against the last frame's list: one disabled or gone by the frame
//!   that runs it is answered true and not run (`action.dispatch`
//!   leaves it out). Names past `max_action_name` bytes or not UTF-8
//!   aren't listed. `values` → the
//!   app's registered values (`Ui.values`, `Values.zig`): `[{name, kind,
//!   value, writable}]`; `get {name}` one of them (text past
//!   `Values.max_text` cut on a character, `cut: true`); `set {name,
//!   value}` (a value of its kind, checked, then the app's setter, on the
//!   frame thread before the next frame; its refusal's error name told).
//!   Nothing else of the app is reachable.
//!
//! `screenshot`, `tree`, `click`, `type`, `key`, `scroll`, `audit`,
//! `actions` and `fire` take `window`, an id `windows` gives: the main
//! one, 0, when left out.
//! One that isn't open is `invalid params`.
//!
//! Input goes into the window's event queue, as real input does: the app
//! can't tell them apart (the Design page, "Input as data"). A request
//! waits while the queue lacks room for it, so none is dropped.
//!
//! A client's requests run in order: after a `screenshot` or `wait_idle`,
//! its next lines wait until that is answered. Notifications (no `id`)
//! run without a reply.
//!
//! Everything a client sends is untrusted: malformed JSON, wrong params
//! and unknown methods get JSON-RPC errors; a line longer than
//! `max_line`, or more than `max_buffered` sent ahead, closes the
//! connection.
//
//! Replies are queued per client and written without blocking, the rest
//! when the socket takes more (epoll `EPOLLOUT` wakes the loop): a client
//! slow to read holds nothing up. One that leaves more than `max_queued`
//! bytes unread is dropped. Log lines are streamed only while a client
//! has less than `stream_window` unread (a soft bound: the last chunk
//! sent may pass it by up to 16 KiB of lines, more as JSON escapes
//! them): past it they wait in the ring, and those it lets go meanwhile
//! are counted (`dropped`), the connection kept. Lines from other
//! threads wake the loop through an eventfd in `epoll`, written only
//! while a follower has room (one held at its window wakes it as it
//! reads: EPOLLOUT).
//!
//! Found by tools (#944, `discover.zig`): `listenRuntime` listens at
//! `$XDG_RUNTIME_DIR/zui/<app-id>-<pid>.sock`, as `Ui.run` does for
//! `ZUI_DEBUG=1` (`wanted`, `Mode`) when the app started none.
// ponytail: Linux only (Unix socket, epoll): Windows' and macOS'
// transports come with their backends (#467, #468).

const Server = @This();
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const linux = std.os.linux;
const discover = @import("discover.zig");
const Event = @import("../platform/event.zig").Event;
const keys = @import("../platform/key.zig");
const Bitmap = @import("../render/Bitmap.zig");
const png = @import("../render/png.zig");
const semantics = @import("../core/semantics.zig");
const audit = @import("../core/audit.zig");
const Log = @import("log.zig");
const sock = @import("sock.zig");
const Events = @import("events.zig");
const Values = @import("Values.zig");
const Methods = @import("Methods.zig");
const Counts = @import("../core/counts.zig").Counts;
const Overlay = @import("../core/Ui.zig").Overlay;
const Profile = @import("../core/profile.zig").Profile;
const inspect = @import("../core/inspect.zig");
const Inspector = inspect.Inspector;
const action = @import("../core/action.zig");

/// What `note` takes (#943).
pub const Note = Events.Note;

const log = std.log.scoped(.core);

gpa: std.mem.Allocator,
/// The listening socket, and its path (removed on `deinit`).
listener: sock.Fd = sock.no_fd,
path: [:0]u8,
/// Readable when the listener or a client is: windows that wait on fds
/// watch it (`Window.watch_fds`), so a request wakes the frame loop. On
/// Windows (#467) an event object the window waits on
/// (`Window.watch_events`), set by every socket (`sock.zig`).
epoll: sock.Handle = sock.no_handle,
clients: [max_clients]?Client = @splat(null),
/// Refuses every request that changes the app (#1029): `click`, `type`,
/// `key`, `scroll`, `fire`, `set` and app methods that write, each
/// answered `read_only_message`; reads still answered. The app's to
/// set (`Ui.debug_read_only`, copied before each poll). It refuses
/// requests from then on: an action fired before is dropped
/// (`takeFired`), but input injected before is already the window's,
/// heard like the user's own.
read_only: bool = false,
/// Where the app keeps it, read at each request (`Ui.run` points it at
/// `Ui.debug_read_only`), so a handler turning it on refuses the writes
/// after it in the same poll; null `read_only` alone.
read_only_from: ?*const bool = null,
/// Requests waiting for a frame (`screenshot`) or for idle (`wait_idle`).
waiting: std.ArrayList(Waiting) = .empty,
/// Most reply bytes a client may leave unread: past it, it is dropped.
max_queued: usize = default_max_queued,
/// The listener is out of epoll: no fds were left to accept with (it
/// would wake the loop forever). Back in when a client goes.
paused: bool = false,
/// The log lines `logs` reads (#942): the process's unless a test sets
/// its own before any client follows.
log_ring: *Log.Ring = &Log.ring,
/// An eventfd in `epoll` the ring writes when a line comes for a
/// follower; -1 when none could be made (lines then wait for the loop).
wake: sock.Handle = sock.no_handle,
/// `wake` is the ring's (`Ring.attach`).
attached: bool = false,
/// The last turn's lines or events ran out of memory: not `pending`, so
/// the loop doesn't spin on it; the next line or request tries again.
log_failed: bool = false,
/// What the app heard and did (#943, `note`): `listen` makes it; a test
/// may set its own before any client follows.
event_ring: Log.Ring = .{ .buf = &.{} },
/// The buffer `listen` made for it (`deinit` frees it).
event_buf: []u8 = &.{},
/// Notes held while a frame is built (`hold`), and how many bytes.
held: bool = false,
staged: [8 << 10]u8 = undefined,
staged_len: usize = 0,
/// The app's id as `about` tells it (#944; `setAppId`), and its pid.
app_id_buf: [discover.max_app_id]u8 = undefined,
app_id_len: usize = 0,
pid: i32 = 0,
/// The app's values the console reads and sets (#946, `Ui.values`):
/// `run` sets it before each poll.
values: ?*Values = null,
/// #1140: the diagnostics the app raised lately (`Ui.diagnostics`), for
/// `diagnostics`; set by `Ui.run` before each poll.
diagnostics: ?*const @import("../core/diagnostic.zig").Recent = null,
/// #1143: the build counts (`Ui.counts`) and the overlay (`Ui.overlay`),
/// for `counts` and `overlay`; set by `Ui.run` before each poll.
counts: ?*Counts = null,
overlay: ?*Overlay = null,
/// #1145: the frames' times (`Ui.frame_times`), for `perf`.
frame_times: ?*const @import("../core/stats.zig").FrameTimes = null,
/// #1146: the inspector and the input routing (`Ui.inspector`,
/// `Ui.input`), for `inspect`.
inspector: ?*Inspector = null,
input: ?*const @import("../core/input.zig").Input = null,
/// #1144: the profile (`Ui.profile`), for `profile`; set by `Ui.run`.
profile: ?*Profile = null,
/// #1149: `dev_quit` asked: `Ui.run` writes the dev state and returns.
quit_asked: bool = false,
/// #1149: the failing build's output `zui dev` sent (`dev_error`), shown
/// over the app until a build works; cut at `max_dev_error`.
dev_error: [max_dev_error]u8 = undefined,
dev_error_len: usize = 0,
/// Bumped at each `dev_error`: a frame shows it.
dev_error_serial: u32 = 0,
/// The overlay changed since `Ui.run` last looked: a frame shows it.
overlay_changed: bool = false,
/// The app's own methods (#1027, `Ui.methods`): `run` sets it before
/// each poll.
methods: ?*Methods = null,
/// Each window's actions as its last frame dispatched them (#946).
acts: [max_action_windows]?Acts = @splat(null),
/// Actions a client fired, for each window's next frame (`takeFired`).
fired: std.ArrayList(Fired) = .empty,
/// An action name `seeActions` left out was logged.
bad_name_logged: bool = false,

/// `max_queued` unless changed: a few screenshots of a big window.
pub const default_max_queued = 256 << 20;
/// Longest request line.
pub const max_line = 64 << 10;
/// Longest text a `type` request types (it must fit the event queue).
pub const max_text = 4096;
/// Most a client may send ahead of what has been handled.
const max_buffered = 1 << 20;
/// Log lines are streamed to a client only while it has less than this
/// unread (soft: the chunk that passes it is sent whole).
pub const stream_window = 64 << 10;
/// Most scopes a `logs` filter names, and their longest name.
pub const max_scopes = 16;
/// Most lines a `logs` reply's `last` asks for.
pub const max_last = 10_000;
/// The events ring's size (#943): a few thousand events.
pub const event_ring_bytes = 256 << 10;
/// Most actions fired by clients waiting for their frames (#946).
pub const max_fired = 16;
/// Longest action name the console lists and fires: what a reply
/// writes whole (`ActList`).
pub const max_action_name = 1024;
/// Most windows whose actions are kept.
const max_action_windows = 32;

/// An action as `actions` lists it, copied from the app's.
const Act = struct {
    name: []const u8,
    label: []const u8,
    shortcut: ?[]const u8,
    enabled: bool,
    checked: ?bool,
};

/// One window's actions, as its last frame dispatched them.
const Acts = struct {
    window: u32,
    /// The frame (`Frame.serial`) that gave them.
    serial: u64 = 0,
    /// Of the lists that frame gave: an unchanged list isn't copied again.
    hash: u64 = 0,
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Act) = .empty,
    /// A new list is copied here, then swapped with `arena`: out of
    /// memory keeps the last whole.
    spare: std.heap.ArenaAllocator,

    fn deinit(a: *Acts) void {
        a.arena.deinit();
        a.spare.deinit();
    }
};

/// A fired action waiting for its window's frame.
const Fired = struct { window: u32, name: []u8 };
pub const max_clients = 4;
/// Most events one request injects: `type` with `max_text` bytes, a text
/// event per `Text.max_text` bytes less 3 (cut on a UTF-8 boundary), and
/// a few more. A request runs only when the queue has this much room.
const max_events = max_text / (Event.Text.max_text - 3) + 8;

const Client = struct {
    fd: sock.Fd,
    /// What came in and isn't handled yet.
    buf: std.ArrayList(u8) = .empty,
    /// The client closed its end: what it sent is still handled and
    /// answered, then it goes.
    eof: bool = false,
    /// Replies not yet written, from `sent` on.
    out: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    /// Its `logs` and `events` subscriptions, while it follows.
    follows: [2]?Follow = .{ null, null },
    /// Its process, as the socket says (SO_PEERCRED; 0 unknown) (#1029).
    pid: i32 = 0,
    /// What it called itself (`hello {name}`), `name_len` bytes.
    name: [max_client_name]u8 = undefined,
    name_len: u8 = 0,
    /// When it last asked for a change (ms since 1970; 0 never).
    last_write_ms: i64 = 0,

    fn unsent(c: *const Client) usize {
        return c.out.items.len - c.sent;
    }
};

/// Which log lines a client wants (`logs`).
pub const Filter = struct {
    /// The least severe level wanted.
    least: Log.Level = .debug,
    scopes: [max_scopes][Log.max_scope]u8 = undefined,
    lens: [max_scopes]u8 = @splat(0),
    /// How many `scopes` name; 0 is every scope.
    count: usize = 0,

    fn matches(f: *const Filter, r: Log.Record) bool {
        if (@backingInt(r.level) > @backingInt(f.least)) return false;
        if (f.count == 0) return true;
        for (0..f.count) |i| if (std.mem.eql(u8, f.scopes[i][0..f.lens[i]], r.scope)) return true;
        return false;
    }

    fn line(_: *const Filter, r: Log.Record) LogLine {
        return .{ .r = r };
    }
};

/// Which events a client wants (`events`, #943).
pub const EventFilter = struct {
    kinds: std.EnumSet(Events.Kind) = default_kinds,
    /// Only this window's; null: every window's.
    window: ?u32 = null,

    /// All but `text`: typed text only when asked.
    pub const default_kinds = blk: {
        var all: std.EnumSet(Events.Kind) = .full;
        all.remove(.text);
        break :blk all;
    };

    fn matches(f: *const EventFilter, r: Log.Record) bool {
        const k = std.meta.stringToEnum(Events.Kind, r.scope) orelse return false;
        if (!f.kinds.contains(k)) return false;
        if (f.window) |w| if (Events.windowOfText(r.text) != w) return false;
        return true;
    }

    fn line(_: *const EventFilter, r: Log.Record) EventLine {
        return .{ .r = r };
    }
};

/// The two streams a client follows.
pub const Stream = enum { logs, events };

/// What a follower of a stream wants.
const Wants = union(Stream) { logs: Filter, events: EventFilter };

const Follow = struct {
    wants: Wants,
    /// Where its next record is.
    cursor: Log.Cursor,
};

const Waiting = struct {
    client: usize,
    /// The window it waits on (`Target.id`).
    window: u32 = 0,
    /// The request's id, as JSON text.
    id: []u8,
    what: enum { screenshot, idle, audit },
};

/// One of the app's windows as the server sees it (#562): requests that
/// name its `id` go to it.
pub fn Target(comptime W: type) type {
    return struct {
        /// `Ui.WindowId`'s number: the main window is 0.
        id: u32 = 0,
        window: *W,
        /// Its last frame's semantic tree.
        nodes: []const semantics.Node,
        /// Events the app holds for it, not yet in a frame.
        queued: usize = 0,
        title: []const u8 = "",
        /// Its size in pixels.
        width: i32 = 0,
        height: i32 = 0,
        focused: bool = false,
    };
}

/// Why `listen` failed.
pub const ListenError = error{ NameTooLong, SystemResources, AddressInUse, AccessDenied, OutOfMemory, Unexpected };

/// Listens at `path`, a new Unix socket file. A socket already there that
/// nobody listens on (left by a crash) is replaced; anything else there
/// (a file, a live server) is `AddressInUse`.
pub fn listen(gpa: std.mem.Allocator, path: []const u8) ListenError!Server {
    if (path.len > sock.max_path) return error.NameTooLong;
    const owned = try gpa.dupeSentinel(u8, path, 0);
    errdefer gpa.free(owned);
    const fd = try sock.listenAt(owned);
    errdefer {
        sock.close(fd);
        sock.unlink(owned);
    }
    const ep = try sock.readyInit();
    errdefer sock.readyClose(ep);
    try sock.watch(ep, fd);
    const wake = sock.wakeInit(ep);
    if (wake == sock.no_handle) log.info("debug server: no eventfd; log lines from other threads wait for the loop", .{});
    errdefer sock.wakeClose(wake);
    const event_buf = try gpa.alloc(u8, event_ring_bytes);
    return .{ .gpa = gpa, .listener = fd, .path = owned, .epoll = ep, .wake = wake, .event_ring = .init(event_buf), .event_buf = event_buf, .pid = sock.pid() };
}

/// When a debug server may start without the app asking (#944):
/// `zui.Options.debug_server`.
pub const Mode = enum {
    /// In Debug builds when `ZUI_DEBUG` is set; never in release ones.
    auto,
    /// When `ZUI_DEBUG` is set, in any build: a release app that wants
    /// to be debuggable says so.
    allow,
    /// Never: only a server the app starts itself.
    never,
};

/// #1148: whether a server `wanted` starts read-only: in a build that
/// isn't Debug, unless the app allows it (`Mode.allow`) and the
/// variable says `ZUI_DEBUG=write`.
pub fn startsReadOnly(mode: Mode, debug_build: bool, env: *const std.process.Environ.Map) bool {
    if (debug_build) return false;
    const v = env.get("ZUI_DEBUG") orelse return true;
    return !(mode == .allow and std.mem.eql(u8, v, "write"));
}

/// #1149: the build error `zui dev` sent; empty none.
pub fn devError(s: *const Server) []const u8 {
    return s.dev_error[0..s.dev_error_len];
}

/// At most what a `dev_error` keeps.
pub const max_dev_error = 4096;

/// #1148: how many clients are connected.
pub fn clientCount(s: *const Server) usize {
    var n: usize = 0;
    for (s.clients) |slot| n += @intFromBool(slot != null);
    return n;
}

test "#1148: a release build's server starts read-only unless ZUI_DEBUG=write" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZUI_DEBUG", "1");
    try std.testing.expect(!startsReadOnly(.auto, true, &env));
    try std.testing.expect(startsReadOnly(.auto, false, &env));
    try std.testing.expect(wanted(.auto, false, &env)); // started, read-only
    try env.put("ZUI_DEBUG", "write");
    try std.testing.expect(startsReadOnly(.auto, false, &env)); // the app didn't allow it
    try std.testing.expect(!startsReadOnly(.allow, false, &env));
}

/// Whether `ZUI_DEBUG` in `env` starts a server: set, not empty and not
/// "0", and `mode` lets it (`debug_build`: a Debug build).
pub fn wanted(mode: Mode, debug_build: bool, env: *const std.process.Environ.Map) bool {
    const v = env.get("ZUI_DEBUG") orelse return false;
    if (v.len == 0 or std.mem.eql(u8, v, "0")) return false;
    _ = debug_build; // #1148: a release build's starts read-only (`startsReadOnly`)
    return switch (mode) {
        .auto, .allow => true,
        .never => false,
    };
}

/// Listens where tools find it (#944): `$XDG_RUNTIME_DIR/zui/<app
/// id>-<pid>.sock` (`discover.socketPath`; `app_id` through
/// `discover.appIdOf`: empty, the program's name), the directory made
/// 0700 or refused (`discover.ensureDir`: `AccessDenied`). No runtime
/// directory: null, logged at info (never a socket in /tmp). Where it
/// listens is logged at info.
pub fn listenRuntime(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, app_id: []const u8) ListenError!?Server {
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return null;
    const runtime = discover.runtimeDir(env) orelse {
        log.info("debug server: no " ++ discover.runtime_var ++ ", so no socket", .{});
        return null;
    };
    try discover.ensureDir(runtime);
    var id_buf: [discover.max_app_id]u8 = undefined;
    const id = discover.appIdOf(&id_buf, app_id);
    var path_buf: [discover.max_path]u8 = undefined;
    const path = try discover.socketPath(&path_buf, runtime, id, sock.pid());
    var s = try listen(gpa, path);
    s.setAppId(id);
    log.info("debug server at {s}", .{path});
    return s;
}

/// The app id `about` tells (cut at `discover.max_app_id`).
pub fn setAppId(s: *Server, id: []const u8) void {
    s.app_id_len = @min(id.len, s.app_id_buf.len);
    @memcpy(s.app_id_buf[0..s.app_id_len], id[0..s.app_id_len]);
}

/// The app id `about` tells.
pub fn appId(s: *const Server) []const u8 {
    return s.app_id_buf[0..s.app_id_len];
}

/// Closes every connection and removes the socket.
pub fn deinit(s: *Server) void {
    for (&s.clients) |*c| if (c.*) |_| s.drop(c);
    for (s.waiting.items) |w| s.gpa.free(w.id);
    s.waiting.deinit(s.gpa);
    for (&s.acts) |*slot| if (slot.*) |*a| a.deinit();
    for (s.fired.items) |x| s.gpa.free(x.name);
    s.fired.deinit(s.gpa);
    if (s.attached) s.log_ring.detach(s.wake);
    sock.wakeClose(s.wake);
    s.gpa.free(s.event_buf);
    sock.readyClose(s.epoll);
    sock.close(s.listener);
    sock.unlink(s.path);
    s.gpa.free(s.path);
    s.* = undefined;
}

/// Accepts connections and handles the requests that came in: input goes
/// into `window` (`inject`), `tree` reads `nodes`. `queued` is how many
/// events the app holds already, not yet in a frame: input waits while
/// the two queues lack room for it. True when something asks for a frame
/// (input injected, a screenshot wanted). `stats` answers `stats`:
/// anything `std.json` writes (`Ui.Stats`).
pub fn poll(s: *Server, window: anytype, nodes: []const semantics.Node, stats: anytype, queued: usize) error{OutOfMemory}!bool {
    const one = [_]Target(@TypeOf(window.*)){.{ .window = window, .nodes = nodes, .queued = queued }};
    return s.pollWindows(&one, stats);
}

/// `poll` for an app of several windows (#562): `targets` (`[]const
/// Target(W)`) are those open; a request goes to the one it names.
/// Input waits while any of them lacks room for it.
pub fn pollWindows(s: *Server, targets: anytype, stats: anytype) error{OutOfMemory}!bool {
    if (s.readOnly()) s.dropAllFired(); // #1029 review: none waits for writes to come back
    sock.reset(s.epoll); // what comes from here on wakes the next wait
    s.accept();
    // A closed window's actions, and those fired for it, go.
    for (&s.acts) |*slot| if (slot.*) |*a| {
        const open = for (targets) |t| {
            if (t.id == a.window) break true;
        } else false;
        if (!open) {
            s.dropFired(a.window);
            a.deinit();
            slot.* = null;
        }
    };
    // A screenshot or audit waiting on a window closed since: answered
    // with an error, so the client's later requests go on.
    var k: usize = 0;
    while (k < s.waiting.items.len) {
        const w = s.waiting.items[k];
        var open = w.what == .idle;
        for (targets) |t| open = open or t.id == w.window;
        if (open) {
            k += 1;
            continue;
        }
        _ = s.waiting.orderedRemove(k);
        defer s.gpa.free(w.id);
        if (s.clients[w.client] != null) try s.replyError(w.client, w.id, -32602, "window closed");
    }
    var redraw = false;
    clients: for (&s.clients, 0..) |*slot, i| {
        if (slot.* == null) continue;
        if (!s.flush(slot)) continue;
        if (slot.*.?.eof) {
            // Gone altogether, not just done sending: nobody reads replies.
            if (sock.hungUp(slot.*.?.fd)) {
                s.drop(slot);
                continue;
            }
        } else if (!try s.read(slot)) continue;
        // Every complete line is a request; one waiting holds the rest
        // back, as does a queue without room for another's input.
        var done: usize = 0;
        while (!s.isWaiting(i) and roomForAll(targets)) {
            const c = &slot.*.?;
            const end = std.mem.indexOfScalarPos(u8, c.buf.items, done, '\n') orelse break;
            if (end - done > max_line) { // a whole line too long: as a tail would be, before it runs
                log.info("debug server: a line over {d} bytes; closing that connection", .{max_line});
                s.drop(slot);
                continue :clients;
            }
            const line = std.mem.trim(u8, c.buf.items[done..end], " \t\r");
            done = end + 1;
            if (line.len == 0) continue;
            if (try s.handle(i, targets, stats, line)) redraw = true;
            if (slot.* == null) continue :clients; // dropped while replying
        }
        const c = &slot.*.?;
        c.buf.replaceRangeAssumeCapacity(0, done, &.{});
        const tail = c.buf.items.len - (if (std.mem.lastIndexOfScalar(u8, c.buf.items, '\n')) |n| n + 1 else 0);
        if (tail > max_line) {
            log.info("debug server: a line over {d} bytes; closing that connection", .{max_line});
            s.drop(slot);
        } else if (c.eof and !s.isWaiting(i) and c.unsent() == 0 and std.mem.indexOfScalar(u8, c.buf.items, '\n') == null) {
            s.drop(slot); // all answered
        }
    }
    // Drained, and armed again only for a follower with room (after the
    // flushes): one held at its window is woken by EPOLLOUT, not by
    // each line. Lines from here on are streamed now or wake the loop.
    if (s.wake != sock.no_handle) s.log_ring.heard(s.wake, s.followerHasRoom());
    s.log_failed = false;
    s.streamAll(.logs);
    s.streamAll(.events);
    for (s.waiting.items) |w| if (w.what != .idle) {
        redraw = true;
    };
    return redraw;
}

/// The ring a stream reads.
fn ringOf(s: *const Server, stream: Stream) *Log.Ring {
    return switch (stream) {
        .logs => s.log_ring,
        .events => @constCast(&s.event_ring), // locked inside
    };
}

/// Sends each follower of `stream` the records past its cursor that it
/// wants, while it has less than `stream_window` unread.
/// Out of memory, they stay in the ring for the next turn.
fn streamAll(s: *Server, stream: Stream) void {
    const ring = s.ringOf(stream);
    if (ring.buf.len == 0) return;
    var chunk: [16 << 10]u8 = undefined;
    // Bounded: a thread logging fast, lines this client doesn't want, go
    // on next turn (`pending`).
    const most = ring.buf.len / chunk.len + 2;
    for (&s.clients, 0..) |*slot, i| {
        var turns: usize = 0;
        while (slot.*) |*c| : (turns += 1) {
            if (turns == most) break;
            const f = if (c.follows[@backingInt(stream)]) |*f| f else break;
            if (c.unsent() >= stream_window) break;
            var rd = ring.read(f.cursor, &chunk);
            if (rd.dropped == 0 and rd.bytes.len == 0) break;
            const next = rd.next;
            var out: std.Io.Writer.Allocating = .init(s.gpa);
            defer out.deinit();
            const written = switch (f.wants) {
                inline else => |*filter| notifyLines(&out.writer, &rd, filter),
            };
            written catch {
                s.log_failed = true;
                break;
            };
            if (out.written().len > 0) s.send(i, out.written()) catch {
                s.log_failed = true;
                break;
            };
            // Sent (or the client dropped): the cursor moves on.
            if (slot.*) |*sent| sent.follows[@backingInt(stream)].?.cursor = next;
        }
    }
}

/// `rd`'s records that `filter` wants as notifications (`log` or
/// `event`), after a `dropped` one for those the ring let go.
fn notifyLines(w: *std.Io.Writer, rd: *Log.Read, filter: anytype) error{WriteFailed}!void {
    const is_events = @TypeOf(filter.*) == EventFilter;
    const stream = if (is_events) "events" else "logs";
    const method = if (is_events) "event" else "log";
    if (rd.dropped > 0) try w.print("{{\"jsonrpc\":\"2.0\",\"method\":\"dropped\",\"params\":{{\"stream\":\"" ++ stream ++ "\",\"count\":{d}}}}}\n", .{rd.dropped});
    while (rd.record()) |r| if (filter.matches(r)) {
        try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"" ++ method ++ "\",\"params\":");
        std.json.Stringify.value(filter.line(r), .{}, w) catch return error.WriteFailed;
        try w.writeAll("}\n");
    };
}

/// Whether a follower of the logs has room for more lines (the wake is
/// theirs: events are noted on the frame thread).
fn followerHasRoom(s: *const Server) bool {
    for (s.clients) |slot| if (slot) |c| if (c.follows[@backingInt(Stream.logs)] != null and c.unsent() < stream_window) return true;
    return false;
}

/// Whether a follower has records past its cursor and room for them.
fn logsWaiting(s: *const Server) bool {
    if (s.log_failed) return false;
    var end: [2]?u64 = .{ null, null };
    for (s.clients) |slot| if (slot) |c| for (c.follows, 0..) |follow, k| if (follow) |f| {
        if (c.unsent() >= stream_window) continue;
        if (end[k] == null) end[k] = s.ringOf(@fromBackingInt(@intCast(k))).end();
        if (f.cursor.seq < end[k].?) return true;
    };
    return false;
}

/// Whether a client follows `text` events: only then are they kept.
fn textWanted(s: *const Server) bool {
    for (s.clients) |slot| if (slot) |c| if (c.follows[@backingInt(Stream.events)]) |f| if (f.wants.events.kinds.contains(.text)) return true;
    return false;
}

/// Keeps what the app heard or did for `events` (#943): on the frame
/// thread, nothing allocated, no I/O (streamed by the next `poll`).
/// Text typed is kept only while a client follows `text`.
/// While `hold` holds, notes wait in `staged` for `release`.
pub fn note(s: *Server, n: Note) void {
    if (s.event_ring.buf.len == 0) return;
    const k = n.kind();
    if (k == .text and !s.textWanted()) return;
    var buf: [Log.max_text]u8 = undefined;
    const t = Events.text(&buf, n);
    if (s.held and s.staged_len + 3 + t.len <= s.staged.len) {
        s.staged[s.staged_len] = @backingInt(k);
        std.mem.writeInt(u16, s.staged[s.staged_len + 1 ..][0..2], @intCast(t.len), .little);
        @memcpy(s.staged[s.staged_len + 3 ..][0..t.len], t);
        s.staged_len += 3 + t.len;
        return;
    }
    // ponytail: past `staged`, a note goes now, ahead of the input it
    // follows; grow it if frames fire that many.
    s.event_ring.push(.info, @tagName(k), t);
}

/// Holds the notes a frame's widgets make (actions, messages) until
/// `release`, so they follow the frame's input (noted once the frame is
/// built: its tree says what is a password field). One held before is
/// let go first.
pub fn hold(s: *Server) void {
    s.release();
    s.held = true;
}

/// Keeps the notes held, in order.
pub fn release(s: *Server) void {
    s.held = false;
    var at: usize = 0;
    while (at < s.staged_len) {
        const k: Events.Kind = @fromBackingInt(@intCast(s.staged[at]));
        const len = std.mem.readInt(u16, s.staged[at + 1 ..][0..2], .little);
        s.event_ring.push(.info, @tagName(k), s.staged[at + 3 ..][0..len]);
        at += 3 + len;
    }
    s.staged_len = 0;
}

/// Keeps `actions`, what window `window`'s frame `serial` dispatched
/// (`action.dispatchAt`), for `actions` and `fire` (#946). Out of memory
/// keeps the last list whole. A name past `max_action_name` or not
/// UTF-8 is left out (logged once): a client couldn't name it back.
pub fn seeActions(s: *Server, window: u32, serial: u64, actions: []const action.Action) void {
    const acts = s.actsOf(window) orelse return;
    const h = hashActions(actions);
    // Another list the same frame dispatched: added to the first.
    // ponytail: such a frame's lists are copied again every frame;
    // hash each list apart if apps dispatch several.
    const adding = acts.serial == serial;
    acts.serial = serial;
    if (!adding and h == acts.hash) return;
    _ = acts.spare.reset(.retain_capacity);
    var items: std.ArrayList(Act) = .empty;
    const kept: []const Act = if (adding) acts.items.items else &.{};
    s.copyActions(&items, acts.spare.allocator(), kept, actions) catch {
        log.info("debug server: out of memory keeping the actions; fire waits for the next frame", .{});
        acts.hash = 0; // copied again next frame
        return;
    };
    std.mem.swap(std.heap.ArenaAllocator, &acts.arena, &acts.spare);
    acts.items = items;
    acts.hash = if (adding) std.hash.Wyhash.hash(acts.hash, std.mem.asBytes(&h)) else h;
}

/// The kept actions of `window`, made when it has none; null past
/// `max_action_windows`.
fn actsOf(s: *Server, window: u32) ?*Acts {
    var free: ?*?Acts = null;
    for (&s.acts) |*slot| {
        if (slot.*) |*a| {
            if (a.window == window) return a;
        } else if (free == null) free = slot;
    }
    const slot = free orelse return null;
    slot.* = .{ .window = window, .arena = .init(s.gpa), .spare = .init(s.gpa) };
    return &slot.*.?;
}

/// The actions kept for `window`; none before its first frame.
fn actsFor(s: *const Server, window: u32) []const Act {
    for (&s.acts) |*slot| if (slot.*) |*a| if (a.window == window) return a.items.items;
    return &.{};
}

fn hashActions(actions: []const action.Action) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (actions) |a| {
        // Each text after its length: no two lists hash the same input.
        h.update(std.mem.asBytes(&a.name.len));
        h.update(a.name);
        h.update(std.mem.asBytes(&a.label.len));
        h.update(a.label);
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        if (a.shortcut) |sc| sc.format(&w) catch {};
        h.update(&.{@intFromBool(a.shortcut != null)});
        h.update(std.mem.asBytes(&w.buffered().len));
        h.update(w.buffered());
        h.update(&.{ 1, @intFromBool(a.enabled), if (a.checked) |c| @as(u8, @intFromBool(c)) else 2 });
    }
    return h.final();
}

/// Copies `kept`, then `actions`, into `items` in `arena`: a later entry
/// of a name replaces the earlier one in its place.
fn copyActions(s: *Server, items: *std.ArrayList(Act), arena: std.mem.Allocator, kept: []const Act, actions: []const action.Action) error{OutOfMemory}!void {
    for (kept) |k| try items.append(arena, .{
        .name = try arena.dupe(u8, k.name),
        .label = try arena.dupe(u8, k.label),
        .shortcut = if (k.shortcut) |sc| try arena.dupe(u8, sc) else null,
        .enabled = k.enabled,
        .checked = k.checked,
    });
    for (actions) |a| {
        if (a.name.len > max_action_name or !std.unicode.utf8ValidateSlice(a.name)) {
            if (!s.bad_name_logged) log.info("debug server: an action named past {d} bytes or not UTF-8 is left out of the console", .{max_action_name});
            s.bad_name_logged = true;
            continue;
        }
        const x: Act = .{
            .name = try arena.dupe(u8, a.name),
            .label = try arena.dupe(u8, a.label),
            .shortcut = if (a.shortcut) |sc| try std.fmt.allocPrint(arena, "{f}", .{sc}) else null,
            .enabled = a.enabled,
            .checked = a.checked,
        };
        for (items.items) |*k| {
            if (std.mem.eql(u8, k.name, a.name)) {
                k.* = x;
                break;
            }
        } else try items.append(arena, x);
    }
}

/// The actions clients fired for window `window`, copied into `arena`
/// for its frame's `Frame.fired` (`Ui.begin`); taken only when all are.
pub fn takeFired(s: *Server, win: u32, arena: std.mem.Allocator) error{OutOfMemory}!std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    // Read-only since they were let through (#1029): none run, for
    // any window (one not built meanwhile would run them later).
    if (s.readOnly()) {
        s.dropAllFired();
        return out;
    }
    for (s.fired.items) |x| if (x.window == win) try out.append(arena, try arena.dupe(u8, x.name));
    if (out.items.len > 0) s.dropFired(win);
    return out;
}

/// Whether writes are refused now.
fn readOnly(s: *const Server) bool {
    return if (s.read_only_from) |p| p.* else s.read_only;
}

/// Forgets every action fired, for every window.
fn dropAllFired(s: *Server) void {
    for (s.fired.items) |x| s.gpa.free(x.name);
    s.fired.clearRetainingCapacity();
}

/// Forgets the actions fired for `window`.
fn dropFired(s: *Server, window: u32) void {
    var k: usize = 0;
    while (k < s.fired.items.len) {
        if (s.fired.items[k].window != window) {
            k += 1;
            continue;
        }
        s.gpa.free(s.fired.items[k].name);
        _ = s.fired.orderedRemove(k);
    }
}

/// A log line as JSON.
const LogLine = struct {
    r: Log.Record,

    pub fn jsonStringify(x: LogLine, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginObject();
        try w.objectField("seq");
        try w.write(x.r.seq);
        try w.objectField("time");
        try w.write(x.r.time_ms);
        try w.objectField("level");
        try w.write(levelName(x.r.level));
        try w.objectField("scope");
        try w.write(x.r.scope);
        try w.objectField("text");
        try w.write(x.r.text);
        try w.endObject();
    }
};

fn levelName(l: Log.Level) []const u8 {
    return switch (l) {
        inline else => |t| comptime t.asText(),
    };
}

/// An event as JSON: seq, time and kind, then its members.
const EventLine = struct {
    r: Log.Record,

    pub fn jsonStringify(x: EventLine, w: *std.json.Stringify) std.json.Stringify.Error!void {
        // The record's text is the members `events.write` wrote.
        try w.print("{{\"seq\":{d},\"time\":{d},\"kind\":\"{s}\",{s}}}", .{ x.r.seq, x.r.time_ms, x.r.scope, x.r.text });
    }
};

/// The records kept that `filter` (a `*const Filter` or `EventFilter`)
/// wants, the `last` of them, as JSON.
fn Backlog(comptime F: type) type {
    return struct {
        bytes: []const u8,
        filter: *const F,
        skip: usize,

        pub fn jsonStringify(x: @This(), w: *std.json.Stringify) std.json.Stringify.Error!void {
            try w.beginArray();
            var rd: Log.Read = .{ .bytes = x.bytes, .dropped = 0, .next = .{} };
            var skipped: usize = 0;
            while (rd.record()) |r| if (x.filter.matches(r)) {
                if (skipped < x.skip) {
                    skipped += 1;
                    continue;
                }
                try w.write(x.filter.line(r));
            };
            try w.endArray();
        }
    };
}

/// The records `ring` keeps that `filter` (a `*const Filter` or
/// `*const EventFilter`) wants, the `last` of them, as a JSON array
/// (`json`, the caller's), and the seq after them.
pub fn backlog(gpa: std.mem.Allocator, ring: *Log.Ring, filter: anytype, last: ?usize) error{OutOfMemory}!struct { json: []u8, next: Log.Cursor } {
    const copy = try gpa.alloc(u8, ring.buf.len);
    defer gpa.free(copy);
    const rd = ring.read(.{}, copy);
    var skip: usize = 0;
    if (last) |n| {
        var matched: usize = 0;
        var walk = rd;
        while (walk.record()) |r| {
            if (filter.matches(r)) matched += 1;
        }
        skip = matched -| n;
    }
    const json = std.json.Stringify.valueAlloc(gpa, Backlog(@TypeOf(filter.*)){ .bytes = rd.bytes, .filter = filter, .skip = skip }, .{}) catch return error.OutOfMemory;
    return .{ .json = json, .next = rd.next };
}

/// JSON text written as it is.
const Raw = struct {
    json: []const u8,

    pub fn jsonStringify(x: Raw, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.print("{s}", .{x.json});
    }
};

/// Reads a `logs` request's params into `f` and its `last` and
/// `follow`; false when they aren't valid.
fn logParams(params: ?std.json.ObjectMap, f: *Filter, last: *?usize, follows: *bool) bool {
    const p = params orelse return true;
    if (p.get("level")) |v| {
        if (v != .string) return false;
        f.least = inline for (comptime std.enums.values(Log.Level)) |l| {
            if (std.mem.eql(u8, v.string, @tagName(l)) or std.mem.eql(u8, v.string, comptime l.asText())) break l;
        } else return false;
    }
    if (p.get("scopes")) |v| {
        if (v != .array or v.array.items.len > max_scopes) return false;
        for (v.array.items) |item| {
            if (item != .string or item.string.len == 0 or item.string.len > Log.max_scope) return false;
            @memcpy(f.scopes[f.count][0..item.string.len], item.string);
            f.lens[f.count] = @intCast(item.string.len);
            f.count += 1;
        }
    }
    if (p.get("last")) |v| {
        if (v != .integer or v.integer < 0 or v.integer > max_last) return false;
        last.* = @intCast(v.integer);
    }
    if (p.get("follow")) |v| {
        if (v != .bool) return false;
        follows.* = v.bool;
    }
    return true;
}

/// Answers `logs`: the lines kept, then (with `follow`) the client
/// follows from there.
fn logsRequest(s: *Server, client: usize, id: ?[]const u8, params: ?std.json.ObjectMap) error{OutOfMemory}!bool {
    var filter: Filter = .{};
    var last: ?usize = null;
    var follows = false;
    if (!logParams(params, &filter, &last, &follows)) return s.invalid(client, id);
    const lines = try backlog(s.gpa, s.log_ring, &filter, last);
    defer s.gpa.free(lines.json);
    try s.replyResult(client, id, Raw{ .json = lines.json });
    s.setFollow(client, if (follows) .{ .wants = .{ .logs = filter }, .cursor = lines.next } else null, .logs);
    if (follows and !s.attached and s.wake != sock.no_handle) {
        s.log_ring.attach(s.wake);
        s.attached = true;
    }
    return false;
}

/// A client's subscription to `stream` set (null: none), the ring's
/// followers counted.
fn setFollow(s: *Server, client: usize, follow: ?Follow, stream: Stream) void {
    const c = if (s.clients[client]) |*c| c else return; // dropped replying
    const slot = &c.follows[@backingInt(stream)];
    const was = slot.* != null;
    slot.* = follow;
    if (follow != null and !was) s.ringOf(stream).follow(1) else if (follow == null and was) s.ringOf(stream).follow(-1);
}

/// Reads an `events` request's params (#943); false when they aren't
/// valid.
fn eventParams(params: ?std.json.ObjectMap, f: *EventFilter, last: *?usize, follows: *bool) bool {
    const p = params orelse return true;
    if (p.get("kinds")) |v| {
        if (v != .array or v.array.items.len > 2 * std.enums.values(Events.Kind).len) return false;
        f.kinds = .empty;
        for (v.array.items) |item| {
            if (item != .string) return false;
            f.kinds.insert(std.meta.stringToEnum(Events.Kind, item.string) orelse return false);
        }
    }
    if (p.get("window")) |v| {
        if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u32)) return false;
        f.window = @intCast(v.integer);
    }
    if (p.get("last")) |v| {
        if (v != .integer or v.integer < 0 or v.integer > max_last) return false;
        last.* = @intCast(v.integer);
    }
    if (p.get("follow")) |v| {
        if (v != .bool) return false;
        follows.* = v.bool;
    }
    return true;
}

/// Answers `events` (#943): those kept (text never), then (with
/// `follow`) the client follows from there.
fn eventsRequest(s: *Server, client: usize, id: ?[]const u8, params: ?std.json.ObjectMap) error{OutOfMemory}!bool {
    return s.eventsOf(client, id, params, null);
}

/// #1142: `frames {window?, last?, follow?}`: the `events` stream's
/// frames alone (times by phase, why each was built, its slowest phase).
fn framesRequest(s: *Server, client: usize, id: ?[]const u8, params: ?std.json.ObjectMap) error{OutOfMemory}!bool {
    return s.eventsOf(client, id, params, .frame);
}

fn eventsOf(s: *Server, client: usize, id: ?[]const u8, params: ?std.json.ObjectMap, only: ?Events.Kind) error{OutOfMemory}!bool {
    var filter: EventFilter = .{};
    var last: ?usize = null;
    var follows = false;
    if (!eventParams(params, &filter, &last, &follows)) return s.invalid(client, id);
    if (only) |k| {
        if (params) |p| if (p.get("kinds") != null) return s.invalid(client, id);
        filter.kinds = .initMany(&.{k});
    }
    // Text typed before the client asked isn't told: only what comes
    // while it follows.
    var past = filter;
    past.kinds.remove(.text);
    var cursor: Log.Cursor = .{};
    if (s.event_ring.buf.len == 0) {
        try s.replyResult(client, id, Raw{ .json = "[]" });
    } else {
        const kept = try backlog(s.gpa, &s.event_ring, &past, last);
        defer s.gpa.free(kept.json);
        try s.replyResult(client, id, Raw{ .json = kept.json });
        cursor = kept.next;
    }
    s.setFollow(client, if (follows) .{ .wants = .{ .events = filter }, .cursor = cursor } else null, .events);
    return false;
}

/// Whether requests can be handled without waiting for the socket:
/// lines held back while the queues were full or a request waited, or a
/// closed client to let go. `poll` again before blocking.
pub fn pending(s: *const Server, window: anytype, queued: usize) bool {
    const one = [_]Target(@TypeOf(window.*)){.{ .window = window, .nodes = &.{}, .queued = queued }};
    return s.pendingWindows(&one);
}

/// `pending` for several windows (`pollWindows`).
pub fn pendingWindows(s: *const Server, targets: anytype) bool {
    for (s.clients, 0..) |slot, i| if (slot) |c| {
        if (s.isWaiting(i)) continue;
        // Closed and all answered: to let go of. Replies still waiting
        // for room wait for epoll (EPOLLOUT), not a busy loop.
        if (c.eof and c.unsent() == 0) return true;
        if (std.mem.indexOfScalar(u8, c.buf.items, '\n') != null and roomForAll(targets)) return true;
    };
    return s.logsWaiting();
}

/// Whether requests wait for room in the queues: the app must take its
/// events (build a frame) before they can run.
pub fn starved(s: *const Server, window: anytype, queued: usize) bool {
    if (roomFor(window, queued)) return false;
    for (s.clients, 0..) |slot, i| if (slot) |c| {
        if (!s.isWaiting(i) and std.mem.indexOfScalar(u8, c.buf.items, '\n') != null) return true;
    };
    return false;
}

/// Whether a `screenshot` or `wait_idle` waits: a window that can't draw
/// (hidden) builds a frame off screen for them.
pub fn wantsFrame(s: *const Server) bool {
    return s.waiting.items.len > 0;
}

/// Whether a `screenshot` or `audit` waits on window `id`, or a
/// `wait_idle` on the app.
pub fn wantsFrameOf(s: *const Server, id: u32) bool {
    for (s.waiting.items) |w| if (w.what == .idle or w.window == id) return true;
    return false;
}

fn isWaiting(s: *const Server, client: usize) bool {
    for (s.waiting.items) |w| if (w.client == client) return true;
    return false;
}

/// Whether the window's queue, and the app's after it (`queued` held),
/// both have room for a request's events.
fn roomFor(window: anytype, queued: usize) bool {
    const Queue = @TypeOf(window.events);
    return Queue.capacity -| (window.events.len + queued) >= max_events;
}

/// `roomFor` in every window: a request's isn't known before it is read.
fn roomForAll(targets: anytype) bool {
    for (targets) |t| if (!roomFor(t.window, t.queued)) return false;
    return true;
}

/// Answers the `screenshot`s waiting: `draw` renders the frame just built
/// into the bitmap it is given.
pub fn frame(s: *Server, width: i32, height: i32, ctx: anytype, comptime draw: fn (@TypeOf(ctx), *Bitmap) anyerror!void, in: audit.Input) error{OutOfMemory}!void {
    return s.frameOf(0, width, height, ctx, draw, in);
}

/// `frame` for window `id`: answers the requests waiting on it.
pub fn frameOf(s: *Server, id: u32, width: i32, height: i32, ctx: anytype, comptime draw: fn (@TypeOf(ctx), *Bitmap) anyerror!void, in: audit.Input) error{OutOfMemory}!void {
    var shot = false;
    var audits_wanted = false;
    for (s.waiting.items) |w| if (w.window == id) {
        shot = shot or w.what == .screenshot;
        audits_wanted = audits_wanted or w.what == .audit;
    };
    if (!shot and !audits_wanted) return;
    const pixels = try s.gpa.alloc(u32, @intCast(@as(i64, width) * height));
    defer s.gpa.free(pixels);
    var b: Bitmap = .{ .pixels = pixels, .width = width, .height = height, .stride = @intCast(width) };
    b.clear(.hex(0x000000));
    const drawn = if (draw(ctx, &b)) true else |err| blk: {
        log.warn("debug server: frame not drawn ({t})", .{err});
        break :blk false;
    };
    if (audits_wanted) {
        var with = in;
        with.bitmap = if (drawn) b else null;
        var found = try audit.audit(s.gpa, with);
        defer found.deinit();
        var audits = try s.take(.audit, id);
        defer audits.deinit(s.gpa);
        for (audits.items) |w| {
            defer s.gpa.free(w.id);
            try s.replyResult(w.client, w.id, Found{ .items = found.items });
        }
    }
    if (!shot) return;
    const result: ?[]u8 = if (drawn) png.encodeCompressed(s.gpa, b) catch null else null;
    defer if (result) |p| s.gpa.free(p);
    var shots = try s.take(.screenshot, id);
    defer shots.deinit(s.gpa);
    for (shots.items) |w| {
        defer s.gpa.free(w.id);
        if (result) |p| {
            const b64 = try s.gpa.alloc(u8, std.base64.standard.Encoder.calcSize(p.len));
            defer s.gpa.free(b64);
            _ = std.base64.standard.Encoder.encode(b64, p);
            try s.replyResult(w.client, w.id, Shot{ .png = b64, .width = width, .height = height });
        } else try s.replyError(w.client, w.id, -32603, "screenshot failed");
    }
}

/// An audit's findings as JSON.
const Found = struct {
    items: []const audit.Finding,

    pub fn jsonStringify(x: Found, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginArray();
        for (x.items) |f| {
            try w.beginObject();
            try w.objectField("rule");
            try w.write(@tagName(f.rule));
            try w.objectField("criterion");
            try w.write(f.rule.criterion());
            try w.objectField("role");
            try w.write(if (f.node) |n| @tagName(n.role) else null);
            try w.objectField("label");
            try w.write(if (f.node) |n| n.label else "");
            try w.objectField("bounds");
            try w.write(f.bounds);
            try w.objectField("detail");
            try w.write(f.detail);
            try w.endObject();
        }
        try w.endArray();
    }
};

const Shot = struct { png: []const u8, width: i32, height: i32 };

/// Answers the `wait_idle`s waiting: the app has nothing left to do.
pub fn idle(s: *Server) error{OutOfMemory}!void {
    var idles = try s.take(.idle, null);
    defer idles.deinit(s.gpa);
    for (idles.items) |w| {
        defer s.gpa.free(w.id);
        try s.replyResult(w.client, w.id, true);
    }
}

/// Takes the waiting requests of one kind out of `waiting` (replying may
/// drop a client, which changes `waiting`).
fn take(s: *Server, what: @FieldType(Waiting, "what"), window: ?u32) error{OutOfMemory}!std.ArrayList(Waiting) {
    var out: std.ArrayList(Waiting) = .empty;
    errdefer out.deinit(s.gpa);
    var i: usize = 0;
    while (i < s.waiting.items.len) {
        const w = s.waiting.items[i];
        if (w.what == what and (window == null or w.window == window.?)) {
            try out.append(s.gpa, s.waiting.items[i]);
            _ = s.waiting.orderedRemove(i);
        } else i += 1;
    }
    return out;
}

/// Longest name a client gives itself (`hello`).
pub const max_client_name = 64;
/// What a write is answered while `read_only`.
pub const read_only_message = "the app is read-only to debug clients";

/// A client, as `clientList` lists it (#1029).
pub const ClientInfo = struct {
    /// Its process (0 unknown).
    pid: i32,
    /// What it called itself; empty until its `hello`.
    name: []const u8,
    /// When it last asked for a change, ms since 1970; 0 never.
    last_write_ms: i64,
};

/// The clients connected now, into `out` (borrowed until the next
/// poll): for an indicator that an agent is there, and acting.
pub fn clientList(s: *const Server, out: *[max_clients]ClientInfo) []ClientInfo {
    var n: usize = 0;
    for (&s.clients) |*slot| if (slot.*) |*c| {
        out[n] = .{ .pid = c.pid, .name = c.name[0..c.name_len], .last_write_ms = c.last_write_ms };
        n += 1;
    };
    return out[0..n];
}

/// Whether request `m` changes the app; an app method's own `writes`
/// are its (`appMethod`).
fn writes(m: []const u8) bool {
    inline for (.{ "click", "type", "key", "scroll", "fire", "set" }) |w| if (std.mem.eql(u8, m, w)) return true;
    return false;
}

/// A write let through (false: refused, answered); `wrote` notes its
/// time once it's taken.
fn mayWrite(s: *Server, client: usize, id: ?[]const u8) error{OutOfMemory}!bool {
    if (s.readOnly()) {
        try s.replyError(client, id, -32000, read_only_message);
        return false;
    }
    return true;
}

/// A write taken (its params good, or an app method run, failing or not):
/// the client's `last_write_ms`.
fn wrote(s: *Server, client: usize) void {
    if (s.clients[client]) |*c| c.last_write_ms = Log.nowMs();
}

fn accept(s: *Server) void {
    while (true) {
        const fd = switch (sock.accept(s.listener)) {
            .fd => |fd| fd,
            .none => return,
            .exhausted => {
                // The connection stays queued and the listener readable:
                // stop watching it until a client goes.
                log.warn("debug server: out of fds; not accepting until a client closes", .{});
                sock.unwatch(s.epoll, s.listener);
                s.paused = true;
                return;
            },
        };
        const slot = for (&s.clients) |*c| {
            if (c.* == null) break c;
        } else {
            log.info("debug server: {d} clients already; refusing another", .{max_clients});
            sock.close(fd);
            continue;
        };
        sock.watch(s.epoll, fd) catch {
            sock.close(fd);
            continue;
        };
        slot.* = .{ .fd = fd, .pid = sock.peerPid(fd) };
    }
}

/// Reads all that is waiting on a client (epoll is level-triggered: what
/// is left wakes the loop again); false when it is gone.
fn read(s: *Server, slot: *?Client) error{OutOfMemory}!bool {
    const c = &slot.*.?;
    var buf: [16 << 10]u8 = undefined;
    while (true) {
        if (c.buf.items.len > max_buffered) {
            log.info("debug server: a client sent over {d} bytes ahead; closing it", .{max_buffered});
            s.drop(slot);
            return false;
        }
        switch (sock.recv(c.fd, &buf)) {
            .eof => { // closed: what it sent is still answered
                // A last request without a newline still counts.
                if (c.buf.items.len > 0 and c.buf.items[c.buf.items.len - 1] != '\n') try c.buf.append(s.gpa, '\n');
                c.eof = true;
                // Readable for good now: watch only for a full hang-up
                // (epoll reports it whatever the mask), and room for
                // replies.
                s.rewatch(c);
                return true;
            },
            .bytes => |n| try c.buf.appendSlice(s.gpa, buf[0..n]),
            .again => return true,
            .failed => {
                s.drop(slot);
                return false;
            },
        }
    }
}

fn drop(s: *Server, slot: *?Client) void {
    const c = &slot.*.?;
    sock.unwatch(s.epoll, c.fd);
    sock.close(c.fd);
    for (c.follows, 0..) |f, k| if (f != null) s.ringOf(@fromBackingInt(@intCast(k))).follow(-1);
    c.buf.deinit(s.gpa);
    c.out.deinit(s.gpa);
    const index = (@intFromPtr(slot) - @intFromPtr(&s.clients)) / @sizeOf(?Client);
    var i: usize = 0;
    while (i < s.waiting.items.len) {
        if (s.waiting.items[i].client == index) {
            s.gpa.free(s.waiting.orderedRemove(i).id);
        } else i += 1;
    }
    slot.* = null;
    if (s.paused) {
        s.paused = false;
        sock.watch(s.epoll, s.listener) catch {
            s.paused = true;
        };
    }
}

/// Handles one request line; true when it injected input.
fn handle(s: *Server, client: usize, targets: anytype, stats: anytype, line: []const u8) error{OutOfMemory}!bool {
    var arena_state = std.heap.ArenaAllocator.init(s.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch {
        try s.replyError(client, "null", -32700, "parse error");
        return false;
    };
    if (req != .object) {
        try s.replyError(client, "null", -32600, "invalid request");
        return false;
    }
    // An id is a string, a number or null (never nested: it is echoed);
    // none makes a notification, which gets no reply.
    const id: ?[]const u8 = if (req.object.get("id")) |v| switch (v) {
        .null, .integer, .float, .number_string, .string => std.json.Stringify.valueAlloc(arena, v, .{}) catch return error.OutOfMemory,
        else => {
            try s.replyError(client, "null", -32600, "invalid request");
            return false;
        },
    } else null;
    const method = req.object.get("method") orelse std.json.Value.null;
    if (method != .string) {
        try s.replyError(client, id, -32600, "invalid request");
        return false;
    }
    const params: ?std.json.ObjectMap = if (req.object.get("params")) |p| (if (p == .object) p.object else null) else null;
    const m = method.string;

    if (writes(m) and !try s.mayWrite(client, id)) return false;
    if (std.mem.eql(u8, m, "hello")) {
        const name = string(params, "name") orelse return s.invalid(client, id);
        if (name.len == 0 or name.len > max_client_name) return s.invalid(client, id);
        for (name) |ch| if (ch < 0x20 or ch > 0x7e) return s.invalid(client, id);
        const c = &s.clients[client].?;
        @memcpy(c.name[0..name.len], name);
        c.name_len = @intCast(name.len);
        try s.replyResult(client, id, .{ .read_only = s.readOnly() });
        return false;
    }
    if (std.mem.eql(u8, m, "stats")) {
        try s.replyResult(client, id, stats);
        return false;
    }
    if (std.mem.eql(u8, m, "windows")) {
        try s.replyResult(client, id, Windows(@TypeOf(targets)){ .targets = targets });
        return false;
    }
    if (std.mem.eql(u8, m, "about")) {
        // The main window's title (id 0); closed (#563), none: empty.
        var title: []const u8 = "";
        for (targets) |t| {
            if (t.id == 0) title = t.title;
        }
        try s.replyResult(client, id, About{ .app_id = s.appId(), .pid = s.pid, .title = title, .windows = targets.len });
        return false;
    }
    if (std.mem.eql(u8, m, "counts")) return s.countsRequest(client, id, arena, params);
    if (std.mem.eql(u8, m, "overlay")) return s.overlayRequest(client, id, params);
    if (std.mem.eql(u8, m, "profile")) return s.profileRequest(client, id, arena, params);
    if (std.mem.eql(u8, m, "perf")) return s.perfRequest(client, id, arena, params);
    if (std.mem.eql(u8, m, "dev_error")) {
        // #1149: a failing build's output, shown over the app; empty
        // clears it. A write.
        const text = string(params, "text") orelse return s.invalid(client, id);
        if (!std.unicode.utf8ValidateSlice(text)) return s.invalid(client, id);
        if (!try s.mayWrite(client, id)) return false;
        s.wrote(client);
        var n = @min(text.len, max_dev_error);
        while (n > 0 and n < text.len and (text[n] & 0xc0) == 0x80) n -= 1;
        @memcpy(s.dev_error[0..n], text[0..n]);
        s.dev_error_len = n;
        s.dev_error_serial +%= 1;
        try s.replyResult(client, id, true);
        return true;
    }
    if (std.mem.eql(u8, m, "dev_quit")) {
        // #1149: `zui dev`'s restart: the app writes its dev state and
        // ends `run`, as a close would. A write.
        if (!try s.mayWrite(client, id)) return false;
        s.wrote(client);
        s.quit_asked = true;
        try s.replyResult(client, id, true);
        return true;
    }
    if (std.mem.eql(u8, m, "diagnostics")) {
        try s.replyResult(client, id, DiagnosticList{ .recent = s.diagnostics });
        return false;
    }
    if (std.mem.eql(u8, m, "values")) {
        try s.replyResult(client, id, ValueList{ .values = s.values });
        return false;
    }
    if (std.mem.eql(u8, m, "get")) {
        const name = string(params, "name") orelse return s.invalid(client, id);
        const e = s.findValue(name) orelse return s.fail(client, id, -32602, "unknown value");
        try s.replyResult(client, id, ValueJson{ .e = e });
        return false;
    }
    if (std.mem.eql(u8, m, "set")) return s.setRequest(client, id, params);
    if (std.mem.eql(u8, m, "methods")) {
        try s.replyResult(client, id, MethodList{ .methods = s.methods });
        return false;
    }
    if (std.mem.startsWith(u8, m, Methods.prefix)) return s.appMethod(client, id, arena, m, req.object.get("params"));
    if (std.mem.eql(u8, m, "logs")) return s.logsRequest(client, id, params);
    if (std.mem.eql(u8, m, "events")) return s.eventsRequest(client, id, params);
    if (std.mem.eql(u8, m, "frames")) return s.framesRequest(client, id, params);
    if (std.mem.eql(u8, m, "wait_idle")) {
        const notified = id orelse return false; // nobody to answer
        const owned = try s.gpa.dupe(u8, notified);
        errdefer s.gpa.free(owned);
        try s.waiting.append(s.gpa, .{ .client = client, .id = owned, .what = .idle });
        return false;
    }
    // The rest act on one window: the one named, else the main one.
    const want: i64 = if (params) |p| if (p.get("window")) |v| switch (v) {
        .integer => |n| n,
        else => return s.invalid(client, id),
    } else 0 else 0;
    const target = for (targets) |*t| {
        if (t.id == want) break t;
    } else return s.invalid(client, id);
    const window = target.window;

    if (std.mem.eql(u8, m, "tree")) {
        try s.replyResult(client, id, Tree{ .nodes = target.nodes });
        return false;
    }
    if (std.mem.eql(u8, m, "inspect")) return s.inspectRequest(client, id, params, target.id, target.nodes);
    if (std.mem.eql(u8, m, "actions")) {
        try s.replyResult(client, id, ActList{ .acts = s.actsFor(target.id) });
        return false;
    }
    if (std.mem.eql(u8, m, "fire")) {
        const name = string(params, "name") orelse return s.invalid(client, id);
        const a = for (s.actsFor(target.id)) |k| {
            if (std.mem.eql(u8, k.name, name)) break k;
        } else return s.fail(client, id, -32602, "unknown action");
        if (!a.enabled) return s.fail(client, id, -32602, "action disabled");
        if (s.fired.items.len >= max_fired) return s.fail(client, id, -32000, "too many fired");
        try s.fired.ensureUnusedCapacity(s.gpa, 1);
        s.fired.appendAssumeCapacity(.{ .window = target.id, .name = try s.gpa.dupe(u8, name) });
        s.wrote(client);
        try s.replyResult(client, id, true);
        return true;
    }
    if (std.mem.eql(u8, m, "screenshot") or std.mem.eql(u8, m, "audit")) {
        const notified = id orelse return false; // nobody to answer
        const owned = try s.gpa.dupe(u8, notified);
        errdefer s.gpa.free(owned);
        const what: @FieldType(Waiting, "what") = if (m[0] == 's') .screenshot else .audit;
        try s.waiting.append(s.gpa, .{ .client = client, .id = owned, .what = what, .window = target.id });
        return true;
    }
    if (std.mem.eql(u8, m, "click")) {
        const x = number(params, "x") orelse return s.invalid(client, id);
        const y = number(params, "y") orelse return s.invalid(client, id);
        const button: Event.MouseButton = if (string(params, "button")) |b| std.meta.stringToEnum(Event.MouseButton, b) orelse return s.invalid(client, id) else .left;
        // Held with its modifiers (a Shift-click, replayed).
        const mods = modsOf(params) orelse return s.invalid(client, id);
        window.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
        window.inject(.{ .pointer_button = .{ .button = button, .pressed = true, .x = x, .y = y, .mods = mods } });
        window.inject(.{ .pointer_button = .{ .button = button, .pressed = false, .x = x, .y = y, .mods = mods } });
    } else if (std.mem.eql(u8, m, "type")) {
        const text = string(params, "text") orelse return s.invalid(client, id);
        if (text.len > max_text or !std.unicode.utf8ValidateSlice(text)) return s.invalid(client, id);
        var rest = text;
        while (rest.len > 0) {
            const t: Event.Text = .init(rest);
            if (t.len == 0) break;
            window.inject(.{ .text = t });
            rest = rest[t.len..];
        }
    } else if (std.mem.eql(u8, m, "key")) {
        const name = string(params, "key") orelse return s.invalid(client, id);
        const k = std.meta.stringToEnum(keys.Key, name) orelse return s.invalid(client, id);
        const mods = modsOf(params) orelse return s.invalid(client, id);
        window.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = true } });
        window.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = false } });
    } else if (std.mem.eql(u8, m, "scroll")) {
        const x = number(params, "x") orelse return s.invalid(client, id);
        const y = number(params, "y") orelse return s.invalid(client, id);
        const dx = if (has(params, "dx")) number(params, "dx") orelse return s.invalid(client, id) else 0;
        const dy = if (has(params, "dy")) number(params, "dy") orelse return s.invalid(client, id) else 0;
        const mods = modsOf(params) orelse return s.invalid(client, id);
        window.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
        window.inject(.{ .scroll = .{ .x = dx, .y = dy, .source = .continuous, .mods = mods } });
    } else {
        try s.replyError(client, id, -32601, "method not found");
        return false;
    }
    s.wrote(client);
    try s.replyResult(client, id, true);
    return true;
}

/// `params.mods`, `key`'s and `scroll`'s: an array of "ctrl", "shift",
/// "alt", "super"; none held when absent; null when it's anything else.
fn modsOf(params: ?std.json.ObjectMap) ?keys.Mods {
    var mods: keys.Mods = .{};
    const p = params orelse return mods;
    const list = p.get("mods") orelse return mods;
    if (list != .array) return null;
    for (list.array.items) |v| {
        if (v != .string) return null;
        if (std.mem.eql(u8, v.string, "ctrl")) mods.ctrl = true else if (std.mem.eql(u8, v.string, "shift")) mods.shift = true else if (std.mem.eql(u8, v.string, "alt")) mods.alt = true else if (std.mem.eql(u8, v.string, "super")) mods.super = true else return null;
    }
    return mods;
}

/// An app's method (#1027): its params checked, its handler run on this
/// (the frame's) thread, its JSON result or error sent; true (a frame)
/// for one that writes and ran.
fn appMethod(s: *Server, client: usize, id: ?[]const u8, arena: std.mem.Allocator, name: []const u8, params: ?std.json.Value) error{OutOfMemory}!bool {
    const ms = s.methods orelse return s.fail(client, id, -32601, "method not found");
    // A copy: the handler may remove or add methods (its own too).
    const e = (ms.find(name) orelse return s.fail(client, id, -32601, "method not found")).*;
    if (e.writes and !try s.mayWrite(client, id)) return false;
    const answer = Methods.run(e, arena, params) catch |err| {
        if (e.writes) s.wrote(client); // it may have run, and changed things
        return err;
    };
    if (e.writes and answer != .invalid_params) s.wrote(client); // it ran
    switch (answer) {
        .ok => |json| try s.replyRaw(client, id, json),
        .invalid_params => return s.invalid(client, id),
        .bad_result => {
            // It ran: what it wrote may have changed things (#1027 review).
            try s.replyError(client, id, -32603, "result too large or not JSON");
            return e.writes;
        },
        .failed => |why| {
            try s.replyErrorText(client, id, -32000, why);
            return e.writes; // it may have changed things before it failed
        },
    }
    return e.writes;
}

fn fail(s: *Server, client: usize, id: ?[]const u8, code: i32, message: []const u8) error{OutOfMemory}!bool {
    try s.replyError(client, id, code, message);
    return false;
}

fn findValue(s: *const Server, name: []const u8) ?*const Values.Entry {
    return if (s.values) |v| v.find(name) else null;
}

/// `set {name, value}` (#946): the value checked against the kind, then
/// the app's setter; true when it took it (a frame then).
fn setRequest(s: *Server, client: usize, id: ?[]const u8, params: ?std.json.ObjectMap) error{OutOfMemory}!bool {
    const name = string(params, "name") orelse return s.invalid(client, id);
    const raw = params.?.get("value") orelse return s.invalid(client, id);
    const e = s.findValue(name) orelse return s.fail(client, id, -32602, "unknown value");
    // In `Values.set`'s order: read-only before the kind.
    if (!e.writable()) return s.fail(client, id, -32602, "read-only");
    const wrong = "wrong type";
    const x: Values.Value = switch (e.kind) {
        .bool => if (raw == .bool) .{ .bool = raw.bool } else return s.fail(client, id, -32602, wrong),
        .int => switch (raw) {
            .integer => |n| .{ .int = n },
            // Past i64 (std.json keeps it as text).
            .number_string => return s.fail(client, id, -32602, "invalid value"),
            else => return s.fail(client, id, -32602, wrong),
        },
        .float => switch (raw) {
            .integer => |n| .{ .float = @floatFromInt(n) },
            .float => |f| .{ .float = f },
            .number_string => |t| .{ .float = std.fmt.parseFloat(f64, t) catch std.math.inf(f64) },
            else => return s.fail(client, id, -32602, wrong),
        },
        .text => if (raw == .string) .{ .text = raw.string } else return s.fail(client, id, -32602, wrong),
    };
    s.values.?.set(name, x) catch |err| return switch (err) {
        error.UnknownValue => s.fail(client, id, -32602, "unknown value"),
        error.ReadOnly => s.fail(client, id, -32602, "read-only"),
        error.WrongType => s.fail(client, id, -32602, wrong),
        error.InvalidValue => s.fail(client, id, -32602, "invalid value"),
        // The app's setter refused: its error's name, an identifier.
        else => s.fail(client, id, -32000, @errorName(err)),
    };
    s.wrote(client);
    try s.replyResult(client, id, true);
    return true;
}

fn invalid(s: *Server, client: usize, id: ?[]const u8) error{OutOfMemory}!bool {
    try s.replyError(client, id, -32602, "invalid params");
    return false;
}

fn number(params: ?std.json.ObjectMap, name: []const u8) ?f32 {
    const v = (params orelse return null).get(name) orelse return null;
    const f: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return null,
    };
    if (!std.math.isFinite(f) or @abs(f) > 1e7) return null;
    return @floatCast(f);
}

fn has(params: ?std.json.ObjectMap, name: []const u8) bool {
    return if (params) |p| p.get(name) != null else false;
}

/// A bool param: `.absent` when not given, `.bad` when not a bool.
fn boolParam(params: ?std.json.ObjectMap, name: []const u8) union(enum) { absent, bad, v: bool } {
    const p = params orelse return .absent;
    const v = p.get(name) orelse return .absent;
    return if (v == .bool) .{ .v = v.bool } else .bad;
}

/// #1143: `counts {on?, reset?}`: turns counting on or off, resets it,
/// then answers `{on, frames, dropped, nodes: [{id, kind, text, built,
/// skipped, ns}]}`, the most built first.
fn countsRequest(s: *Server, client: usize, id: ?[]const u8, arena: std.mem.Allocator, params: ?std.json.ObjectMap) error{OutOfMemory}!bool {
    const on = boolParam(params, "on");
    const reset = boolParam(params, "reset");
    if (on == .bad or reset == .bad) return s.invalid(client, id);
    const c = s.counts orelse return s.fail(client, id, -32000, "no counts in this app");
    // Turning counting on or off, or resetting it, is a write; reading isn't.
    if (on == .v or reset == .v) {
        if (!try s.mayWrite(client, id)) return false;
        s.wrote(client);
    }
    switch (on) {
        .v => |v| c.set(v),
        else => {},
    }
    if (reset == .v and reset.v) c.reset();
    try s.replyResult(client, id, .{ .on = c.on, .frames = c.frames, .dropped = c.dropped, .nodes = try c.list(arena) });
    return false;
}

/// #1144: `profile {action: "start"|"stop", budget_ms?}`: start drops a
/// last one and starts another; stop answers `{summary, trace}` (the
/// Chrome trace as an object), `budget_ms` (1 to 10000, default 16.7)
/// the summary's budget.
fn profileRequest(s: *Server, client: usize, id: ?[]const u8, arena: std.mem.Allocator, params: ?std.json.ObjectMap) error{OutOfMemory}!bool {
    const what = string(params, "action") orelse return s.invalid(client, id);
    var budget: f64 = @import("../core/profile.zig").default_budget_ms;
    if (params.?.get("budget_ms")) |b| budget = switch (b) {
        .integer => |n| @floatFromInt(n),
        .float => |x| x,
        else => return s.invalid(client, id),
    };
    if (!(budget >= 1 and budget <= 10_000)) return s.invalid(client, id);
    const p = s.profile orelse return s.fail(client, id, -32000, "no profile in this app");
    if (std.mem.eql(u8, what, "start")) {
        if (!try s.mayWrite(client, id)) return false;
        s.wrote(client);
        p.start(0);
        try s.replyResult(client, id, .{ .on = true });
        return false;
    }
    if (!std.mem.eql(u8, what, "stop")) return s.invalid(client, id);
    // Stopping ends a recording someone started: a write too.
    if (!try s.mayWrite(client, id)) return false;
    s.wrote(client);
    p.stop();
    var trace: std.Io.Writer.Allocating = .init(arena);
    p.write(&trace.writer) catch return error.OutOfMemory;
    try s.replyResult(client, id, .{ .summary = p.summary(budget), .trace = Raw{ .json = trace.written() } });
    return false;
}

/// #1146: `inspect {on?, x?, y?, window?}`: `on` starts or ends pick
/// mode (the builder's nodes recorded each frame); `x, y` (window pixels)
/// picks from the last frame shown: `{on, node, region, semantic, state}`,
/// each null when nothing's there. `on` is refused to read-only clients;
/// a pick isn't.
fn inspectRequest(s: *Server, client: usize, id: ?[]const u8, params: ?std.json.ObjectMap, window: u32, nodes: []const semantics.Node) error{OutOfMemory}!bool {
    const ins = s.inspector orelse return s.fail(client, id, -32000, "no inspector in this app");
    const on = boolParam(params, "on");
    const x = numberParam(params, "x");
    const y = numberParam(params, "y");
    if (on == .bad or x == .bad or y == .bad or (x == .v) != (y == .v)) return s.invalid(client, id);
    // Pick mode on or off is a write (it records every frame); a pick
    // reads only.
    if (on == .v) {
        if (!try s.mayWrite(client, id)) return false;
        s.wrote(client);
        ins.set(on.v);
    }
    if (x != .v) {
        try s.replyResult(client, id, .{ .on = ins.on });
        // Pick mode just on: a frame records the nodes to pick from.
        return on == .v and on.v;
    }
    const px = x.v;
    const py = y.v;
    const node = if (window == 0) ins.nodeAt(px, py) else null;
    // Regions and input state are the main window's alone (another's
    // are swapped in only to build its frames): none for another.
    const in = if (window == 0) s.input else null;
    const region = if (in) |i| inspect.regionAt(i.regions.items, px, py) else null;
    const sem = inspect.semanticAt(nodes, px, py);
    try s.replyResult(client, id, Inspected{ .on = ins.on, .node = node, .region = region, .semantic = if (sem) |k| &nodes[k] else null, .semantic_index = sem, .nodes = nodes, .input = in });
    return false;
}

/// A number param: `.absent`, `.bad` (not a finite number), or its value.
fn numberParam(params: ?std.json.ObjectMap, name: []const u8) union(enum) { absent, bad, v: f32 } {
    const p = params orelse return .absent;
    const v = p.get(name) orelse return .absent;
    const f: f64 = switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => return .bad,
    };
    if (!std.math.isFinite(f) or @abs(f) > 1e7) return .bad;
    return .{ .v = @floatCast(f) };
}

const Inspected = struct {
    on: bool,
    node: ?inspect.Picked,
    region: ?@import("../core/input.zig").Region,
    semantic: ?*const semantics.Node,
    /// Its place in the tree `tree` gives (its ancestors by `parent`).
    semantic_index: ?usize = null,
    /// The tree it's in, this snapshot's: its ancestors' roles and labels
    /// written with it (`ancestors`), so a client tells whether it lies
    /// inside a node it named without a second read.
    nodes: []const semantics.Node = &.{},
    input: ?*const @import("../core/input.zig").Input,

    pub fn jsonStringify(x: Inspected, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginObject();
        try w.objectField("on");
        try w.write(x.on);
        try w.objectField("node");
        if (x.node) |n| {
            try w.write(.{ .kind = n.kind, .style = n.style[0..n.style_len], .text = n.text[0..n.text_len], .id = n.path, .rect = n.rect });
        } else try w.write(null);
        try w.objectField("region");
        if (x.region) |r| {
            try w.write(.{ .id = @backingInt(r.id), .rect = r.rect, .sense = r.sense });
        } else try w.write(null);
        try w.objectField("semantic");
        if (x.semantic) |n| {
            try w.beginObject();
            try w.objectField("role");
            try w.write(@tagName(n.role));
            try w.objectField("label");
            try w.write(n.label);
            try w.objectField("value");
            try w.write(n.value);
            try w.objectField("description");
            try w.write(n.description);
            try w.objectField("state");
            try w.write(n.state);
            try w.objectField("bounds");
            try w.write(n.bounds);
            try w.objectField("index");
            try w.write(x.semantic_index);
            try w.objectField("ancestors");
            try w.beginArray();
            var at = if (x.semantic_index) |k| if (k < x.nodes.len) x.nodes[k].parent else null else null;
            var steps: usize = 0;
            while (at) |p| : (steps += 1) {
                if (p >= x.nodes.len or steps > x.nodes.len) break;
                try w.write(.{ .role = @tagName(x.nodes[p].role), .label = x.nodes[p].label });
                at = x.nodes[p].parent;
            }
            try w.endArray();
            try w.endObject();
        } else try w.write(null);
        try w.objectField("state");
        if (x.region) |r| if (x.input) |in| {
            try w.write(.{ .hovered = in.hovered == r.id, .pressed = in.active == r.id, .focused = in.focused == r.id });
        } else try w.write(null) else try w.write(null);
        try w.endObject();
    }
};

/// #1145: `perf {budget_ms?}`: the performance audit of the frames kept,
/// `{items: [diagnostic JSON]}`.
fn perfRequest(s: *Server, client: usize, id: ?[]const u8, arena: std.mem.Allocator, params: ?std.json.ObjectMap) error{OutOfMemory}!bool {
    var opts: @import("../core/perf_audit.zig").Options = .{};
    if (params) |p| if (p.get("budget_ms")) |b| {
        opts.budget_ms = switch (b) {
            .integer => |n| @floatFromInt(n),
            .float => |x| x,
            else => return s.invalid(client, id),
        };
    };
    if (!(opts.budget_ms >= 1 and opts.budget_ms <= 10_000)) return s.invalid(client, id);
    const times = s.frame_times orelse return s.fail(client, id, -32000, "no frames in this app");
    const found = try @import("../core/perf_audit.zig").ofTimes(arena, times, opts);
    try s.replyResult(client, id, PerfList{ .items = found });
    return false;
}

const PerfList = struct {
    items: []const @import("../core/diagnostic.zig").Diagnostic,

    pub fn jsonStringify(x: PerfList, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginObject();
        try w.objectField("items");
        try w.beginArray();
        for (x.items) |d| {
            try w.beginWriteRaw();
            d.writeJson(w.writer) catch return error.WriteFailed;
            w.endWriteRaw();
        }
        try w.endArray();
        try w.endObject();
    }
};

/// #1143: `overlay {damage?, widgets?}`: what's outlined over each frame
/// shown; answers the overlay as it is then.
fn overlayRequest(s: *Server, client: usize, id: ?[]const u8, params: ?std.json.ObjectMap) error{OutOfMemory}!bool {
    const damage = boolParam(params, "damage");
    const widgets = boolParam(params, "widgets");
    if (damage == .bad or widgets == .bad) return s.invalid(client, id);
    const o = s.overlay orelse return s.fail(client, id, -32000, "no overlay in this app");
    // Changing what's drawn over the app is a write; reading isn't.
    if (damage == .v or widgets == .v) {
        if (!try s.mayWrite(client, id)) return false;
        s.wrote(client);
    }
    if (damage == .v) o.damage = damage.v;
    if (widgets == .v) o.widgets = widgets.v;
    s.overlay_changed = s.overlay_changed or damage == .v or widgets == .v;
    try s.replyResult(client, id, o.*);
    return false;
}

fn string(params: ?std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = (params orelse return null).get(name) orelse return null;
    return if (v == .string) v.string else null;
}

/// A value as `values` and `get` give it (#946): text cut at
/// `Values.max_text` on a character (`cut`), bad bytes U+FFFD; a float
/// not finite null.
const ValueJson = struct {
    e: *const Values.Entry,

    pub fn jsonStringify(x: ValueJson, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginObject();
        try w.objectField("name");
        try w.write(x.e.name());
        try w.objectField("kind");
        try w.write(@tagName(x.e.kind));
        try w.objectField("value");
        var buf: [Values.max_text + 4]u8 = undefined;
        var cut = false;
        switch (x.e.read()) {
            .bool => |b| try w.write(b),
            .int => |n| try w.write(n),
            .float => |f| if (std.math.isFinite(f)) try w.write(f) else try w.write(null),
            .text => |t| {
                // A character can't pass the larger buffer's end unless the
                // text is past `max_text`.
                var clean = Log.sanitize(&buf, t);
                cut = clean.len > Values.max_text;
                if (cut) clean = Log.sanitize(buf[0..Values.max_text], t);
                try w.write(clean);
            },
        }
        try w.objectField("writable");
        try w.write(x.e.writable());
        if (cut) {
            try w.objectField("cut");
            try w.write(true);
        }
        try w.endObject();
    }
};

/// #1140: `diagnostics`' answer: `{total, items: [diagnostic JSON]}`.
const DiagnosticList = struct {
    recent: ?*const @import("../core/diagnostic.zig").Recent,

    pub fn jsonStringify(x: DiagnosticList, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginObject();
        try w.objectField("total");
        try w.write(if (x.recent) |r| r.total else 0);
        try w.objectField("items");
        try w.beginArray();
        if (x.recent) |r| for (r.slice()) |*st| {
            try w.beginWriteRaw();
            st.diagnostic().writeJson(w.writer) catch return error.WriteFailed;
            w.endWriteRaw();
        };
        try w.endArray();
        try w.endObject();
    }
};

const ValueList = struct {
    values: ?*const Values,

    pub fn jsonStringify(x: ValueList, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginArray();
        if (x.values) |v| for (v.entries.items) |*e| try w.write(ValueJson{ .e = e });
        try w.endArray();
    }
};

/// The app's methods as `methods` gives them (#1027): name,
/// description, params (the schema, as the app gave it: checked JSON)
/// and writes.
const MethodList = struct {
    methods: ?*const Methods,

    pub fn jsonStringify(x: MethodList, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginArray();
        if (x.methods) |ms| for (ms.entries.items) |e| {
            try w.beginObject();
            try w.objectField("name");
            try w.write(e.name);
            try w.objectField("description");
            try w.write(e.description);
            try w.objectField("params");
            try w.beginWriteRaw();
            try w.writer.writeAll(e.params);
            w.endWriteRaw();
            try w.objectField("writes");
            try w.write(e.writes);
            try w.endObject();
        };
        try w.endArray();
    }
};

/// The actions as `actions` gives them (#946).
const ActList = struct {
    acts: []const Act,

    pub fn jsonStringify(x: ActList, w: *std.json.Stringify) std.json.Stringify.Error!void {
        var buf: [max_action_name]u8 = undefined;
        try w.beginArray();
        for (x.acts) |a| {
            try w.beginObject();
            try w.objectField("name");
            try w.write(Log.sanitize(&buf, a.name));
            try w.objectField("label");
            try w.write(Log.sanitize(&buf, a.label));
            try w.objectField("shortcut");
            try w.write(a.shortcut);
            try w.objectField("enabled");
            try w.write(a.enabled);
            try w.objectField("checked");
            try w.write(a.checked);
            try w.endObject();
        }
        try w.endArray();
    }
};

/// What `about` answers (#944).
const About = struct {
    app_id: []const u8,
    pid: i32,
    version: []const u8 = build_options.version,
    title: []const u8,
    windows: usize,
};

/// The open windows as JSON.
fn Windows(comptime Targets: type) type {
    return struct {
        targets: Targets,

        pub fn jsonStringify(x: @This(), w: *std.json.Stringify) std.json.Stringify.Error!void {
            try w.beginArray();
            for (x.targets) |t| {
                try w.beginObject();
                try w.objectField("id");
                try w.write(t.id);
                try w.objectField("title");
                try w.write(t.title);
                try w.objectField("width");
                try w.write(t.width);
                try w.objectField("height");
                try w.write(t.height);
                try w.objectField("focused");
                try w.write(t.focused);
                try w.endObject();
            }
            try w.endArray();
        }
    };
}

/// The semantic tree as JSON.
const Tree = struct {
    nodes: []const semantics.Node,

    /// Writes the tree as JSON.
    pub fn jsonStringify(t: Tree, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.beginArray();
        for (t.nodes) |n| {
            try w.beginObject();
            try w.objectField("role");
            try w.write(@tagName(n.role));
            try w.objectField("label");
            try w.write(n.label);
            try w.objectField("value");
            try w.write(n.value);
            try w.objectField("description");
            try w.write(n.description);
            try w.objectField("state");
            try w.write(n.state);
            try w.objectField("bounds");
            try w.write(n.bounds);
            try w.objectField("parent");
            try w.write(n.parent);
            try w.objectField("depth");
            try w.write(n.depth);
            try w.endObject();
        }
        try w.endArray();
    }
};

/// Replies to request `id`; a notification (null) gets none.
fn replyResult(s: *Server, client: usize, id: ?[]const u8, result: anytype) error{OutOfMemory}!void {
    const id_text = id orelse return;
    var out: std.Io.Writer.Allocating = .init(s.gpa);
    defer out.deinit();
    const w = &out.writer;
    w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":", .{id_text}) catch return error.OutOfMemory;
    std.json.Stringify.value(result, .{}, w) catch return error.OutOfMemory;
    w.writeAll("}\n") catch return error.OutOfMemory;
    try s.send(client, out.written());
}

/// A result that is JSON already (an app method's, checked).
fn replyRaw(s: *Server, client: usize, id: ?[]const u8, json: []const u8) error{OutOfMemory}!void {
    const id_text = id orelse return;
    var out: std.Io.Writer.Allocating = .init(s.gpa);
    defer out.deinit();
    out.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}\n", .{ id_text, json }) catch return error.OutOfMemory;
    try s.send(client, out.written());
}

/// An error whose message is the app's text, escaped.
fn replyErrorText(s: *Server, client: usize, id: ?[]const u8, code: i32, message: []const u8) error{OutOfMemory}!void {
    const id_text = id orelse return;
    var out: std.Io.Writer.Allocating = .init(s.gpa);
    defer out.deinit();
    const w = &out.writer;
    w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":", .{ id_text, code }) catch return error.OutOfMemory;
    std.json.Stringify.value(message, .{}, w) catch return error.OutOfMemory;
    w.writeAll("}}\n") catch return error.OutOfMemory;
    try s.send(client, out.written());
}

fn replyError(s: *Server, client: usize, id: ?[]const u8, code: i32, message: []const u8) error{OutOfMemory}!void {
    const id_text = id orelse return;
    var out: std.Io.Writer.Allocating = .init(s.gpa);
    defer out.deinit();
    out.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}\n", .{ id_text, code, message }) catch return error.OutOfMemory;
    try s.send(client, out.written());
}

/// Queues a reply and writes what the socket takes; a client leaving
/// more than `max_queued` bytes unread is dropped.
fn send(s: *Server, client: usize, bytes: []const u8) error{OutOfMemory}!void {
    const slot = &s.clients[client];
    const c = if (slot.*) |*c| c else return;
    if (c.unsent() + bytes.len > s.max_queued) {
        log.info("debug server: a client left over {d} bytes of replies unread; closing it", .{s.max_queued});
        s.drop(slot);
        return;
    }
    // What was written goes before the queue grows.
    c.out.replaceRangeAssumeCapacity(0, c.sent, &.{});
    c.sent = 0;
    try c.out.appendSlice(s.gpa, bytes);
    _ = s.flush(slot);
}

/// Writes queued replies until the socket is full; false when the client
/// went (dropped).
fn flush(s: *Server, slot: *?Client) bool {
    const c = &slot.*.?;
    if (c.unsent() == 0) return true;
    while (c.unsent() > 0) {
        const rest = c.out.items[c.sent..];
        switch (sock.send(c.fd, rest)) {
            .bytes => |n| c.sent += n,
            .again => break,
            .failed => |e| {
                log.info("debug server: client not reading ({s}); closing it", .{e});
                s.drop(slot);
                return false;
            },
        }
    }
    if (c.unsent() == 0) {
        c.out.clearRetainingCapacity();
        c.sent = 0;
        if (c.out.capacity > 1 << 20) c.out.clearAndFree(s.gpa); // a screenshot's worth: give it back
    }
    s.rewatch(c); // for room while something waits, not after
    return true;
}

/// Sets what wakes the loop for a client: input until its end, room
/// while replies wait.
fn rewatch(s: *Server, c: *const Client) void {
    sock.rewatch(s.epoll, c.fd, !c.eof, c.unsent() > 0);
}

test "#946 review: the action hash tells a label from the shortcut after it" {
    const joined = [_]action.Action{.{ .name = "save", .label = "SaveCtrl+S" }};
    const apart = [_]action.Action{.{ .name = "save", .label = "Save", .shortcut = .ctrl(.s) }};
    try std.testing.expect(hashActions(&joined) != hashActions(&apart));
}

test "#467: a request over the socket answered, on Linux and on Windows" {
    const Headless = @import("../platform/headless/Window.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &dir_buf);
    var path_buf: [sock.max_path + 1]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}{c}d.sock", .{ dir_buf[0..n], std.fs.path.sep }, 0) catch return error.SkipZigTest;
    var s = try listen(std.testing.allocator, path);
    defer s.deinit();
    var w = try Headless.open(std.testing.allocator, 40, 30, 1);
    defer w.close();
    const c = try sock.testConnect(path);
    defer sock.close(c);
    const req = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"about\"}\n";
    try std.testing.expect(sock.send(c, req) == .bytes);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    var buf: [4096]u8 = undefined;
    var tries: usize = 0;
    while (std.mem.indexOfScalar(u8, got.items, '\n') == null and tries < 2000) : (tries += 1) {
        _ = try s.poll(&w, &.{}, .{}, 0);
        switch (sock.recv(c, &buf)) {
            .bytes => |k| try got.appendSlice(std.testing.allocator, buf[0..k]),
            .again => std.Thread.yield() catch {},
            else => return error.RecvFailed,
        }
    }
    const reply = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, got.items, .{});
    defer reply.deinit();
    try std.testing.expectEqual(7, reply.value.object.get("id").?.integer);
    try std.testing.expectEqual(sock.pid(), @as(i32, @intCast(reply.value.object.get("result").?.object.get("pid").?.integer)));
}
