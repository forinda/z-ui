// SPDX-License-Identifier: MIT

//! A window with no screen: frames are drawn into memory and input comes
//! only from `inject`. Tests in CI and agents run a UI through it with no
//! compositor. It has the methods `Ui.run` uses on a real window
//! (`nextEvent`, `frame`, `present`, `wait`, ...), so the same app code
//! runs on either.
//!
//! There is one buffer, and it keeps what was drawn: each frame repaints
//! only what changed (render/damage.zig), as on screen.
//!
//! Time passes only when the caller says: `advance(ms)` lets the clock run
//! that far. `wait` jumps to the next thing due within that budget (a held
//! key's next repeat, the next frame callback `frame_ms` after a present)
//! and makes it happen. When nothing more is due before the budget ends,
//! the clock moves to its end and `wait` closes the window: `Ui.run` on a
//! headless window builds the frames that the injected events and the
//! time given call for, then returns. Runs are deterministic: the same
//! input and steps give the same frames.
//!
//! The wall clock (`wall_ns`) moves with `clock`; `setWall` sets it as
//! a user or NTP would (no awake time passes), and the wall-clock timer
//! (`setWallTimer`, a Wayland window's timerfd) fires when the wall
//! reaches its time, or says the clock changed when it is set while
//! armed (`takeWallTimer`).
//!
//! Several windows: `openWindow` on one opens another of the same app
//! (`Ui.openWindow`), as a Wayland window opens a second toplevel on its
//! connection. They share the first one's clock; its `wait` waits for
//! all of them (each window's frame callbacks), and its time running out
//! closes only it.

const launch = @import("../launch.zig");
const std = @import("std");
const event = @import("../event.zig");
const Event = event.Event;
const Cursor = @import("../cursor.zig").Cursor;
const WindowFrame = @import("../frame.zig");
const app_id = @import("../app_id.zig");
const formats = @import("../formats.zig");
const System = @import("../portal/settings.zig").System;
const Bitmap = @import("../../render/Bitmap.zig");
const WallWake = @import("../wall_timer.zig").Wake;

const Window = @This();

gpa: std.mem.Allocator,
/// The frame shown last, ARGB8888 premultiplied, `width` pixels a row.
pixels: []u32 = &.{},
/// Size in pixels, and pixels per logical unit.
width: i32 = 0,
height: i32 = 0,
scale: f32 = 1,
/// Input and window events not handled yet (`nextEvent`).
events: event.Queue = .{},
/// Size of the last resize event queued.
reported_size: Event.Size = .{ .width = 0, .height = 0, .scale = 0 },
/// The cursor the UI asked for last.
cursor: Cursor = .default,
/// Whether the window is focused (as Wayland's `activated`); tests set it.
activated: bool = true,
/// Whether the window draws the title bar when asked (`setDecorations`),
/// as a compositor with xdg-decoration does (KDE): on, so an app's frames
/// are all its own. Off, as on GNOME, for zui's title bar.
offers_decorations: bool = true,
/// Who draws the title bar and borders: the window, as asked when a
/// Wayland window opens on a compositor that offers to; `setDecorations`
/// changes it.
decorations: WindowFrame.Decorations = .server,
/// Maximized, fullscreen, tiled: set it as a compositor's configure would.
state: WindowFrame.State = .{},
/// Where the last frame drew the window's maximize button
/// (`setMaximizeButton`, #228).
maximize_button: ?@import("../../render/DrawList.zig").Rect = null,
/// The size to come back to when not maximized, fullscreen or tiled, in
/// logical pixels: the last `resize` while floating, or `setSize`'s.
restore_width: i32 = 0,
restore_height: i32 = 0,
/// The size limits the app set (`setLimits`); `resize` keeps within
/// them unless maximized or fullscreen, as a compositor would.
limits: WindowFrame.Limits = .{},
/// Window controls supported: set it to hide some.
capabilities: WindowFrame.Capabilities = .{},
/// What the app asked of the window (`request`, `requests`).
request_buf: [16]WindowFrame.Request = undefined,
request_len: usize = 0,
/// The title set last (`title()`), cut at 256 bytes, and how many times
/// one was set.
title_buf: [256]u8 = undefined,
title_len: usize = 0,
titles_set: u32 = 0,
/// The activation token last given (`activationToken`).
token_buf: [256]u8 = undefined,
token_len: usize = 0,
/// #931: the X11 startup id last given beside it (`startupId`).
startup_buf: [256]u8 = undefined,
startup_len: usize = 0,
/// The app id set (`appId()`).
app_id_buf: [app_id.max_len]u8 = undefined,
app_id_len: ?usize = null,
/// Where the app said text is typed (`setTextInput`), and how often it
/// said so.
text_area: ?Event.Area = null,
text_areas_set: u32 = 0,
/// The clipboard's formats, set by `setClipboard` or
/// `setClipboardData`; null when empty.
clip: ?formats.Items = null,
/// The primary selection's text, set by `setPrimary`; null when empty.
prim: ?[]u8 = null,
/// Whether pastes wait (`holdPaste`), as another app's text being read
/// would: `readClipboard` and `readPrimary` give null until
/// `releasePaste`.
paste_held: bool = false,
/// New pixels since the last `present` (a resize): the next frame must
/// paint all of them, even if it draws the same as the last.
fresh: bool = false,
/// Milliseconds since `open`, and how far `wait` may take it.
clock: i64 = 0,
/// The wall clock (`Frame.now`) when `clock` is 0, in nanoseconds since
/// 1970-01-01 UTC; it moves with `clock`. 0 by default: the first of
/// January 1970, a day no test's calendar shows unless it asks.
wall_ns: i96 = 0,
/// The environment `Ui.run` reads the local zone from (`TZ`, `TZDIR`)
/// when the app hasn't (`Ui.loadLocalZone`); null by default: frames in
/// UTC, whatever the machine running the tests. Borrowed.
zone_env: ?*const std.process.Environ.Map = null,
/// What `exportHandle` gives: a test's stand-in for a Wayland window's
/// xdg-foreign handle.
export_handle: ?[]const u8 = null,
/// The window it is a dialog of (`setDialog`), and whether modal to it.
dialog_of: ?*Window = null,
modal: bool = false,
/// #1137: `setSplash` asked.
splash: bool = false,
/// The wall-clock timer (`setWallTimer`), in ns since 1970; null when
/// disarmed.
wall_timer: ?i96 = null,
/// The wall clock was set while the timer was armed (`setWall`): the
/// next `takeWallTimer` says so.
wall_set: bool = false,
/// The wall-clock timer can't be made, as a timerfd that fails:
/// `setWallTimer` arms nothing and says so.
wall_timer_fails: bool = false,
until: i64 = 0,
/// The time given ran out and `wait` closed the window: that close is
/// the end of the run, not one an app asked to confirm can refuse
/// (`Ui.confirm_close`). `advance` gives more time.
ended: bool = false,
/// The first window closed while others are open (`retire`): nothing
/// drawn, its events dropped; its clock and the others' callbacks go on.
retired: bool = false,
/// Times `raise` was called (#564): what a Wayland window would ask of
/// the compositor.
raises: u32 = 0,
/// #1040: launch tokens made (`launchToken`), waiting to be taken; set
/// `launch_refuse` to have none made.
launch_answers: launch.Answers = .{},
launch_made: u32 = 0,
launch_refuse: bool = false,
/// Other clients' windows as a compositor would list them (#810): null
/// when it lists none (GNOME); set by `setForeign`. The first window's.
foreign: ?[]const WindowFrame.ForeignWindow = null,
/// Whether listed windows can be focused (wlr's manager): false is
/// ext's list alone.
foreign_activatable: bool = true,
/// The desktop's settings (`setSystem`), as a Windows window has them.
system_settings: ?System = null,
/// Bumped by each `setSystem`.
system_changes: u32 = 0,
/// Times `watchForeign` was called, `setForeign` changed the list, and
/// the window last asked to be focused.
foreign_watched: u32 = 0,
foreign_changes: u32 = 0,
foreign_activated: ?WindowFrame.ForeignWindow.Id = null,
/// The outputs a compositor would list (#924): null where the system
/// can't say (X11); set by `setOutputs`. The first window's. Times
/// `watchOutputs` was called and the list changed.
outputs: ?[]const WindowFrame.Output = null,
outputs_watched: u32 = 0,
output_changes: u32 = 0,
/// Whether it makes layer surfaces (#807), as wlroots and KWin do; the
/// first window's.
layer_shell: bool = true,
/// What `openLayer` asked for, if this window is a layer surface: its
/// strings cut into `layer_namespace` and `layer_output`.
layer: ?WindowFrame.Layer = null,
layer_namespace: [WindowFrame.Layer.max_namespace]u8 = undefined,
layer_output: [WindowFrame.Layer.max_output]u8 = undefined,
/// The compositor ended it (`endLayer`): nothing drawn after.
gone: bool = false,
/// Session locks (#808), the first window's: offered; refused (as a
/// compositor's finished at once); outputs, a lock surface each; where
/// the lock is.
session_lock: bool = true,
lock_refuse: bool = false,
/// Answer a lock later (`answerLock`), as a compositor's locked event
/// coming in a turn of its own.
lock_later: bool = false,
lock_outputs: u8 = 1,
lock_state: WindowFrame.LockState = .none,
/// This window is a lock surface (`openLockSurface`).
lock_surface: bool = false,
/// Frame pacing: after a present, the next frame may be drawn this much
/// later (a 60 Hz display).
frame_ms: i64 = 16,
/// When the frame callback of the last present fires; null when none is
/// pending (`canDraw`).
frame_due: ?i64 = null,
/// Held key repeats: per second (0: none), and the wait before the first
/// (ms), as a compositor's repeat_info gives them.
repeat_rate: i32 = 25,
repeat_delay: i32 = 600,
/// The key held (`pressKey`), its text, and when it repeats next.
held: ?Event.Key = null,
held_text: Event.Text = .init(""),
next_repeat: i64 = 0,
/// Frames presented, and the areas the last one changed (`damaged`).
presented: u64 = 0,
damage_buf: [max_damage]Area = undefined,
damage_len: ?usize = null,

/// What the app would take from a drag (`acceptDrag`), and what was
/// dropped (`dropFrom`), oldest first, until the app takes it.
accepted_buf: [64]u8 = undefined,
accepted_len: ?usize = null,
drops: [event.max_drops]Dropped = undefined,
drops_len: usize = 0,

/// The app's drag out to other apps (`startDrag`), until a test ends it
/// as the other app would (`finishDrag`) or the app cancels it
/// (`cancelDrag`); and how many drags out the app cancelled.
outgoing: ?Outgoing = null,
drags_cancelled: u32 = 0,

/// The window this one was opened from (`openWindow`): its clock is
/// this one's, and its `wait` waits for both; null for the first.
parent: ?*Window = null,
/// The windows opened from this one and not closed yet.
others: std.ArrayList(*Window) = .empty,
/// Its first window closed before it: `close` frees it and nothing more.
orphaned: bool = false,

const Dropped = struct { kind: []const u8, data: []u8 };

/// A drag out, as the other app sees it: its formats (`items.find`), what
/// it may do, and its icon's size.
pub const Outgoing = struct { items: formats.Items, actions: Event.DragActions, icon: ?struct { width: i32, height: i32 } };

/// Most areas `damaged` keeps; past that, the window counts as all
/// damaged (as a compositor might).
pub const max_damage = 16;

/// Largest side in pixels, as on Wayland.
pub const max_pixels = 16383;

/// What the headless window's calls fail with.
pub const Error = error{OutOfMemory};

/// A buffer to draw the next frame into; the same fields as a Wayland
/// window's `Buffer`.
pub const Buffer = struct {
    pixels: []u32,
    width: i32,
    height: i32,
    scale: f32,
    stride: usize,
    /// Always 0: one buffer.
    buffer: u1 = 0,
};

/// Part of a buffer, in pixels.
pub const Area = struct { x: i32, y: i32, width: i32, height: i32 };

/// A window `width` × `height` pixels at `scale` (clamped to 1 ..
/// `max_pixels` and 1/4x .. 8x), with its first resize event queued as a
/// real window has after its first configure.
pub fn open(gpa: std.mem.Allocator, width: i32, height: i32, scale: f32) Error!Window {
    var w: Window = .{ .gpa = gpa };
    try w.resize(width, height, scale);
    return w;
}

/// A first window with no window of its own (#925), as a Wayland
/// window's `connect`: retired from the start, for layer and lock
/// surfaces alone; `width` × `height` pixels at `scale` the size a layer
/// side of 0 and lock surfaces take.
pub fn connect(gpa: std.mem.Allocator, width: i32, height: i32, scale: f32) Error!Window {
    var w = try open(gpa, width, height, scale);
    w.retire();
    return w;
}

/// Opens another window of the same app, `width` × `height` logical
/// pixels at this one's scale, titled `title`, with its first resize
/// queued; on the first window's clock. Close it with `close`, which
/// frees it (before or after the first window's).
pub fn openWindow(w: *Window, title_text: []const u8, width: i32, height: i32) Error!*Window {
    const first = w.root();
    const gpa = first.gpa;
    try first.others.ensureUnusedCapacity(gpa, 1);
    const o = try gpa.create(Window);
    errdefer gpa.destroy(o);
    o.* = .{ .gpa = gpa, .parent = first, .clock = first.clock, .frame_ms = first.frame_ms, .offers_decorations = first.offers_decorations };
    try o.resize(pixelSide(width, first.scale), pixelSide(height, first.scale), first.scale);
    try o.setTitle(title_text);
    o.titles_set = 0;
    first.others.appendAssumeCapacity(o);
    return o;
}

/// The window whose clock this one runs on: the first one opened.
fn root(w: *const Window) *Window {
    return w.parent orelse @constCast(w);
}

/// Frees the window's memory. A window opened from another
/// (`openWindow`) is freed too; the first window's closing leaves the
/// others to it (`orphaned`).
pub fn close(w: *Window) void {
    if (w.parent) |p| if (!w.orphaned) {
        for (p.others.items, 0..) |o, i| if (o == w) {
            _ = p.others.swapRemove(i);
            break;
        };
    };
    for (w.others.items) |o| o.orphaned = true;
    w.others.deinit(w.gpa);
    const own = w.parent != null;
    const gpa = w.gpa;
    w.gpa.free(w.pixels);
    if (w.clip) |c| c.deinit(w.gpa);
    if (w.prim) |c| w.gpa.free(c);
    for (w.drops[0..w.drops_len]) |d| w.gpa.free(d.data);
    if (w.outgoing) |o| o.items.deinit(w.gpa);
    w.* = undefined;
    if (own) gpa.destroy(w);
}

/// Changes the size or scale, as a user dragging the window edge would
/// (or, maximized or fullscreen, the compositor: the limits don't hold
/// then): new (cleared) pixels and a resize event.
pub fn resize(w: *Window, width: i32, height: i32, scale: f32) Error!void {
    // NaN fails both comparisons; then 1.
    const sc: f32 = if (scale >= 0.25) @min(scale, 8) else if (scale < 0.25) 0.25 else 1;
    // The limits are logical: as pixels at this scale.
    const l: WindowFrame.Limits = if (w.state.maximized or w.state.fullscreen) .{} else w.limits;
    const limits: WindowFrame.Limits = .{
        .min_width = limitSide(l.min_width, sc),
        .min_height = limitSide(l.min_height, sc),
        .max_width = limitSide(l.max_width, sc),
        .max_height = limitSide(l.max_height, sc),
    };
    const size = limits.clamp(width, height);
    const pw = std.math.clamp(size[0], 1, max_pixels);
    const ph = std.math.clamp(size[1], 1, max_pixels);
    const pixels = try w.gpa.alloc(u32, @as(usize, @intCast(pw)) * @as(usize, @intCast(ph)));
    @memset(pixels, 0);
    w.gpa.free(w.pixels);
    w.pixels = pixels;
    w.width = pw;
    w.height = ph;
    w.scale = sc;
    if (w.floating()) {
        w.restore_width = @intFromFloat(@round(@as(f32, @floatFromInt(pw)) / sc));
        w.restore_height = @intFromFloat(@round(@as(f32, @floatFromInt(ph)) / sc));
    }
    w.fresh = true;
    w.reported_size = .{ .width = pw, .height = ph, .scale = w.scale };
    w.events.push(.{ .resize = w.reported_size });
}

/// Queues `e` as if the user had done it.
pub fn inject(w: *Window, e: Event) void {
    if (w.retired) return;
    w.events.push(e);
}

/// Takes the oldest event that hasn't been handled yet.
pub fn nextEvent(w: *Window) ?Event {
    return w.events.pop();
}

/// Lets the clock run `ms` further (on top of what `wait` hasn't used).
pub fn advance(w: *Window, ms: i64) void {
    // Half the range: clock + any interval below can't saturate, and a
    // saturated clock would make the same moment due again and again.
    w.until = @min(w.until +| @max(0, ms), std.math.maxInt(i64) / 2);
    w.ended = false;
}

/// Presses `k` (and types `text`, if not empty) and holds it: after
/// `repeat_delay` it repeats `repeat_rate` times a second, with its text,
/// until `releaseKey`.
pub fn pressKey(w: *Window, k: Event.Key, text: []const u8) void {
    var down = k;
    down.pressed = true;
    down.repeat = false;
    w.held = down;
    w.held_text = .init(text);
    w.next_repeat = w.clock + std.math.clamp(w.repeat_delay, 0, 60_000);
    w.pressed();
}

/// Queues the held key (and its text) as pressed, `repeat` set from the
/// second time on.
fn pressed(w: *Window) void {
    const k = w.held orelse return;
    w.events.push(.{ .key = k });
    if (w.held_text.len > 0) w.events.push(.{ .text = w.held_text });
}

/// Releases the held key.
pub fn releaseKey(w: *Window) void {
    var up = w.held orelse return;
    up.pressed = false;
    up.repeat = false;
    w.events.push(.{ .key = up });
    w.held = null;
}

/// False while the last present's frame callback is pending.
pub fn canDraw(w: *const Window) bool {
    return w.frame_due == null and !w.gone;
}

/// Whether layer surfaces can be made (`layer_shell`).
pub fn canLayer(w: *const Window) bool {
    return w.root().layer_shell;
}

/// Opens a layer surface (#807) as a Wayland window's `openLayer` does:
/// a side of 0 the first window's; its options kept in `layer`.
pub fn openLayer(w: *Window, opts: WindowFrame.Layer) (Error || error{ Unsupported, InvalidLayer, Closed })!*Window {
    const first = w.root();
    if (!first.layer_shell) return error.Unsupported;
    try opts.check();
    const o = try w.openWindow(opts.title, if (opts.width > 0) opts.width else first.logicalSide(first.width), if (opts.height > 0) opts.height else first.logicalSide(first.height));
    var l = opts;
    l.title = "";
    l.namespace = o.layer_namespace[0..keep(&o.layer_namespace, opts.namespace)];
    l.output = if (opts.output) |out| o.layer_output[0..keep(&o.layer_output, out)] else null;
    o.layer = l;
    o.offers_decorations = true;
    // Focus is the compositor's to give, as on Wayland: none promised.
    o.activated = false;
    return o;
}

/// The compositor ends a layer surface (its output gone, as `closed`):
/// a close event, nothing drawn after.
pub fn endLayer(w: *Window) void {
    if (w.gone) return;
    w.gone = true;
    w.events.push(.close);
}

/// Whether the session can be locked (`session_lock`).
pub fn canLock(w: *const Window) bool {
    return w.root().session_lock;
}

pub fn lockState(w: *const Window) WindowFrame.LockState {
    return w.root().lock_state;
}

/// Locks at once, as a compositor answering `locked` straight away, or
/// not with `lock_refuse`.
pub fn lock(self: *Window) (Error || error{Unsupported})!void {
    const w = self.root();
    if (!w.session_lock) return error.Unsupported;
    if (w.lock_state != .none) return;
    w.lock_state = if (w.lock_refuse) .none else if (w.lock_later) .locking else .locked;
}

/// The compositor's locked, for a lock asked with `lock_later`.
pub fn answerLock(self: *Window) void {
    const w = self.root();
    if (w.lock_state == .locking) w.lock_state = .locked;
}

pub fn unlock(self: *Window) Error!void {
    self.root().finishLock();
}

/// The lock ends (`unlock`, or a compositor's finished): its surfaces
/// end.
pub fn finishLock(self: *Window) void {
    const w = self.root();
    w.lock_state = .none;
    for (w.others.items) |o| if (o.lock_surface) o.endLayer();
}

/// A lock surface for the next of `lock_outputs` without one, the first
/// window's size; null when each has one, or no lock.
pub fn openLockSurface(self: *Window) Error!?*Window {
    const w = self.root();
    if (w.lock_state == .none) return null;
    var n: usize = 0;
    for (w.others.items) |o| n += @intFromBool(o.lock_surface and !o.gone);
    if (n >= w.lock_outputs) return null;
    const o = try w.openWindow("", w.logicalSide(w.width), w.logicalSide(w.height));
    o.lock_surface = true;
    o.offers_decorations = true;
    o.activated = false;
    return o;
}

fn keep(buf: []u8, s: []const u8) usize {
    var n = @min(s.len, buf.len);
    while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(buf[0..n], s[0..n]);
    return n;
}

/// Closes the first window's own window while others stay open (#563):
/// it draws no more and hears nothing; `close` still ends it all, after.
pub fn retire(w: *Window) void {
    w.retired = true;
    w.frame_due = null;
    w.events = .{};
}

/// The buffer to draw into, holding the last frame.
pub fn frame(w: *Window) Error!Buffer {
    return .{ .pixels = w.pixels, .width = w.width, .height = w.height, .scale = w.scale, .stride = @intCast(w.width) };
}

/// Records the frame as shown, with the areas it changed (`damage`;
/// null: all of it).
pub fn present(w: *Window, f: Buffer, damage: ?[]const Area) Error!void {
    _ = f; // drawn in place: the frame's pixels are the window's
    w.askFrame();
    w.presented += 1;
    w.fresh = false;
    w.damage_len = null;
    if (damage) |d| if (d.len <= max_damage) {
        @memcpy(w.damage_buf[0..d.len], d);
        w.damage_len = d.len;
    };
}

/// The areas the last frame shown changed; null: all of it.
pub fn damaged(w: *const Window) ?[]const Area {
    return w.damage_buf[0 .. w.damage_len orelse return null];
}

/// Sets the window's title.
pub fn setTitle(w: *Window, t: []const u8) Error!void {
    w.title_len = @min(t.len, w.title_buf.len);
    @memcpy(w.title_buf[0..w.title_len], t[0..w.title_len]);
    w.titles_set += 1;
}

/// Keeps the app id; one that isn't a reverse DNS name is
/// `error.InvalidAppId`, as on Wayland (`app_id.valid`).
pub fn setAppId(w: *Window, id: []const u8) error{InvalidAppId}!void {
    if (!app_id.valid(id)) return error.InvalidAppId;
    @memcpy(w.app_id_buf[0..id.len], id);
    w.app_id_len = id.len;
}

/// Keeps `token`, as a Wayland window would pass it to the compositor
/// to come to the front (`activationToken`); cut at 256 bytes.
pub fn activate(w: *Window, token: []const u8) Error!void {
    w.token_len = @min(token.len, w.token_buf.len);
    @memcpy(w.token_buf[0..w.token_len], token[0..w.token_len]);
}

/// #931: another launch's activation: its token kept as `activate`
/// keeps it (a Wayland window's pick), its X11 startup id beside it
/// (`startupId`, what an X11 window would pick), cut at 256 bytes.
pub fn activateLaunch(w: *Window, token: []const u8, startup_id: []const u8) Error!void {
    if (token.len > 0) try w.activate(token);
    w.startup_len = @min(startup_id.len, w.startup_buf.len);
    @memcpy(w.startup_buf[0..w.startup_len], startup_id[0..w.startup_len]);
}

/// Keeps what a Wayland window would tell the compositor: a dialog of
/// `parent` (`dialog_of`), `modal` to it.
/// #1137: a splash screen, recorded.
pub fn setSplash(w: *Window) Error!void {
    w.splash = true;
}

pub fn setDialog(w: *Window, parent: ?*Window, modal: bool) Error!void {
    w.dialog_of = parent;
    w.modal = modal;
}

/// The handle other clients would know the window by (a Wayland
/// window's xdg-foreign export, `exportHandle`): `export_handle`, none by
/// default.
pub fn exportHandle(w: *Window) Error!?[]const u8 {
    return w.export_handle;
}

/// The wall clock now, in ns since 1970: `wall_ns` moved by `clock`.
/// Within `Instant`'s range, as `Ui.run` reads it. The first window's,
/// as are the rest of the wall clock and its timer.
pub fn wallNow(self: *const Window) i96 {
    const w = self.root();
    const max_ns: i96 = 100_000_000 * @as(i96, std.time.ns_per_day);
    return std.math.clamp(w.wall_ns +| @as(i96, w.clock) * std.time.ns_per_ms, -max_ns, max_ns);
}

/// Sets the wall clock to `ns` (since 1970) with no awake time passing,
/// as NTP stepping it or the user setting the time would: an armed
/// wall-clock timer says so (`takeWallTimer`), as a timerfd armed with
/// `TFD_TIMER_CANCEL_ON_SET` does, and `wait` returns at once.
pub fn setWall(self: *Window, ns: i96) void {
    const w = self.root();
    w.wall_ns = ns -| @as(i96, w.clock) * std.time.ns_per_ms;
    if (w.wall_timer != null) w.wall_set = true;
}

/// Arms the wall-clock timer for `at` (ns since 1970), or disarms it
/// (null), as a Wayland window's timerfd: `wait` wakes when the wall
/// clock reaches it. False when it can't be armed (`wall_timer_fails`).
pub fn setWallTimer(self: *Window, at: ?i96) bool {
    const w = self.root();
    if (w.wall_timer_fails) return at == null;
    w.wall_timer = at;
    // Disarmed: a clock set no longer heard, as a timerfd set to zero.
    if (at == null) w.wall_set = false;
    return true;
}

/// What the wall-clock timer says: the clock set while it was armed,
/// its time come, or nothing yet; disarmed by the first two.
pub fn takeWallTimer(self: *Window) WallWake {
    const w = self.root();
    const at = w.wall_timer orelse return .none;
    if (w.wall_set) {
        w.wall_set = false;
        w.wall_timer = null;
        return .clock_changed;
    }
    if (w.wallNow() < at) return .none;
    w.wall_timer = null;
    return .due;
}

/// The environment the local zone and the locale are read from
/// (`Ui.run`): `zone_env`.
pub fn zoneEnv(w: *const Window) ?*const std.process.Environ.Map {
    return w.zone_env;
}

/// Sets the desktop's settings the window reports, as a Windows window
/// reads them (#1059): a change `Ui.run` follows.
pub fn setSystem(w: *Window, s: ?System) void {
    w.system_settings = s;
    w.system_changes +%= 1;
}

/// The desktop's settings `setSystem` gave; null: none (as on Wayland and
/// X11, where the Settings portal says).
pub fn systemSettings(w: *Window) ?System {
    return w.system_settings;
}

/// Sets the windows a compositor lists (borrowed), or none (null): a
/// change a frame shows.
pub fn setForeign(w: *Window, list: ?[]const WindowFrame.ForeignWindow) void {
    const first = w.root();
    first.foreign = list;
    first.foreign_changes +%= 1;
}

/// As a Wayland window's: whether there is a list, whether its windows
/// can be focused.
pub fn canListForeign(w: *const Window) bool {
    return w.root().foreign != null;
}

pub fn canActivateForeign(w: *const Window) bool {
    const first = w.root();
    return first.foreign != null and first.foreign_activatable;
}

/// Counts the watch (`foreign_watched`), as a Wayland window binds the
/// list; the list then comes, as a compositor sends it (a change).
pub fn watchForeign(w: *Window) Error!void {
    const first = w.root();
    first.foreign_watched += 1;
    if (first.foreign != null) first.foreign_changes +%= 1;
}

/// The windows listed, copied into `arena`; none when unwatched.
pub fn foreignWindows(w: *const Window, arena: std.mem.Allocator) error{OutOfMemory}![]const WindowFrame.ForeignWindow {
    const first = w.root();
    if (first.foreign_watched == 0) return &.{};
    return arena.dupe(WindowFrame.ForeignWindow, first.foreign orelse &.{});
}

pub fn foreignChanges(w: *const Window) u32 {
    return w.root().foreign_changes;
}

/// Sets the outputs a compositor lists (borrowed), or none (null): a
/// change a frame shows, as an output added or removed.
pub fn setOutputs(w: *Window, list: ?[]const WindowFrame.Output) void {
    const first = w.root();
    first.outputs = list;
    first.output_changes +%= 1;
}

/// As a Wayland window's: whether outputs are listed at all.
pub fn canListOutputs(w: *const Window) bool {
    return w.root().outputs != null;
}

/// Counts the watch (`outputs_watched`), as a Wayland window binds the
/// outputs; they then come (a change).
pub fn watchOutputs(w: *Window) Error!void {
    const first = w.root();
    first.outputs_watched += 1;
    if (first.outputs != null) first.output_changes +%= 1;
}

/// The outputs listed, copied into `arena`; none when unwatched.
pub fn outputList(w: *const Window, arena: std.mem.Allocator) error{OutOfMemory}![]const WindowFrame.Output {
    const first = w.root();
    if (first.outputs_watched == 0) return &.{};
    return arena.dupe(WindowFrame.Output, first.outputs orelse &.{});
}

pub fn outputChanges(w: *const Window) u32 {
    return w.root().output_changes;
}

/// Records the window asked to be focused (`foreign_activated`): false
/// when it can't be (`canActivateForeign`, or `id` not listed).
pub fn activateForeign(w: *Window, id: WindowFrame.ForeignWindow.Id) Error!bool {
    const first = w.root();
    if (!w.canActivateForeign()) return false;
    for (first.foreign.?) |x| if (x.id == id) {
        first.foreign_activated = id;
        return true;
    };
    return false;
}

/// Records a raise (`raises`), as a Wayland window would ask the
/// compositor to bring it to the front.
pub fn raise(w: *Window) Error!void {
    w.raises += 1;
}

/// #1040: a launch token for another process, answered at once as
/// "headless-token-<n>" (or none with `launch_refuse`).
pub fn launchToken(w: *Window, req: u32) Error!bool {
    if (w.launch_refuse) return false;
    w.launch_made += 1;
    var buf: [32]u8 = undefined;
    const t = std.fmt.bufPrint(&buf, "headless-token-{d}", .{w.launch_made}) catch unreachable;
    return w.launch_answers.push(.{ .request = req, .token = launch.Token.of(req, .xdg_activation, t) });
}

/// The oldest launch token made, null for none.
pub fn takeLaunchToken(w: *Window) ?launch.Answer {
    return w.launch_answers.pop();
}

/// #931: the startup id last given to `activateLaunch`, if any.
pub fn startupId(w: *const Window) ?[]const u8 {
    return if (w.startup_len == 0) null else w.startup_buf[0..w.startup_len];
}

/// The token last given to `activate`, if any.
pub fn activationToken(w: *const Window) ?[]const u8 {
    return if (w.token_len == 0) null else w.token_buf[0..w.token_len];
}

/// The app id set, if any.
pub fn appId(w: *const Window) ?[]const u8 {
    return w.app_id_buf[0 .. w.app_id_len orelse return null];
}

/// The window draws the title bar if it offers to (`offers_decorations`)
/// and is asked to; otherwise the app does.
pub fn setDecorations(w: *Window, d: WindowFrame.Decorations) Error!void {
    w.decorations = if (d == .server and w.offers_decorations) .server else .client;
}

/// Records `r` (the last 16 are kept). Maximize, fullscreen and their
/// undoing change `state` at once (back to floating, the window takes its
/// restore size, as from a configure of 0 by 0), close queues a `close`
/// event; the rest only record.
pub fn request(w: *Window, r: WindowFrame.Request) Error!void {
    if (w.request_len == w.request_buf.len) {
        std.mem.copyForwards(WindowFrame.Request, w.request_buf[0 .. w.request_len - 1], w.request_buf[1..]);
        w.request_len -= 1;
    }
    w.request_buf[w.request_len] = r;
    w.request_len += 1;
    switch (r) {
        .maximize => w.state.maximized = true,
        .unmaximize => w.state.maximized = false,
        .fullscreen => w.state.fullscreen = true,
        .unfullscreen => w.state.fullscreen = false,
        .close => w.events.push(.close),
        else => {},
    }
    if ((r == .unmaximize or r == .unfullscreen) and w.floating() and
        (w.width != pixelSide(w.restore_width, w.scale) or w.height != pixelSide(w.restore_height, w.scale)))
        try w.toRestoreSize();
}

/// Keeps the limits (made valid, `Limits.sane`).
pub fn setLimits(w: *Window, limits: WindowFrame.Limits) Error!void {
    w.limits = limits.sane();
}

/// The app's size (logical pixels), as a compositor that leaves the size
/// to the app takes it: the window resizes to it, within the limits,
/// unless maximized, fullscreen or tiled; then it is the size to come
/// back to.
pub fn setSize(w: *Window, width: i32, height: i32) Error!void {
    w.restore_width = std.math.clamp(width, 1, max_pixels);
    w.restore_height = std.math.clamp(height, 1, max_pixels);
    if (w.floating()) try w.toRestoreSize();
}

fn floating(w: *const Window) bool {
    return !w.state.maximized and !w.state.fullscreen and !w.state.tiled.any();
}

/// Resizes to the restore size at the current scale, within the limits.
fn toRestoreSize(w: *Window) Error!void {
    const saved = .{ w.restore_width, w.restore_height };
    try w.resize(pixelSide(w.restore_width, w.scale), pixelSide(w.restore_height, w.scale), w.scale);
    // Not the size rounded through pixels and the limits: the app's.
    w.restore_width, w.restore_height = saved;
}

/// A side in pixels as logical px, at this window's scale.
fn logicalSide(w: *const Window, pixels: i32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(pixels)) / w.scale));
}

fn pixelSide(logical: i32, scale: f32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(logical)) * scale));
}

/// A logical limit as pixels: 0 stays "none", any other at least 1.
fn limitSide(logical: i32, scale: f32) i32 {
    return if (logical == 0) 0 else @max(1, pixelSide(logical, scale));
}

/// The requests made, oldest first.
pub fn requests(w: *const Window) []const WindowFrame.Request {
    return w.request_buf[0..w.request_len];
}

/// The title set last.
pub fn title(w: *const Window) []const u8 {
    return w.title_buf[0..w.title_len];
}

/// Keeps where the frame drew the window's maximize button, as a
/// Windows window takes it (#228).
pub fn setMaximizeButton(w: *Window, r: ?@import("../../render/DrawList.zig").Rect) void {
    w.maximize_button = r;
}

/// Records where text is typed; input method events are injected.
pub fn setTextInput(w: *Window, area: ?Event.Area) Error!void {
    w.text_area = area;
    w.text_areas_set += 1;
}

/// Puts `text` on the clipboard (kept in memory).
pub fn setClipboard(w: *Window, text: []const u8) Error!bool {
    return w.setClipboardData(&.{.{ .mime = formats.text, .data = text }}) catch |err| switch (err) {
        error.InvalidFormat => unreachable, // formats.text is valid
        else => |e| e,
    };
}

/// The clipboard's text, in a new allocation; null when empty or it has
/// none. While pastes are held, null.
pub fn readClipboard(w: *Window, gpa: std.mem.Allocator) Error!?[]u8 {
    return if (try w.readClipboardData(gpa, &.{formats.text})) |d| d.data else null;
}

/// Puts the same thing on the clipboard in several formats (kept in
/// memory), as the Wayland window's `setClipboardData`; invalid items
/// leave it as it was.
pub fn setClipboardData(w: *Window, items: []const formats.Item) (Error || formats.Error)!bool {
    const owned = try formats.Items.init(w.gpa, items);
    if (w.clip) |c| c.deinit(w.gpa);
    w.clip = owned;
    return true; // the only clipboard there is
}

/// The clipboard's data in the first of `wanted` (best first) it has, in
/// a new allocation; null when it has none of them. While pastes are
/// held, null.
pub fn readClipboardData(w: *Window, gpa: std.mem.Allocator, wanted: []const []const u8) Error!?formats.Data {
    if (w.paste_held) return null;
    const got = (w.clip orelse return null).pick(wanted) orelse return null;
    return .{ .mime = got.mime, .data = try gpa.dupe(u8, got.data) };
}

/// Makes `text` the primary selection (kept in memory).
pub fn setPrimary(w: *Window, text: []const u8) Error!bool {
    const owned = try w.gpa.dupe(u8, text);
    if (w.prim) |c| w.gpa.free(c);
    w.prim = owned;
    return true;
}

/// The primary selection's text, in a new allocation; null when empty.
/// While pastes are held, null.
pub fn readPrimary(w: *Window, gpa: std.mem.Allocator) Error!?[]u8 {
    if (w.paste_held) return null;
    return if (w.prim) |c| try gpa.dupe(u8, c) else null;
}

/// Makes pastes wait, as reading another app's text does on Wayland.
pub fn holdPaste(w: *Window) void {
    w.paste_held = true;
}

/// Lets pastes through and says so with a `paste` event, as a read of
/// another app's text finishing does.
pub fn releasePaste(w: *Window) void {
    w.paste_held = false;
    w.inject(.paste);
}

/// Records what the app would take from a drag from another app, as
/// the Wayland window tells the other app.
pub fn acceptDrag(w: *Window, kind: ?[]const u8) Error!void {
    const k = kind orelse {
        w.accepted_len = null;
        return;
    };
    const n = @min(k.len, w.accepted_buf.len);
    @memcpy(w.accepted_buf[0..n], k[0..n]);
    w.accepted_len = n;
}

/// The kind the app last said it would take from a drag (`acceptDrag`).
pub fn acceptedDrag(w: *const Window) ?[]const u8 {
    return w.accepted_buf[0 .. w.accepted_len orelse return null];
}

/// Drops `data` from another app at (`x`, `y`) pixels, read as the
/// kind the app last said it would take (`acceptDrag`), as on Wayland:
/// kept for `dropData`, and a `drop` event.
pub fn dropFrom(w: *Window, data: []const u8, x: f32, y: f32) Error!void {
    const copy = try w.gpa.dupe(u8, data);
    if (w.drops_len == w.drops.len) w.takeDrop(); // ponytail: the oldest goes
    w.drops[w.drops_len] = .{ .kind = event.dropKind(w.acceptedDrag() orelse ""), .data = copy };
    w.drops_len += 1;
    w.inject(.{ .drop = .{ .x = x, .y = y } });
}

/// Hands a drag to other apps, as Wayland's `start_drag`: kept
/// (`outgoing`) until a test ends it (`finishDrag`); true. A drag out
/// still going is cancelled first.
pub fn startDrag(w: *Window, items: []const formats.Item, actions: Event.DragActions, icon: ?Bitmap) (Error || formats.Error)!bool {
    const owned = try formats.Items.init(w.gpa, items);
    w.cancelDrag();
    w.outgoing = .{ .items = owned, .actions = actions, .icon = if (icon) |b| .{ .width = b.width, .height = b.height } else null };
    return true;
}

/// Cancels the drag out (Escape), with no `drag_end`: the app ended it.
pub fn cancelDrag(w: *Window) void {
    const o = w.outgoing orelse return;
    o.items.deinit(w.gpa);
    w.outgoing = null;
    w.drags_cancelled += 1;
}

/// Ends the drag out as the app it was dropped on (or the compositor)
/// would: copied, moved, or refused (`cancelled`); a `drag_end` event.
pub fn finishDrag(w: *Window, outcome: Event.DragEnd) void {
    const o = w.outgoing orelse return;
    o.items.deinit(w.gpa);
    w.outgoing = null;
    w.inject(.{ .drag_end = outcome });
}

/// The oldest drop the app hasn't taken (`takeDrop`).
pub fn dropData(w: *const Window) ?event.Dropped {
    if (w.drops_len == 0) return null;
    return .{ .kind = w.drops[0].kind, .data = w.drops[0].data };
}

/// Forgets the oldest drop: the app has it.
pub fn takeDrop(w: *Window) void {
    if (w.drops_len == 0) return;
    w.gpa.free(w.drops[0].data);
    std.mem.copyForwards(Dropped, w.drops[0 .. w.drops_len - 1], w.drops[1..w.drops_len]);
    w.drops_len -= 1;
}

/// The clipboard's text, as a test sees it.
pub fn clipboard(w: *const Window) ?[]const u8 {
    return w.clipboardAs(formats.text);
}

/// The clipboard's data in `mime` (plain text by any of its names), as
/// a test sees it; null when it has none.
pub fn clipboardAs(w: *const Window, mime: []const u8) ?[]const u8 {
    return (w.clip orelse return null).find(mime);
}

/// The primary selection's text, as a test sees it.
pub fn primarySelection(w: *const Window) ?[]const u8 {
    return w.prim;
}

/// Sets the cursor shape (recorded: `cursor`).
pub fn setCursor(w: *Window, c: Cursor) Error!void {
    w.cursor = c;
}

/// After a resize, until a frame is presented: the pixels were cleared,
/// so the next frame repaints all of them even if it draws the same.
pub fn needsCommit(w: *const Window) bool {
    return w.fresh;
}

/// Waits for the next frame without showing anything new.
pub fn requestFrame(w: *Window) Error!void {
    if (w.retired) return;
    w.askFrame();
}

fn askFrame(w: *Window) void {
    // At least 1 ms: a callback due now would let `wait` fire forever
    // without the clock moving.
    if (w.frame_due == null) w.frame_due = w.clock + std.math.clamp(w.frame_ms, 1, 1000);
}

/// Moves the clock to the next thing due within the time given
/// (`advance`), at most `timeout_ms` on, and makes it happen: a key
/// repeat, a frame callback. With nothing due in time, the clock moves to
/// the end of what was given and the window closes: no more input will
/// come. Returns true when an event or a frame callback arrived.
// ponytail: the time between two runs is idle, so a pending frame
// callback fires when the budget ends (a real compositor fires it while
// the app sleeps).
pub fn wait(self: *Window, timeout_ms: ?i32) Error!bool {
    const w = self.root(); // its clock, and every window's callbacks
    if (w.events.len > 0 or w.wall_set) return true;
    for (w.others.items) |o| if (o.events.len > 0) return true;
    const limit = if (timeout_ms) |t| @min(w.until, w.clock +| @max(0, t)) else w.until;
    var due: ?i64 = w.frame_due;
    for (w.others.items) |o| if (o.frame_due) |f| {
        due = if (due) |d| @min(d, f) else f;
    };
    if (w.held != null and w.repeat_rate > 0) {
        due = if (due) |d| @min(d, w.next_repeat) else w.next_repeat;
    }
    // The wall-clock timer: when the wall reaches it, to the next ms.
    if (w.wall_timer) |at| {
        const left = @max(0, at -| w.wallNow());
        const ms: i64 = @intCast(@min(@divFloor(left, std.time.ns_per_ms) + @intFromBool(@mod(left, std.time.ns_per_ms) != 0), std.math.maxInt(i64) / 2));
        due = if (due) |d| @min(d, w.clock +| ms) else w.clock +| ms;
    }
    // ponytail: key repeat (`pressKey`) on the first window only; inject
    // repeats into the others.
    defer for (w.others.items) |o| {
        o.clock = w.clock;
    };
    if (due) |d| if (d <= limit) {
        w.clock = @max(w.clock, d);
        if (w.frame_due) |f| if (f <= w.clock) {
            w.frame_due = null;
        };
        for (w.others.items) |o| if (o.frame_due) |f| if (f <= w.clock) {
            o.frame_due = null;
        };
        if (w.held != null and w.repeat_rate > 0 and w.next_repeat <= w.clock) {
            w.held.?.repeat = true;
            w.pressed();
            // One repeat however late, as on Wayland.
            w.next_repeat = w.clock + @max(1, @divTrunc(1000, w.repeat_rate));
        }
        return true;
    };
    w.clock = @max(w.clock, limit);
    if (timeout_ms != null and limit < w.until) return false; // timed out
    w.frame_due = null;
    for (w.others.items) |o| o.frame_due = null;
    w.ended = true;
    if (!w.retired) w.events.push(.close);
    return true;
}

/// The last frame shown, to read pixels or save as a PNG.
pub fn bitmap(w: *const Window) Bitmap {
    return .{ .pixels = w.pixels, .width = w.width, .height = w.height, .stride = @intCast(w.width) };
}

const testing = std.testing;

test "a headless window starts with a resize, draws into memory it keeps" {
    var w: Window = try .open(testing.allocator, 40, 30, 1.5);
    defer w.close();
    try testing.expectEqual(Event{ .resize = .{ .width = 40, .height = 30, .scale = 1.5 } }, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    const f = try w.frame();
    try testing.expectEqual(40, f.width);
    try testing.expectEqual(30, f.height);
    try testing.expectEqual(1.5, f.scale);
    try testing.expectEqual(40, f.stride);
    f.pixels[41] = 0xff112233;
    try w.present(f, &.{ .{ .x = 1, .y = 1, .width = 1, .height = 1 }, .{ .x = 9, .y = 9, .width = 2, .height = 2 } });
    try testing.expectEqual(1, w.presented);
    try testing.expectEqualSlices(Area, &.{ .{ .x = 1, .y = 1, .width = 1, .height = 1 }, .{ .x = 9, .y = 9, .width = 2, .height = 2 } }, w.damaged().?);
    try testing.expectEqual(0xff112233, w.bitmap().get(1, 1));
    try testing.expectEqual(0xff112233, (try w.frame()).pixels[41]); // kept
}

test "resizing clears the pixels and says so; sizes are clamped" {
    var w: Window = try .open(testing.allocator, 0, 99999, 100);
    defer w.close();
    try testing.expectEqual(Event{ .resize = .{ .width = 1, .height = max_pixels, .scale = 8 } }, w.nextEvent().?);
    try w.resize(3, 2, 1);
    try testing.expectEqual(Event{ .resize = .{ .width = 3, .height = 2, .scale = 1 } }, w.nextEvent().?);
    const f = try w.frame();
    try testing.expectEqual(6, f.pixels.len);
    for (f.pixels) |p| try testing.expectEqual(0, p);
    try w.resize(3, 2, std.math.nan(f32)); // NaN scale: 1
    try testing.expectEqual(1, w.reported_size.scale);
}

test "#807/#808: a stretched layer surface and a lock surface are the first window's size at its scale, not twice it" {
    var w: Window = try .open(testing.allocator, 400, 300, 2);
    defer w.close();
    try testing.expectEqual(400, w.width);
    const l = try w.openLayer(.{ .anchor = .{ .left = true, .right = true, .top = true, .bottom = true } });
    defer l.close();
    try testing.expectEqual(400, l.width);
    try testing.expectEqual(300, l.height);
    try w.lock();
    const k = (try w.openLockSurface()).?;
    defer k.close();
    try testing.expectEqual(400, k.width);
    try testing.expectEqual(300, k.height);
}

test "a window opened from another: its own size, title and events, on the first one's clock" {
    var w: Window = try .open(testing.allocator, 8, 4, 2);
    defer w.close();
    _ = w.nextEvent();
    w.advance(100);
    _ = try w.wait(10);
    const o = try w.openWindow("Settings", 3, 2);
    defer o.close();
    try testing.expectEqual(Event{ .resize = .{ .width = 6, .height = 4, .scale = 2 } }, o.nextEvent().?);
    try testing.expectEqualStrings("Settings", o.title());
    try testing.expectEqual(10, o.clock);
    o.inject(.pointer_leave);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expectEqual(Event.pointer_leave, o.nextEvent().?);
}

test "the first window's wait fires every window's frame callback, and wakes for any one's events" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    _ = w.nextEvent();
    const o = try w.openWindow("", 4, 4);
    defer o.close();
    _ = o.nextEvent();
    w.advance(100);
    try o.present(try o.frame(), null);
    try testing.expect(!o.canDraw());
    try testing.expect(try w.wait(null)); // o's callback, at 16
    try testing.expect(o.canDraw());
    try testing.expectEqual(16, w.clock);
    try testing.expectEqual(16, o.clock);
    o.inject(.pointer_leave);
    try testing.expect(try o.wait(null)); // a window's wait is the first one's
    try testing.expectEqual(16, w.clock);
    _ = o.nextEvent();
    _ = try w.wait(null); // time runs out: the first window closes, alone
    try testing.expectEqual(Event.close, w.nextEvent().?);
    try testing.expectEqual(null, o.nextEvent());
    try testing.expectEqual(100, o.clock);
}

test "#563: the first window retired: no more frames of its own, its events dropped, the others' clock and callbacks go on" {
    var w: Window = try .open(testing.allocator, 8, 4, 1);
    const o = try w.openWindow("second", 4, 4);
    w.retire();
    try testing.expect(w.retired);
    try w.requestFrame();
    try testing.expect(w.canDraw()); // asks nothing: no callback to wait for
    w.inject(.pointer_leave);
    try testing.expectEqual(null, w.nextEvent());
    while (o.nextEvent()) |_| {} // its first resize
    try o.requestFrame();
    try testing.expect(!o.canDraw());
    w.advance(100);
    try testing.expect(try w.wait(null));
    try testing.expect(o.canDraw());
    o.close();
    w.close();
}

test "windows close in any order: the first one's closing leaves the others to free themselves" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    const a = try w.openWindow("a", 2, 2);
    const b = try w.openWindow("b", 2, 2);
    a.close();
    try testing.expectEqual(1, w.others.items.len);
    w.close();
    b.close(); // after the first: frees itself, nothing more
}

test "opening a window out of memory leaves nothing behind" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    w.gpa = failing.allocator();
    var i: usize = 0;
    while (true) : (i += 1) {
        failing = .init(testing.allocator, .{ .fail_index = i });
        w.gpa = failing.allocator();
        const o = w.openWindow("x", 2, 2) catch continue;
        o.close();
        break;
    }
    w.gpa = testing.allocator;
    try testing.expect(i > 0);
    try testing.expectEqual(0, w.others.items.len);
}

test "waiting with no input left closes the window" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    _ = w.nextEvent();
    try testing.expect(try w.wait(null));
    try testing.expectEqual(Event.close, w.nextEvent().?);
}

test "time passes only when given: a held key repeats after the delay, at the rate" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    _ = w.nextEvent();
    w.repeat_rate = 25; // every 40 ms
    w.repeat_delay = 600;
    const a: Event.Key = .{ .sym = .unknown, .code = 30, .pressed = true };
    w.pressKey(a, "a");
    try testing.expectEqual(Event{ .key = a }, w.nextEvent().?);
    try testing.expectEqualStrings("a", w.nextEvent().?.text.slice());
    try testing.expect(try w.wait(null)); // no time given: closes at once
    try testing.expectEqual(Event.close, w.nextEvent().?);
    try testing.expectEqual(0, w.clock);

    w.advance(700);
    var repeats: usize = 0;
    while (true) {
        _ = try w.wait(null);
        const e = w.nextEvent().?;
        if (e == .close) break;
        if (e == .key) {
            try testing.expect(e.key.repeat and e.key.pressed);
            repeats += 1;
        }
    }
    try testing.expectEqual(3, repeats); // at 600, 640 and 680
    try testing.expectEqual(700, w.clock);

    w.releaseKey();
    try testing.expectEqual(Event{ .key = .{ .code = 30, .pressed = false } }, w.nextEvent().?);
    w.advance(1000);
    _ = try w.wait(null);
    try testing.expectEqual(Event.close, w.nextEvent().?); // released: no more repeats
}

test "a present makes the next frame wait for its callback, frame_ms later" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    _ = w.nextEvent();
    try w.present(try w.frame(), null);
    try testing.expect(!w.canDraw());
    w.advance(20);
    try testing.expect(try w.wait(null));
    try testing.expect(w.canDraw());
    try testing.expectEqual(16, w.clock);
    try testing.expectEqual(null, w.nextEvent()); // a callback isn't an event
    try w.requestFrame();
    try testing.expect(!w.canDraw());
    _ = try w.wait(null); // due at 32, past the budget: close at 20
    try testing.expectEqual(Event.close, w.nextEvent().?);
    try testing.expectEqual(20, w.clock);
    try testing.expect(w.canDraw()); // idle time: the callback came while paused
}

test "odd settings can't stop the clock: zero frame time, endless budgets" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    _ = w.nextEvent();
    w.frame_ms = 0;
    w.advance(std.math.maxInt(i64));
    w.advance(std.math.maxInt(i64));
    try w.present(try w.frame(), null);
    _ = try w.wait(null);
    try testing.expect(w.clock > 0); // the callback came later, not now
    w.repeat_rate = std.math.maxInt(i32);
    w.repeat_delay = -5;
    w.pressKey(.{ .code = 1, .pressed = true }, "");
    _ = w.nextEvent();
    const before = w.clock;
    for (0..2) |_| { // as Ui.run does: wait, then take what arrived
        _ = try w.wait(null);
        while (w.nextEvent()) |_| {}
    }
    try testing.expect(w.clock > before);
}

test "decorations: the app's, unless the window offers to draw them and is asked" {
    var w = try Window.open(testing.allocator, 10, 10, 1);
    defer w.close();
    try testing.expectEqual(.server, w.decorations); // asked for at open
    w.offers_decorations = false;
    try w.setDecorations(.server);
    try testing.expectEqual(.client, w.decorations); // like GNOME: nothing offered
    w.offers_decorations = true;
    try w.setDecorations(.server);
    try testing.expectEqual(.server, w.decorations);
    try w.setDecorations(.client);
    try testing.expectEqual(.client, w.decorations);
}

test "the app id is kept; one that isn't a reverse DNS name is refused" {
    var w = try Window.open(testing.allocator, 10, 10, 1);
    defer w.close();
    try testing.expectEqual(null, w.appId());
    try w.setAppId("io.github.forinda.swala");
    try testing.expectEqualStrings("io.github.forinda.swala", w.appId().?);
    try testing.expectError(error.InvalidAppId, w.setAppId("swala"));
    try testing.expectEqualStrings("io.github.forinda.swala", w.appId().?);
}

test "fullscreen acts at once; limits are kept and resizes stay within them" {
    var w = try Window.open(testing.allocator, 100, 100, 2);
    defer w.close();
    try w.request(.fullscreen);
    try testing.expect(w.state.fullscreen);
    try w.request(.unfullscreen);
    try testing.expect(!w.state.fullscreen);
    try testing.expectEqualSlices(WindowFrame.Request, &.{ .fullscreen, .unfullscreen }, w.requests());
    try w.setLimits(.{ .min_width = 200, .max_width = 100, .max_height = 300 });
    try testing.expectEqual(WindowFrame.Limits{ .min_width = 200, .max_width = 200, .max_height = 300 }, w.limits);
    try w.resize(50, 1000, 2); // pixels at 2x: the limits are logical
    try testing.expectEqual(400, w.width);
    try testing.expectEqual(600, w.height);
}

test "setSize resizes a floating window; the restore size outlasts maximizing" {
    var w = try Window.open(testing.allocator, 100, 80, 2);
    defer w.close();
    try testing.expectEqual(50, w.restore_width); // logical
    try w.setSize(300, 200);
    try testing.expectEqual(600, w.width);
    try testing.expectEqual(400, w.height);
    try w.request(.maximize);
    try w.resize(2000, 1000, 2); // the compositor's maximized size
    try testing.expectEqual(300, w.restore_width);
    try w.setSize(320, 240); // maximized: only the size to come back to
    try testing.expectEqual(2000, w.width);
    try testing.expectEqual(320, w.restore_width);
    try testing.expectEqual(240, w.restore_height);
}

test "maximized and fullscreen keep the compositor's size, past the app's limits" {
    var w = try Window.open(testing.allocator, 400, 300, 1);
    defer w.close();
    try w.setLimits(.{ .max_width = 600 });
    try w.request(.fullscreen);
    try w.resize(1920, 1080, 1);
    try testing.expectEqual(1920, w.width);
    try w.request(.unfullscreen);
    try w.request(.maximize);
    try w.resize(1920, 1080, 1);
    try testing.expectEqual(1920, w.width);
}

test "a small logical maximum stays a maximum at a small scale" {
    var w = try Window.open(testing.allocator, 20, 20, 1);
    defer w.close();
    try w.setLimits(.{ .max_width = 1, .max_height = 1 });
    try w.resize(20, 20, 0.25);
    try testing.expectEqual(1, w.width);
    try testing.expectEqual(1, w.height);
}

test "a tiled window keeps its restore size; setSize only stores one" {
    var w = try Window.open(testing.allocator, 640, 480, 1);
    defer w.close();
    w.state.tiled.left = true;
    try w.resize(960, 1080, 1);
    try testing.expectEqual(640, w.restore_width);
    try testing.expectEqual(480, w.restore_height);
    try w.setSize(800, 600);
    try testing.expectEqual(960, w.width);
    try testing.expectEqual(800, w.restore_width);
}

test "leaving fullscreen or maximized goes back to the restore size" {
    var w = try Window.open(testing.allocator, 400, 300, 2);
    defer w.close();
    try w.request(.fullscreen);
    try w.resize(3840, 2160, 2);
    try w.setSize(800, 600);
    while (w.nextEvent()) |_| {}
    try w.request(.unfullscreen);
    try testing.expectEqual(1600, w.width);
    try testing.expectEqual(1200, w.height);
    try testing.expectEqual(800, w.restore_width);
    try testing.expectEqual(Event.Size{ .width = 1600, .height = 1200, .scale = 2 }, w.nextEvent().?.resize);
    // Still maximized: the size waits.
    try w.request(.maximize);
    try w.request(.fullscreen);
    try w.resize(3840, 2160, 2);
    try w.request(.unfullscreen);
    try testing.expectEqual(3840, w.width);
    try w.request(.unmaximize);
    try testing.expectEqual(1600, w.width);
}

test "requests are recorded; maximize and close act at once" {
    var w = try Window.open(testing.allocator, 10, 10, 1);
    defer w.close();
    _ = w.nextEvent(); // the first resize
    try w.request(.move);
    try w.request(.maximize);
    try testing.expect(w.state.maximized);
    try w.request(.unmaximize);
    try testing.expect(!w.state.maximized);
    try w.request(.close);
    try testing.expectEqualSlices(WindowFrame.Request, &.{ .move, .maximize, .unmaximize, .close }, w.requests());
    try testing.expectEqual(.close, std.meta.activeTag(w.nextEvent().?));
}

test "the clipboard keeps every format of a copy and gives the best a paste asks for" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    try testing.expect(try w.setClipboardData(&.{
        .{ .mime = formats.html, .data = "<i>x</i>" },
        .{ .mime = "text/plain", .data = "x" },
    }));
    try testing.expectEqualStrings("<i>x</i>", w.clipboardAs("text/html").?);
    try testing.expectEqualStrings("x", w.clipboard().?);
    const got = (try w.readClipboardData(testing.allocator, &.{ formats.png, formats.html })).?;
    defer testing.allocator.free(got.data);
    try testing.expectEqualStrings(formats.html, got.mime);
    try testing.expectEqualStrings("<i>x</i>", got.data);
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, &.{formats.png}));
    // Held, as another app's data being read: nothing until released.
    w.holdPaste();
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, &.{formats.html}));
    w.releasePaste();
    const text = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("x", text);
    // A bad copy leaves the clipboard as it was.
    try testing.expectError(error.InvalidFormat, w.setClipboardData(&.{}));
    try testing.expectEqualStrings("x", w.clipboard().?);
}

test "#594: the wall set while the timer is armed says so once; disarmed first, nothing, and wait moves on" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    _ = w.nextEvent(); // the first resize
    w.advance(1000);
    _ = w.setWallTimer(10 * std.time.ns_per_s);
    w.setWall(5 * std.time.ns_per_s);
    try testing.expect(try w.wait(0));
    try testing.expectEqual(.clock_changed, w.takeWallTimer());
    try testing.expectEqual(.none, w.takeWallTimer());
    // Set while armed, then disarmed before it's read: nothing pending.
    _ = w.setWallTimer(10 * std.time.ns_per_s);
    w.setWall(6 * std.time.ns_per_s);
    _ = w.setWallTimer(null);
    try testing.expect(!try w.wait(0));
    try testing.expectEqual(.none, w.takeWallTimer());
    // Armed for 50 ms on: wait jumps the clock there.
    _ = w.setWallTimer(w.wallNow() + 50 * std.time.ns_per_ms);
    const before = w.clock;
    try testing.expect(try w.wait(null));
    try testing.expectEqual(before + 50, w.clock);
    try testing.expectEqual(.due, w.takeWallTimer());
}

test "review of #589: the wall clock and its timer are the first window's, from any window" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    _ = w.nextEvent();
    const o = try w.openWindow("", 4, 4);
    defer o.close();
    _ = o.nextEvent();
    w.advance(1000);
    w.setWall(7 * std.time.ns_per_s);
    try testing.expectEqual(w.wallNow(), o.wallNow());
    // Armed from the other window: the first one's wait wakes for it.
    _ = o.setWallTimer(w.wallNow() + 50 * std.time.ns_per_ms);
    const before = w.clock;
    try testing.expect(try w.wait(null));
    try testing.expectEqual(before + 50, w.clock);
    try testing.expectEqual(.due, o.takeWallTimer());
}
