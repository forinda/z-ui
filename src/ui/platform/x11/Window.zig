// SPDX-License-Identifier: MIT

//! A top-level window on an X server (X protocol:
//! https://www.x.org/releases/X11R7.7/doc/xproto/x11protocol.html), the
//! platform seam `Ui.run` drives as it drives Wayland's: frames drawn in
//! memory (`frame`) and put in the window (`present`, `present.zig`:
//! MIT-SHM, else PutImage strips), events read from the socket (`wait`,
//! `nextEvent`).
//!
//! What a window manager reads is set before the window maps, as the
//! ICCCM asks
//! (https://x.org/releases/X11R7.6/doc/xorg-docs/specs/ICCCM/icccm.html
//! § 4.1.2): WM_NAME and _NET_WM_NAME (`setTitle`), WM_CLASS from the
//! app id (instance and class both, `setAppId`), WM_NORMAL_HINTS (size
//! and limits), WM_HINTS (input), WM_PROTOCOLS (WM_DELETE_WINDOW: a
//! close; _NET_WM_PING: answered to the root, EWMH
//! https://specifications.freedesktop.org/wm-spec/latest/), _NET_WM_PID
//! with WM_CLIENT_MACHINE, _NET_WM_WINDOW_TYPE_NORMAL. The window maps at
//! the first `present`, so an app's `setAppId` before `Ui.run` lands
//! first. Its size comes from ConfigureNotify (several in one read: the
//! last), Expose puts the last frame back, DestroyNotify ends it.
//!
//! An X server has no frame callbacks: frames are paced at `frame_ms`
//! (`canDraw`): the fastest active monitor's rate RandR 1.3 lists
//! (https://gitlab.freedesktop.org/xorg/proto/xorgproto/-/blob/master/randrproto.txt),
//! asked again on its notifies, else 16 ms; and while the server may still read shared memory (a
//! ShmPutImage's completion not in) nothing draws into it.
//!
//! Input (#790): keys as core KeyPress and KeyRelease, named and typed
//! through the server's keymap, read with XKEYBOARD's GetMap into
//! Wayland's `xkb.Keymap` (`xkb.zig`) and handed to Wayland's `Keyboard`
//! (dead keys, Compose); the modifiers and group from each key's state
//! and XKB's StateNotify; held keys repeated by zui (detectable
//! autorepeat: the server's own repeats, presses of a key already down,
//! are dropped) at GetControls' delay and rate; focus from FocusIn and
//! FocusOut (`activated`). The pointer through XInput 2 (`xinput.zig`):
//! buttons, motion, crossings and smooth scrolling of the master
//! pointer; without XI2, core pointer events. #930: a touchscreen's
//! touches (XI 2.2) as `touch` events, its emulated pointer passed over;
//! tablet tools (a valuator labelled "Abs Pressure") as `pen` events;
//! touchpad pinches and swipes (XI 2.4) as `gesture` events; each
//! selected only at the version the server agreed, the pointer's alone
//! once it refuses them. Cursors from the Xcursor
//! theme through RENDER (`cursor.zig`). The keymap, the controls and the
//! device list are asked again when the server says they changed
//! (MapNotify, NewKeyboardNotify, ControlsNotify, HierarchyChanged),
//! their replies taken in `dispatch` by sequence number (`pending`),
//! never waited for; one of each on its way, asked once more if it
//! changed meanwhile. Events another client sends (SendEvent's bit) are
//! never taken for keys, focus, the pointer or the keymap.
//!
//! The scale and the window manager (#791): the scale is `Xft.dpi` in
//! the root's RESOURCE_MANAGER (`resources.zig`, read at `open` and on
//! its PropertyNotify), every window's; sizes the app asks for and
//! `restore_*` are logical, the window, frames and hints pixels. #939:
//! without `Xft.dpi`, each window takes the scale of the monitor holding
//! more than half of it at the size it would have there (RandR's CRTCs
//! modes and their outputs' millimetres, `randr.monitorScale`; the
//! window's place asked on each ConfigureNotify once the server mapped
//! it while a monitor is at another scale than the window's, and at
//! each monitor change); none holding it, or its place unknown, it
//! stays (an `Xft.dpi` gone: 1 until its place says). Before it maps,
//! the pointer's monitor's (QueryPointer). A move to another scale keeps
//! a floating window's logical size (the hints, then a ConfigureWindow),
//! a maximized or fullscreen one's pixels, as an `Xft.dpi` change does.
//! A question the out buffer has no room for is asked at the next turn
//! (`asks_owed`), never `Stalled` out of `dispatch`.
//! With an
//! EWMH window manager (https://specifications.freedesktop.org/wm-spec/latest/)
//! `request` maximizes and fullscreens through _NET_WM_STATE, minimizes
//! through ICCCM's WM_CHANGE_STATE, moves and resizes through
//! _NET_WM_MOVERESIZE from the press held, opens the window menu through
//! _GTK_SHOW_WINDOW_MENU (`ewmh.zig`); `state` and `capabilities` follow
//! the window's _NET_WM_STATE and _NET_WM_ALLOWED_ACTIONS once mapped;
//! `activate` and `raise` send _NET_ACTIVE_WINDOW; `setDecorations`
//! (.client) takes the frame away with _MOTIF_WM_HINTS, as GTK.
//! Without a window manager the requests do nothing.
//!
//! The clipboard and the primary selection (#792): CLIPBOARD and PRIMARY
//! as the ICCCM's § 2 says, through `selection.zig` (`setClipboard`,
//! `readClipboard` and the rest, Wayland's signatures): owned from the
//! latest input's time, pastes answered (INCR past a request), another
//! owner's data read into the window's property, a `paste` event when it
//! is in.
//!
//! Popups (#793): with a compositing manager (an owner of the screen's
//! _NET_WM_CM_S<n>, EWMH § "Compositing managers") and an ARGB visual, each popup is an
//! override-redirect window of its own on the root (`popup.zig`;
//! _NET_WM_WINDOW_TYPE_POPUP_MENU or _TOOLTIP, ICCCM's WM_TRANSIENT_FOR
//! the window), placed by zui on its anchor's monitor; a menu grabs the
//! keyboard and pointer (core GrabKeyboard, XI2's XIGrabDevice
//! (https://gitlab.freedesktop.org/xorg/proto/xorgproto/-/blob/master/specs/XI2proto.txt)
//! or the core GrabPointer) with owner events, so a press elsewhere
//! reaches the window (outside it, or over another client's window the
//! crossings say the pointer is in) and closes it. Their requests wait
//! for room in the out buffer. Otherwise popups stay in the window.
//! #936: the compositing manager followed through XFIXES' selection
//! events (https://gitlab.freedesktop.org/xorg/proto/xorgproto/-/blob/master/fixesproto.txt,
//! SelectSelectionInput): one quitting puts popups back in the window,
//! one starting takes them out again; the window's place asked again on
//! each ConfigureNotify (a window manager's synthetic one too, ICCCM
//! § 4.1.5), so open popups follow a move; a popup's kind types its
//! window (DROPDOWN_MENU, COMBO), the app's WM_CLASS on it; a refused
//! grab asked again at the next input, a few times, at its time; a
//! popup the app destroys under the pointer: the leave held through the
//! server's UnmapNotify and crossings (X protocol § DestroyWindow) to
//! its DestroyNotify, an enter into the window before it a motion.
//!
//! #929: several windows on one connection: `openWindow` makes another
//! X window that shares the first's connection, keymap, devices,
//! cursors, selections and monitors; only the first reads the socket and
//! routes each event to the window it names, keys to the one with the
//! focus; `setDialog` makes one a (modal) dialog of another, `retire`
//! withdraws the first while the others stay (ICCCM § 4.1.4).
//!
//! #794: input methods through XIM (`xim.zig`): `$XMODIFIERS`' server,
//! started at `openFromEnv` (`setImEnv`); `setTextInput` gives it the
//! caret; while its input context has the focus, keys go to it, its
//! commits and preedit come back as `text` and `preedit` events, and the
//! server's repeats go through it in place of zui's.
//!
//! #931: startup notification (the freedesktop Startup Notification
//! spec): `openFromEnv`'s `DESKTOP_STARTUP_ID` on the first window as
//! _NET_STARTUP_ID before it maps, its `_TIME<n>` as _NET_WM_USER_TIME,
//! and its "remove:" (`ewmh.startupChunks`) once any of the app's
//! windows maps (or the first is retired), so the launcher's busy
//! cursor ends; `activateLaunch` with another launch's startup id
//! (`Ui.singleInstance` hands it over, beside any xdg token) sends that
//! one's;
//! _NET_WM_USER_TIME follows each window's latest press.
//!
//! The server's messages are untrusted: framing is `Connection`'s, each
//! event's fields are read from its fixed 32 bytes, sizes are clamped,
//! and errors are logged once per code (at warn), never a panic.
//!
//! ponytail: of #930's touches and pens: no
//! TouchOwnership (touches heard once the server gives them to us), a
//! touchpad's own touches left to its pointer, at most `max_touches`
//! fingers; an eraser told by its name, every other tool a pen, no pen
//! distance, rotation or slider (X labels none the drivers agree on);
//! no proximity events (XI 2.2 has none: a pen enters at its first
//! event and leaves with the pointer, another device, or unplugged);
//! gestures' deltas accelerated, no hold gestures; a menu's grab takes
//! the pointer's events only (touches emulated as clicks meanwhile).
//! Of #931's: the "remove:" is about our own window, not a throwaway one;
//! one `activate`'s remove owed at a time (a newer replaces it); only
//! the first window carries _NET_STARTUP_ID; no "change:" or "new:"
//! messages; no _NET_WM_USER_TIME_WINDOW (a ChangeProperty on the
//! window itself, once a `dispatch`). Of #929's: an XIM connection per window
//! (XIM's ICs could share one); one MIT-SHM error breaks every window's
//! segment; no WM_CLIENT_LEADER or window group; one window's menus grab
//! at a time; a retired first window stays an unmapped XID until its
//! `close` (the selections' owner; its dialogs turn transient for the
//! root); one
//! scratch buffer for every window. Of #791's and #939's: the scale from
//! exact `Xft.dpi`, else the monitors' millimetres (no XSETTINGS,
//! GDK_SCALE or QT_SCREEN_SCALE_FACTORS); an `Xft.dpi` change keeps the
//! window's pixels; a move to another scale keeps its top-left corner,
//! the client's rect (no _NET_FRAME_EXTENTS), one frame at the new scale
//! and the old size; popups at their window's scale; one cursor size for
//! the connection; the cursor's resources read once; frames paced to
//! the fastest monitor, no vsync and no _NET_WM_SYNC_REQUEST; no tiled
//! state, no _NET_WM_FULLSCREEN_MONITORS, no
//! _GTK_FRAME_EXTENTS; _NET_SUPPORTED read once at `open`; a minimize
//! before mapping dropped; an `activate` with no time in its token
//! before any input sends time 0 (CurrentTime). `wait` is Wayland's, its
//! selections on the X connection (no pipes): one poll loop for both
//! when they share more. No keysyms without XKEYBOARD
//! (keys come by code alone, as Wayland's without a keymap); keycodes
//! are taken as evdev's plus 8 (Xorg's evdev and libinput drivers,
//! Xwayland); one master pointer and keyboard; without detectable
//! autorepeat the server's repeats come as presses; `input_time` is the
//! latest press's, not a release's; Wayland's `Keyboard` logs (Compose)
//! under `.wayland`; cursors made are kept until `close` or a new theme;
//! no core cursor-font fallback without RENDER.
//!
//! Linux only (raw syscalls via std.os.linux).

const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire.zig");
const auth = @import("auth.zig");
const atom_names = @import("atoms.zig");
const present_ = @import("present.zig");
const Connection = @import("Connection.zig");
const event = @import("../event.zig");
const Event = event.Event;
const Cursor = @import("../cursor.zig").Cursor;
const WindowFrame = @import("../frame.zig");
const app_id = @import("../app_id.zig");
const launch = @import("../launch.zig");
const wall_timer = @import("../wall_timer.zig");
const xkb = @import("xkb.zig");
const xinput = @import("xinput.zig");
const cursor_ = @import("cursor.zig");
const xcursor = @import("../wayland/xcursor.zig");
const randr = @import("randr.zig");
const ewmh = @import("ewmh.zig");
const resources = @import("resources.zig");
const Keyboard = @import("../wayland/keyboard.zig").Keyboard;
const selection = @import("selection.zig");
const formats = @import("../formats.zig");
const popup = @import("popup.zig");
const xim_ = @import("xim.zig");
const InputMethod = @import("../dbus/InputMethod.zig");
const xdnd = @import("xdnd.zig");
const Bitmap = @import("../../render/Bitmap.zig");
const Mods = @import("../key.zig").Mods;
const keepText = @import("../wayland/foreign.zig").keep;
const log = std.log.scoped(.x11);

const Window = @This();

const p = atom_names.predefined;

gpa: std.mem.Allocator,
/// The connection, the first window's (made by `open`, freed by its
/// `close`), shared by the windows `openWindow` opens.
conn: *Connection,
atoms: atom_names.Atoms,
shm: ?present_.Shm,
/// The window's XID, its graphics context's, the root's.
window: u32 = 0,
gc: u32 = 0,
root: u32,
depth: u8,
/// The window's size in pixels (scale 1): the last ConfigureNotify's.
width: i32 = default_width,
height: i32 = default_height,
/// The size it comes back to (`WindowState`): no maximize on X11 yet.
restore_width: i32 = default_width,
restore_height: i32 = default_height,
/// The window frame's state (`WindowState.of`): never maximized yet.
state: WindowFrame.State = .{},
/// The scale in 1/120ths (`Xft.dpi`, `resources.scaleOf`; without it,
/// #939, the monitor holding the window's): the window's sizes in
/// pixels are its logical sizes times it.
scale120: u32 = 120,
/// Who draws the title bar: the window manager's frame (`.server`)
/// unless `setDecorations(.client)` took it away.
decorations: WindowFrame.Decorations = .server,
/// What the window manager supports and allows (none without one).
capabilities: WindowFrame.Capabilities = .{},
/// A frame's time (ms): the fastest monitor's refresh (RandR), else
/// `default_frame_ms`.
frame_ms: i64 = default_frame_ms,
events: event.Queue = .{},
/// The size last pushed as a `resize` event.
reported_size: Event.Size = .{ .width = 0, .height = 0, .scale = 0 },
/// The frame's memory and its size.
memory: present_.Memory = .{},
memory_width: i32 = 0,
memory_height: i32 = 0,
/// One request's room, for PutImage strips.
scratch: []u8 = &.{},
/// MapWindow sent (at the first `present`).
mapped: bool = false,
/// A frame is in `memory`: Expose can put it back.
drawn: bool = false,
/// The next `present` must send a whole frame (`needsCommit`).
stale: bool = true,
/// Strips didn't fit the out buffer: the frame in memory goes whole once
/// the server has read the rest (`wait`), or with the next `present`.
owed: bool = false,
/// Frames are paced: none drawn before this (the monotonic clock, ms).
next_frame_ms: i64 = 0,
/// The window was destroyed: it draws no more.
gone: bool = false,
/// The cursor asked for (`setCursor`), the one set on the window (null:
/// none yet), and those made, a shape each, kept to `close`.
cursor: Cursor = .default,
cursor_shown: ?Cursor = null,
cursors: std.EnumArray(Cursor, CursorSlot) = .initFill(.untried),
/// Where the cursor theme is (`setCursorEnv`; its strings in
/// `cursor_env_mem`, ours); null: no themed cursors.
cursor_env: ?xcursor.Env = null,
cursor_env_mem: []u8 = &.{},
/// Keymap, modifiers, repeat, dead keys and Compose.
keys: Keyboard,
/// Whether the window has the keyboard focus (FocusIn, no FocusOut
/// since).
activated: bool = false,
/// An EWMH window manager runs (read at `open`): without one, focus
/// following the pointer (NotifyPointer) is the window's.
wm: bool = false,
/// The server's time (ms) of the latest key or button press.
input_time: u32 = 0,
/// Keycodes down: a press of one already down is the server's repeat.
down: std.StaticBitSet(256) = .empty,
/// XKEYBOARD (after UseExtension), XInputExtension (2.0 or later) and
/// RENDER (0.5 or later) as the server has them.
xkb_ext: ?Connection.Extension = null,
xi: ?Connection.Extension = null,
render: ?cursor_.Render = null,
/// Detectable autorepeat granted (PerClientFlags): zui repeats held
/// keys; else the server's repeats come as presses.
detectable: bool = false,
/// The repeat controls (GetControls), applied to each keymap.
controls: ?xkb.Controls = null,
/// Replies on their way, by sequence number, and those to ask again
/// once they land.
pending: [max_pending]Pending = undefined,
pending_len: usize = 0,
again: std.EnumSet(Ask) = .empty,
/// Those the out buffer had no room for: asked at the next turn.
asks_owed: std.EnumSet(Ask) = .empty,
/// Keymaps that ran out of memory since the last that read.
map_retries: u8 = 0,
/// XI2's devices (their scroll valuators) and smooth scrolling.
devices: xinput.Devices = .{},
scroller: xinput.Scroller = .{},
/// #930: the XI2 minor version the server agreed (touches from 2,
/// gestures from 4), what `selectWindow` asks for; 0 once the server
/// refused those (`handleError`).
xi_minor: u16 = 0,
/// #930 review (the first's): the pointer's events alone owed to every
/// window and popup (`selectPointers`), the reselection having run out
/// of memory.
select_owed: bool = false,
/// #930 (the first's): the fingers down on a touchscreen, each with the
/// window it touched and where it last was there; the touchpad gesture
/// going on, the window it began on.
touches: [max_touches]?Finger = @splat(null),
gesture_on: ?*Window = null,
gesture_kind: Event.Gesture.Kind = .swipe,
gesture_fingers: u32 = 0,
gesture_scale: f32 = 1,
/// #930: the tablet tool near the window (its slave device), as it
/// last said.
pen: ?PenNear = null,
/// The pointer's last position pushed (a motion that only scrolls
/// pushes none).
pointer_at: ?Event.Point = null,
/// The app's limits (WM_NORMAL_HINTS), and the size `setSize` asked
/// before the window mapped (0: none).
limits: WindowFrame.Limits = .{},
asked_width: i32 = 0,
asked_height: i32 = 0,
/// Error codes logged once each.
logged: std.StaticBitSet(256) = .empty,
/// What the window manager supports (_NET_SUPPORTED's atoms, read at
/// `open`) and allows the window (_NET_WM_ALLOWED_ACTIONS', null until
/// it says); whether it moves and resizes windows for clients
/// (_NET_WM_MOVERESIZE).
supported: [max_supported * 4]u8 = undefined,
supported_len: usize = 0,
allowed: [max_allowed * 4]u8 = undefined,
allowed_len: ?usize = null,
moveresize: bool = false,
/// RESOURCE_MANAGER as last read (`resources.zig`).
res: resources.Resources = .{},
/// _MOTIF_WM_HINTS set (`setDecorations(.client)`).
motif: bool = false,
/// The state asked for before the window maps (its _NET_WM_STATE).
want_maximized: bool = false,
want_fullscreen: bool = false,
/// From MapWindow to the first state read after the window manager
/// mapped it, the state asked for is taken as the state: its configure
/// may come before its _NET_WM_STATE.
assumed: bool = false,
/// The server said the window is mapped (MapNotify, ReparentNotify):
/// from then on its _NET_WM_STATE is the window manager's, not ours.
wm_mapped: bool = false,
/// The last configure's size while a state read was on its way (pixels),
/// taken as the size come back to when that read says floating.
floating_size: ?[2]i32 = null,
/// A move, resize or the window menu went to the window manager: its
/// ungrab's Enter brings the pointer back (taken once, or a press).
ungrab_enter: bool = false,
/// An `activate` before mapping: the time sent once mapped.
activate_at: ?u32 = null,
/// #931: the launcher's startup id (`DESKTOP_STARTUP_ID`, the first
/// window's) and its "remove:" owed until the window first maps
/// (`startup_owed`); an `activate`'s startup id's owed (`remove_len`
/// above 0; a newer one replaces it). Each sent whole or kept.
startup_id: [ewmh.max_startup_id]u8 = undefined,
startup_len: usize = 0,
startup_owed: bool = false,
/// #1040: launch tokens made for other processes (`launchToken`), for
/// `takeLaunchToken`; the first window's. How many made, for their ids.
launch_answers: launch.Answers = .{},
launch_seq: u32 = 0,
remove_id: [ewmh.max_startup_id]u8 = undefined,
remove_len: usize = 0,
/// A key or button pressed on the window since its _NET_WM_USER_TIME
/// was last set, and the latest one's time (#940 review: the window's
/// own, not the connection's latest input).
user_time_owed: bool = false,
user_time: u32 = 0,
/// The button press held: where a move, a resize or the window menu
/// starts (null once released).
press: ?Press = null,
/// RANDR (1.3 or later), what it listed, the CRTC asked and the fastest
/// rate so far (mHz).
randr_ext: ?Connection.Extension = null,
rr: randr.Resources = .{},
rr_at: usize = 0,
rr_best: u32 = 0,
rr_logged: bool = false,
/// `exportHandle`'s text: the XID in hex.
handle_buf: [8]u8 = undefined,
/// `openFromEnv`'s copy of the zone and locale environment.
zone_env: ?std.process.Environ.Map = null,
/// #792: MIME names and their atoms; the clipboard and the primary
/// selection (`selection.zig`).
names: selection.Names = .{},
clipboard: selection.Selection,
primary: selection.Selection,
/// The wall-clock timer (`setWallTimer`).
wall: wall_timer.Timer = .{},
/// Set by `Ui.run`: `wait` wakes when it's readable.
wake_fd: linux.fd_t = -1,
/// Other fds `wait` wakes for (the debug server, the buses).
watch_fds: [max_watched]linux.fd_t = @splat(-1),
/// The app's own fds (`Ui.sources`).
app_fds: [max_app_fds]linux.pollfd = undefined,
app_fds_len: usize = 0,
/// #793: popups on windows of their own (`syncPopups`): the screen's
/// ARGB visual, whether a compositing manager runs (read at `open`),
/// whether the server couldn't say where the window is (none from then
/// on); those open, oldest first; a count of changes the app hears
/// (`Ui.run` builds a frame).
argb_visual: ?u32 = null,
composited: bool = false,
native_off: bool = false,
popups: [max_popups]popup.Popup = undefined,
popups_len: usize = 0,
popup_changes: u32 = 0,
/// More popups asked for than `max_popups` was logged.
popups_warned: bool = false,
/// The window's place on the root (TranslateCoordinates, asked as the
/// first popup opens; null again once none is open).
origin: ?[2]i32 = null,
/// The popups' colormap (of the ARGB visual) and GC, made with the
/// first, freed at `close`.
popup_colormap: u32 = 0,
popup_gc: u32 = 0,
/// RandR's lit CRTCs on the root (x, y, width, height): the monitors
/// popups are kept on; those of a sweep of the CRTCs under way.
monitors: [randr.max_crtcs][4]i32 = undefined,
monitors_len: usize = 0,
monitors_next: [randr.max_crtcs][4]i32 = undefined,
monitors_next_len: usize = 0,
/// #939: each monitor's scale from its size (`randr.monitorScale`, 1x
/// when it says nothing), beside `monitors`; the output a sweep asks
/// the size of, and its CRTC's mode's size (the output's pixels, not
/// the CRTC's: `xrandr --scale`, rotations); a size that said nothing
/// logged.
monitor_scales: [randr.max_crtcs]u32 = undefined,
monitor_scales_next: [randr.max_crtcs]u32 = undefined,
rr_output: u32 = 0,
rr_mode_px: [2]u32 = .{ 0, 0 },
mm_logged: bool = false,
/// #958: each monitor's output (0: none known) and its name, beside
/// `monitors` (those of the sweep under way: `_next`); the primary
/// output (GetOutputPrimary, 0 none; null not known: refused or not
/// answered yet).
monitor_outputs: [randr.max_crtcs]u32 = undefined,
monitor_outputs_next: [randr.max_crtcs]u32 = undefined,
monitor_names: [randr.max_crtcs][WindowFrame.Output.max_name]u8 = undefined,
monitor_names_next: [randr.max_crtcs][WindowFrame.Output.max_name]u8 = undefined,
monitor_name_lens: [randr.max_crtcs]u8 = undefined,
monitor_name_lens_next: [randr.max_crtcs]u8 = undefined,
rr_primary: ?u32 = null,
/// #958: whether a frame listed the outputs (`watchOutputs`); their
/// changes (`outputChanges`) counted from then on, against a hash of
/// what was last listed.
outputs_watching: bool = false,
output_changes: u32 = 0,
outputs_seen: u64 = 0,
/// #939: the window's place on the root as last asked (TranslateCoordinates
/// on each ConfigureNotify once the server mapped it, never waited for):
/// which monitor's scale it takes.
place: ?[2]i32 = null,
/// #939 review: the place asked as `Xft.dpi` went: its answer's scale
/// keeps the pixels (`rescale`), not the logical size.
place_for_setting: bool = false,
/// The pointer and keyboard grabs a menu takes, and the XI2 device the
/// pointer's was asked for (null: the core pointer's); the master
/// pointer XI2's events came from.
grab_pointer: Grab = .none,
grab_keyboard: Grab = .none,
grab_device: ?u16 = null,
pointer_device: ?u16 = null,
/// A crossing out of one of the window's surfaces, held: an enter into
/// another of them next is a motion.
held_leave: bool = false,
/// The cursor set on the window (0: the parent's), set on popups too.
cursor_xid: u32 = 0,
/// A popup request put off for room in the out buffer: once the server
/// has read what's queued (`wait`), a change, so `Ui.run` syncs again.
sync_owed: bool = false,
/// The pointer is in none of the window's surfaces (a leave with no
/// enter after it): grabbed, its events over other clients' windows
/// come to the window and aren't the widgets'. Outside until the server
/// says it came in.
outside: bool = true,
/// The server unmapped the window (minimized): no popups until it maps
/// it again.
unmapped: bool = false,
/// Openings counted (`forgetOrigin`), and the one the place on its way
/// was asked for: an answer for an earlier one isn't used.
origin_epoch: u32 = 0,
origin_asked: u32 = 0,
/// The pointer grab on its way was XI2's (its reply's status where
/// XIGrabDevice puts it).
grab_asked_xi: bool = false,
/// #936: XFIXES (5.0 asked, 1.0 or later taken): the compositing
/// manager's selection watched (the first's). The surface the pointer
/// is in (an enter's XID, 0 none): one destroyed under it owes a leave,
/// and one the app destroyed holds it until its DestroyNotify
/// (`leave_until`). Grabs asked again this opening (`max_grab_retries`),
/// the last refusal logged. The window's place asked while the out buffer had no room:
/// asked at the next sync.
xfixes: ?Connection.Extension = null,
pointer_in: u32 = 0,
leave_until: u32 = 0,
grab_tries: u8 = 0,
grab_logged: bool = false,
place_owed: bool = false,
/// The sequence number of the event being handled.
event_seq: u64 = 0,
/// #794: the input method (XIM, `xim.zig`), and whether zui's own key
/// repeat is off for it (the server's repeats go through it).
xim: xim_.Im,
xim_repeat: bool = false,
/// #937: the input method over D-Bus (fcitx5, IBus:
/// `dbus/InputMethod.zig`), the first window's for every window:
/// preferred over XIM, which starts only if it never gets ready.
dbus_im: ?InputMethod = null,
/// #937: the caret `setTextInput` last gave (pixels), for it; and the
/// window's place on the root not to be had (another screen, an error).
text_area: ?Event.Area = null,
origin_failed: bool = false,
/// #929: several windows on one connection. One `openWindow` opened
/// names the first (`parent`), which lists them (`others`), reads the
/// socket for all (`wait`) and routes each event by the window it names.
/// What the connection has once (the keyboard, the devices, the
/// selections, the cursors, the monitors, the resources) is the first's.
parent: ?*Window = null,
others: std.ArrayList(*Window) = .empty,
/// The first window closed before this one: nothing more to send.
orphaned: bool = false,
/// The first window's own window withdrawn while others stay (`retire`).
retired: bool = false,
/// The first's: the window with the keyboard focus (FocusIn), the one
/// whose menus hold the grabs, and per selection (clipboard, primary)
/// the windows waiting on its read (#940 review: each told).
focus_on: ?*Window = null,
grabber: ?*Window = null,
paste_to: [2][max_paste_to]?*Window = @splat(@splat(null)),
/// WM_CLASS as `setAppId` set it, for the windows opened after.
class: [2 * (app_id.max_len + 1)]u8 = undefined,
class_len: usize = 0,
/// Modal to its parent (_NET_WM_STATE_MODAL) as last sent, or as the
/// window manager's _NET_WM_STATE says once mapped.
modal: bool = false,
/// `setDialog`'s ask: the parent's XID (0: none; the root once the first
/// window retired), modal, and whether it's still to send (the out buffer
/// had no room: sent by `wait`, or before the window maps).
dialog_parent: u32 = 0,
dialog_modal: bool = false,
dialog_owed: bool = false,
/// The first's: `retire`'s requests still to send (no room then).
withdraw_owed: bool = false,
/// The first's: the questions of windows closed since, maybe still on
/// their way: their answers and errors dropped quietly.
dropped: [max_dropped]u64 = @splat(0),
dropped_at: usize = 0,
/// #933: drag and drop (XDND, `xdnd.zig`), the first's: XdndSelection
/// (a drop's data read, a drag out's served), the drag from another
/// client over one of the app's windows, the app's own drag out, the
/// drops read and not yet taken (each with its window), an old peer's
/// version logged; the timeouts (`xdnd`'s, tests shorten them).
dnd: selection.Selection = undefined,
dnd_in: DndIn = .{},
dnd_out: DndOut = .{},
drops: [event.max_drops]Drop = undefined,
drops_len: usize = 0,
dnd_logged: bool = false,
dnd_status_ms: i64 = xdnd.status_timeout_ms,
dnd_finish_ms: i64 = xdnd.finish_timeout_ms,
dnd_ungrab_ms: i64 = xdnd.ungrab_timeout_ms,
/// The pointer's last place on the root (pixels): where a drag out
/// starts looking for its target.
pointer_root: [2]f32 = .{ 0, 0 },
/// The cursor a drag out shows over the window it started from (its
/// implicit grab's; null: the app's).
dnd_cursor: ?Cursor = null,

/// What a window's calls fail with: the connection's, or a system
/// resource refused (a memfd).
pub const Error = Connection.Error || error{SystemResources};

/// What opening one fails with beyond `Error`: no `$DISPLAY`
/// (`NoDisplay`), one zui can't read (`InvalidDisplay`) or whose host
/// is a name zui doesn't look up (`RemoteDisplay`; addresses and
/// `localhost` go over TCP, #928), nothing at its socket or port
/// (`ConnectionRefused`), one the app may not open (`AccessDenied`), the
/// server saying no (`Refused`), a visual zui can't draw in
/// (`Unsupported`).
pub const OpenError = Error || error{ NoDisplay, InvalidDisplay, RemoteDisplay, ConnectionRefused, AccessDenied, NameTooLong, Refused, Unsupported };

/// Largest side in pixels.
pub const max_pixels = WindowFrame.max_side;
/// The size a window opens at.
pub const default_width = 800;
pub const default_height = 600;
/// The longest title sent, in bytes (cut on a character).
pub const max_title = 1024;
/// How many fds `watch_fds` holds.
pub const max_watched = 4;
/// The most reads of the socket a `wait` turn makes, and messages it
/// handles: a server flooding events can't hold the frame loop.
pub const max_reads = 8;
pub const max_messages = 256;
/// How many of the app's fds `app_fds` holds (`Sources.max_polled`).
pub const max_app_fds = 80;
/// A frame's time without RandR: X has no frame callbacks.
pub const default_frame_ms = 16;
/// What `exportHandle`'s handle is for a portal's parent window.
pub const handle_kind = "x11";

/// Part of a buffer, in pixels.
pub const Area = present_.Area;

/// Most popups a window has open at once; more asked for are left out
/// (logged).
pub const max_popups = 16;

/// A grab's state: not asked, on its way, held, refused (not asked
/// again while a menu wants it).
const Grab = enum { none, asked, held, refused };

/// The most atoms read of _NET_SUPPORTED, _NET_WM_ALLOWED_ACTIONS and
/// _NET_WM_STATE.
pub const max_supported = 1024;
pub const max_allowed = 64;
pub const max_states = 64;

/// What the window asks the server after startup, its reply taken in
/// `dispatch`: XKB's flags, controls and keymap, XI2's devices, RENDER's
/// formats, RESOURCE_MANAGER, the window's _NET_WM_STATE and
/// _NET_WM_ALLOWED_ACTIONS, RandR's resources and each CRTC in turn
/// (one ask: the resources wait while a CRTC is asked).
/// #793: and the window's place on the root and the grabs for popups.
/// #939: each lit CRTC's output's size after it (`output`); the window's
/// place for its scale (`place`), and before it maps where the pointer
/// is (`pointer`).
const Ask = enum { flags, controls, map, devices, formats, resources, net_state, allowed, screen, crtc, output, primary, origin, grab_pointer, grab_keyboard, place, pointer };
/// A button press held (pixels in the window and on the root).
const Press = struct { x: f32, y: f32, root_x: f32, root_y: f32, button: u32, time: u32, device: ?u16 };
/// #930: the most fingers followed at once (more are dropped, as
/// Wayland's `max_touches`).
pub const max_touches = 10;
const Finger = struct { id: u32, source: u16, on: *Window, surface: u32, x: f32, y: f32 };
const PenNear = struct { source: u16, tool: Event.Pen.Tool, down: bool = false, x: f32 = 0, y: f32 = 0, values: xinput.PenValues = .{} };
const Pending = struct { seq: u64, ask: Ask };
const max_pending = @typeInfo(Ask).@"enum".field_names.len;
const max_dropped = 2 * max_pending;
/// How many times a keymap that ran out of memory is asked again.
const max_map_retries = 3;
const CursorSlot = union(enum) { untried, missing, xid: u32 };

/// A buffer to draw the next frame into: ARGB8888, one u32 a pixel,
/// rows `stride` pixels apart.
pub const Buffer = struct {
    pixels: []u32,
    width: i32,
    height: i32,
    /// The window's scale (`Xft.dpi`, else its monitor's).
    scale: f32,
    stride: usize,
    /// One buffer: the last frame drawn is in it.
    buffer: u1 = 0,
};

/// Opens a window titled `title` on the X server `$DISPLAY` names, with
/// the Xauthority cookie for it (`auth.zig`). `env` is the process's.
pub fn openFromEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8) OpenError!Window {
    return openFromEnvIn(gpa, env, title, Connection.socket_dir);
}

/// `openFromEnv` with the server's sockets in `dir` (tests).
pub fn openFromEnvIn(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, dir: []const u8) OpenError!Window {
    const text = env.get("DISPLAY") orelse return error.NoDisplay;
    if (text.len == 0) return error.NoDisplay;
    const d = Connection.parseDisplay(text) catch |e| {
        if (e == error.RemoteDisplay) log.info("$DISPLAY names its host, which zui doesn't look up: give its address (127.0.0.1:10) or localhost", .{});
        return e;
    };
    const deadline = Connection.now() + Connection.setup_timeout_ms;
    // #928: a host is TCP's; the cookie is filed under the address that
    // answered.
    const tcp: ?Connection.Tcp = if (d.host == .unix) null else try Connection.connectTcp(d.host, d.number, deadline);
    const fd = if (tcp) |t| t.fd else try Connection.connectIn(dir, d.number, deadline);
    var host: linux.utsname = undefined;
    const named = linux.errno(linux.uname(&host)) == .SUCCESS;
    var path_buf: [4096]u8 = undefined;
    var cookie: ?auth.Cookie = null;
    defer if (cookie) |*k| std.crypto.secureZero(u8, &k.buf);
    if (auth.path(&path_buf, env.get("XAUTHORITY"), env.get("HOME"))) |file| {
        const address = Connection.authAddress(if (tcp) |t| t.peer else .unix, if (named) std.mem.sliceTo(&host.nodename, 0) else "");
        cookie = auth.load(gpa, file, address, d.numberText()) catch |e| {
            _ = linux.close(fd);
            return e;
        };
    }
    const left: u32 = @intCast(std.math.clamp(deadline - Connection.now(), 1, Connection.setup_timeout_ms));
    var conn = try Connection.open(gpa, fd, if (cookie) |*k| k.data() else null, d.screen, left);
    if (tcp != null) conn.transport = .tcp;
    var w = try open(gpa, conn, title);
    errdefer w.close();
    try w.setCursorEnv(.{
        .theme = env.get("XCURSOR_THEME"),
        .size = env.get("XCURSOR_SIZE"),
        .path = env.get("XCURSOR_PATH"),
        .home = env.get("HOME"),
        .xdg_data_home = env.get("XDG_DATA_HOME"),
        .xdg_data_dirs = env.get("XDG_DATA_DIRS"),
    });
    w.zone_env = .init(gpa);
    // XMODIFIERS and LC_CTYPE too: XIM's, should D-Bus's fail (#937).
    for ([_][]const u8{ "TZ", "TZDIR", "DBUS_SYSTEM_BUS_ADDRESS", "LC_ALL", "LC_MESSAGES", "LANG", "XMODIFIERS", "LC_CTYPE", "ZUI_DEBUG", "XDG_RUNTIME_DIR" }) |k| if (env.get(k)) |v| try w.zone_env.?.put(k, v);
    // #937: fcitx5 or IBus over D-Bus when named, else XIM.
    w.dbus_im = try InputMethod.open(gpa, env, Connection.now());
    if (w.dbus_im == null) try w.ximFromEnv();
    try w.startupFrom(env.get("DESKTOP_STARTUP_ID"));
    return w;
}

/// #931: the launcher's startup id (`DESKTOP_STARTUP_ID`): kept for the
/// "remove:" sent as the window first maps, and on the window before it
/// does, _NET_STARTUP_ID and, with a window manager, _NET_WM_USER_TIME
/// at its `_TIME<n>` (focus-stealing prevention's time of the launch;
/// none for 0). One `validStartupId` refuses is logged at info and
/// ignored; an empty one is none.
fn startupFrom(w: *Window, id: ?[]const u8) Error!void {
    const s = id orelse return;
    if (s.len == 0) return;
    if (!ewmh.validStartupId(s)) {
        log.info("DESKTOP_STARTUP_ID isn't a startup id zui passes on (printable ASCII, at most {d} bytes): ignored", .{ewmh.max_startup_id});
        return;
    }
    @memcpy(w.startup_id[0..s.len], s);
    w.startup_len = s.len;
    w.startup_owed = true;
    try w.changeProperty(w.atoms.net_startup_id, w.atoms.utf8_string, 8, s);
    if (w.wm) if (ewmh.timeOfToken(s)) |t| if (t != 0) {
        try w.changeProperty(w.atoms.net_wm_user_time, p.cardinal, 32, std.mem.asBytes(&t));
    };
}

/// Creates a window on `conn` (which it takes: closed by `close`, or
/// here on error), unmapped until the first `present`. Waits (within
/// `Connection.setup_timeout_ms`) for the extensions, the atoms and the
/// extensions' versions; the keymap, the repeat controls, the devices
/// and the cursor formats come later (`dispatch`). Without XKEYBOARD,
/// XInput 2 or RENDER it opens all the same (logged at info).
pub fn open(gpa: std.mem.Allocator, conn: Connection, title: []const u8) Error!Window {
    const s = conn.setup.screen;
    const cp = gpa.create(Connection) catch |e| {
        var c = conn;
        c.close();
        return e;
    };
    cp.* = conn;
    var w: Window = .{ .gpa = gpa, .conn = cp, .atoms = undefined, .shm = null, .root = s.root, .depth = s.root_depth, .keys = .init(gpa), .clipboard = undefined, .primary = undefined, .argb_visual = s.argb_visual, .xim = .init(gpa) };
    errdefer gpa.destroy(cp);
    errdefer w.conn.close();
    errdefer w.keys.deinit();
    const deadline = Connection.now() + Connection.setup_timeout_ms;
    const exts = try w.conn.queryExtensions(&.{ "MIT-SHM", "XKEYBOARD", "XInputExtension", "RENDER", "RANDR", "XFIXES" }, deadline);
    w.atoms = try atom_names.intern(w.conn, deadline);
    w.clipboard = .init(gpa, .clipboard, w.atoms.clipboard, .{ w.atoms.zui_clipboard, w.atoms.zui_clipboard_2 });
    w.primary = .init(gpa, .primary, p.primary, .{ w.atoms.zui_primary, w.atoms.zui_primary_2 });
    w.dnd = .init(gpa, .xdnd, w.atoms.xdnd_selection, .{ w.atoms.zui_xdnd, w.atoms.zui_xdnd_2 });
    // #928: no fds cross TCP, so no shared memory: strips.
    w.shm = if (w.conn.transport == .tcp) noShm() else try present_.Shm.query(w.conn, exts[0], deadline);
    try w.versions(exts[1..6].*, deadline);
    // The window manager, what it supports and the resources: asked at
    // once, then each answer taken.
    var b24: [24]u8 = undefined;
    const wm_seq = try w.askWm();
    var b8: [8]u8 = undefined;
    // #936: the compositing manager's comings and goings, selected
    // before its owner is asked: no change falls between.
    if (w.xfixes) |x| _ = try w.conn.send(selectSelectionInput(&b24, x.major, w.root, w.atoms.net_wm_cm_s), &.{});
    const cm_seq = try w.conn.send(selection.getOwner(&b8, w.atoms.net_wm_cm_s), &.{});
    const supported_seq = try w.conn.send(wire.getProperty(&b24, w.root, w.atoms.net_supported, p.atom, max_supported), &.{});
    const res_seq = try w.conn.send(wire.getProperty(&b24, w.root, p.resource_manager, p.string, resources.max_bytes / 4), &.{});
    w.wm = try w.takeWm(wm_seq, deadline);
    if (try w.startupReply(cm_seq, deadline)) |r| w.composited = std.mem.readInt(u32, r[8..12], .little) != 0;
    if (!w.composited or w.argb_visual == null) log.info("no compositing manager or no ARGB visual: popups stay in the window", .{});
    if (try w.startupReply(supported_seq, deadline)) |r| {
        // The server's length, not ours: whole atoms, no more than fit.
        const v = atomsIn(r);
        const n = @min(v.len / 4 * 4, w.supported.len);
        @memcpy(w.supported[0..n], v[0..n]);
        w.supported_len = n;
    }
    w.moveresize = w.wm and ewmh.has(w.supported[0..w.supported_len], w.atoms.net_wm_moveresize);
    w.capabilities = ewmh.capabilitiesOf(w.wm, w.supported[0..w.supported_len], null, w.atoms);
    if (try w.startupReply(res_seq, deadline)) |r| w.readResources(r);
    w.scale120 = resources.scaleOf(w.res.dpi);
    w.width = w.toPixels(default_width);
    w.height = w.toPixels(default_height);
    // Held keys repeat once the server grants detectable autorepeat.
    w.keys.repeatInfo(0, w.keys.delay);
    w.scratch = try gpa.alloc(u8, w.conn.maxRequest());
    errdefer gpa.free(w.scratch);
    try w.createWindow(title);
    try w.selectInput();
    w.pushSize();
    // What came while waiting at startup.
    _ = try w.drain(Connection.max_queued);
    w.flushLeave();
    w.pushSize();
    return w;
}

fn noShm() ?present_.Shm {
    log.info("the X server is over TCP: no MIT-SHM (shared memory doesn't cross the network), frames go in PutImage strips", .{});
    return null;
}

/// Bytes `createWindow` sends at most (its title twice).
const create_bytes = 1024 + 32 + 2 * (24 + max_title + 8);

/// Makes the window (CreateWindow, its GC) and what a window manager
/// reads of it, unmapped: WM_PROTOCOLS, its type, WM_HINTS,
/// WM_CLIENT_MACHINE and _NET_WM_PID, WM_CLASS (the app id set before),
/// WM_NORMAL_HINTS, the title.
fn createWindow(w: *Window, title: []const u8) Error!void {
    const names = w.atoms;
    const wc = w.conn;
    w.window = try wc.newId();
    w.gc = try wc.newId();
    var buf: [64]u8 = undefined;
    var cw = wire.Writer.begin(&buf, 1, 0); // CreateWindow, depth CopyFromParent
    cw.card32(w.window);
    cw.card32(w.root);
    cw.int16(0);
    cw.int16(0);
    cw.card16(@intCast(w.width));
    cw.card16(@intCast(w.height));
    cw.card16(0); // border width
    cw.card16(1); // InputOutput
    cw.card32(0); // visual CopyFromParent: the root's
    cw.values(&.{
        .{ 0x1, 0 }, // background-pixmap None: nothing cleared before a frame
        .{ 0x10, 1 }, // bit-gravity NorthWest: a resize keeps what's there
        .{ 0x800, ExposureMask | StructureNotifyMask | KeyPressMask | KeyReleaseMask | FocusChangeMask | PropertyChangeMask | @as(u32, if (w.xi == null) core_pointer else 0) },
    }, false);
    _ = try wc.send(try cw.finish(wc.setup.maximum_request_length), &.{});
    var gc = wire.Writer.begin(&buf, 55, 0); // CreateGC
    gc.card32(w.gc);
    gc.card32(w.window);
    gc.values(&.{.{ 0x10000, 0 }}, false); // graphics-exposures off
    _ = try wc.send(try gc.finish(wc.setup.maximum_request_length), &.{});

    try w.changeProperty(names.wm_protocols, p.atom, 32, std.mem.sliceAsBytes(&[_]u32{ names.wm_delete_window, names.net_wm_ping }));
    try w.changeProperty(names.net_wm_window_type, p.atom, 32, std.mem.asBytes(&names.net_wm_window_type_normal));
    // #933: drops from other clients, XDND version 5.
    try w.changeProperty(names.xdnd_aware, p.atom, 32, std.mem.asBytes(&@as(u32, xdnd.version)));
    // WM_HINTS: the input field, so the window manager gives it the keys.
    try w.changeProperty(p.wm_hints, p.wm_hints, 32, std.mem.sliceAsBytes(&[9]u32{ 1, 1, 0, 0, 0, 0, 0, 0, 0 }));
    var host: linux.utsname = undefined;
    if (linux.errno(linux.uname(&host)) == .SUCCESS) {
        try w.changeProperty(p.wm_client_machine, p.string, 8, std.mem.sliceTo(&host.nodename, 0));
        const pid: u32 = @intCast(linux.getpid());
        try w.changeProperty(names.net_wm_pid, p.cardinal, 32, std.mem.asBytes(&pid));
    }
    const top = w.firstWindow();
    if (top.class_len > 0) try w.changeProperty(p.wm_class, p.string, 8, top.class[0..top.class_len]);
    // #931: another window maps at the latest input's time (EWMH
    // _NET_WM_USER_TIME), so the window manager may focus it.
    if (w.wm and top.input_time != 0) try w.changeProperty(names.net_wm_user_time, p.cardinal, 32, std.mem.asBytes(&top.input_time));
    try w.normalHints();
    try w.setTitle(title);
}

/// The first window: the one with the connection's state, which reads
/// the socket for all.
fn firstWindow(w: *const Window) *Window {
    return w.parent orelse @constCast(w);
}

/// The first window (unless retired) and those `openWindow` opened that
/// are still open, in turn.
const Each = struct {
    top: *Window,
    i: usize = 0,
    retired_too: bool = false,
    fn next(e: *Each) ?*Window {
        while (true) {
            const at = e.i;
            e.i += 1;
            if (at == 0) {
                if (e.retired_too or !e.top.retired) return e.top;
                continue;
            }
            if (at - 1 >= e.top.others.items.len) return null;
            return e.top.others.items[at - 1];
        }
    }
};

/// Every window on the connection that is still heard (`Each`).
fn each(w: *Window) Each {
    return .{ .top = w.firstWindow() };
}

/// The window `xid` is (with `popups`: or one of its popups), on this
/// connection and still heard; null for none.
fn ownerOf(w: *Window, xid: u32, popups: bool) ?*Window {
    if (xid == 0) return null;
    var it = w.each();
    while (it.next()) |x| {
        if (x.window == xid) return x;
        if (popups and x.popupByXid(xid) != null) return x;
    }
    return null;
}

/// Opens another window of the app on this one's connection (#929): an
/// X window of its own on the root, titled `title`, `width` × `height`
/// logical pixels, with its own GC and shared-memory segment, the first
/// window's app id (WM_CLASS) and input method (an XIM connection of its
/// own); unmapped until its first `present`, as the first. What the
/// connection has once (the keymap, the devices, the cursors, the
/// selections, the monitors, the scale) is the first window's: only its
/// `wait` reads the socket, routing each event to the window it names.
/// Closed (and freed) by its `close`, before or after the first's.
/// Nothing is sent when it fails (`OutOfMemory`, no XIDs left, an out
/// buffer full: `Stalled`).
pub fn openWindow(self: *Window, title: []const u8, width: i32, height: i32) Error!*Window {
    const w = self.firstWindow();
    const gpa = w.gpa;
    try w.others.ensureUnusedCapacity(gpa, 1);
    const c = w.conn;
    if (!c.fits(create_bytes + 64)) return error.Stalled;
    try c.reserve(create_bytes + 64);
    const o = try gpa.create(Window);
    errdefer gpa.destroy(o);
    const lw = std.math.clamp(width, 1, max_pixels);
    const lh = std.math.clamp(height, 1, max_pixels);
    o.* = .{
        .gpa = gpa,
        .conn = c,
        .parent = w,
        .atoms = w.atoms,
        .shm = if (w.shm) |s| .{ .major = s.major, .first_event = s.first_event, .broken = s.broken } else null,
        .root = w.root,
        .depth = w.depth,
        .keys = .init(gpa),
        .clipboard = undefined, // the first's
        .primary = undefined,
        .argb_visual = w.argb_visual,
        .xim = .init(gpa),
        .scale120 = w.scale120,
        .frame_ms = w.frame_ms,
        .wm = w.wm,
        .xkb_ext = w.xkb_ext,
        .xi = w.xi,
        .xi_minor = w.xi_minor,
        .randr_ext = w.randr_ext,
        .supported_len = w.supported_len,
        .moveresize = w.moveresize,
        .capabilities = w.capabilities,
        .composited = w.composited,
        .scratch = w.scratch, // the first's, borrowed
        .restore_width = lw,
        .restore_height = lh,
    };
    @memcpy(o.supported[0..w.supported_len], w.supported[0..w.supported_len]);
    o.width = o.toPixels(lw);
    o.height = o.toPixels(lh);
    o.asked_width = o.width;
    o.asked_height = o.height;
    // Room was reserved: only its XIDs can fail, before any request.
    const ids = c.ids;
    errdefer c.ids = ids;
    try o.createWindow(title);
    if (w.xi) |x| {
        var b: [24]u8 = undefined;
        _ = try c.send(xinput.selectWindow(&b, x.major, o.window, o.xi_minor), &.{});
    }
    o.pushSize();
    w.others.appendAssumeCapacity(o);
    // #939: the pointer's monitor's scale until it maps (none asked
    // with no room: the first's).
    if (o.pointerMatters()) o.ask(.pointer) catch {};
    o.xim.startLike(o.imCtx(), &w.xim) catch {};
    o.applyCursor() catch {};
    return o;
}

/// Withdraws the first window while windows opened from it stay (#563,
/// ICCCM § 4.1.4: UnmapWindow and a synthetic UnmapNotify to the root):
/// its popups, input method, frame memory and segment go; its XID stays,
/// as the owner of the selections it copied and the parent dialogs name.
/// It draws and hears nothing after; `close` still ends it all, once the
/// others closed or as the app quits. Its dialogs become transient for
/// the root (the app's windows as a group); what the out buffer has no
/// room for now is sent by a later `wait`. Its input method's server
/// stays the one windows opened later start on.
pub fn retire(w: *Window) void {
    if (w.parent != null or w.retired) return; // the first window's alone
    w.retired = true;
    // Its server and locale kept: windows opened later start on them.
    w.xim.stop(w.imCtx());
    // #937: the D-Bus input method stays the others' (the first's).
    if (w.dbus_im) |*im| im.forget(w.dbusCtx()) catch {};
    w.withdraw_owed = true;
    w.withdraw() catch {}; // no room: `wait` sends it once there is
    if (w.focus_on == w) w.loseFocus();
    w.forgetPastes();
    w.dndForget(); // #933: its drags and drops, as a closed window's
    // #949 review: its fingers and gesture, as a closed window's: the
    // others' touches keep their slots.
    for (&w.touches) |*slot| if (slot.*) |t| if (t.on == w) {
        slot.* = null;
    };
    if (w.gesture_on == w) w.gesture_on = null;
    w.activated = false;
    w.memory.free();
    w.memory_width = 0;
    w.memory_height = 0;
    w.drawn = false;
    w.owed = false;
    w.events = .{};
    w.fitOut();
    // Its dialogs transient for the root: for the app's windows as a
    // group (EWMH § _NET_WM_WINDOW_TYPE, ICCCM § 4.1.2.6).
    for (w.others.items) |o| if (o.dialog_parent == w.window) {
        o.dialog_parent = w.root;
        o.dialog_owed = true;
        o.sendDialog() catch {};
    };
}

/// Bytes `withdraw` sends at most beside the popups' (ShmDetach,
/// UnmapWindow, SendEvent).
const withdraw_bytes = 8 + 8 + 44;

/// `retire`'s requests: the popups destroyed, the segment let go, the
/// window unmapped and the synthetic UnmapNotify to the root, the last
/// three together or (no room in the out buffer: `Stalled`) not yet,
/// owed (`withdraw_owed`) until `wait` finds room.
fn withdraw(w: *Window) Error!void {
    if (!w.withdraw_owed) return;
    try w.closePopups();
    if (w.popups_len > 0 or !w.conn.fits(withdraw_bytes)) return error.Stalled;
    try w.conn.reserve(withdraw_bytes);
    w.withdraw_owed = false;
    if (w.shm) |*s| try s.retire(w.conn);
    if (!w.mapped or w.gone) return;
    var buf: [8]u8 = undefined;
    var r = wire.Writer.begin(&buf, 10, 0); // UnmapWindow
    r.card32(w.window);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
    var b44: [44]u8 = undefined;
    var u: [32]u8 = @splat(0);
    u[0] = 18; // UnmapNotify, its event window the root, not from a configure
    std.mem.writeInt(u32, u[4..8], w.root, .little);
    std.mem.writeInt(u32, u[8..12], w.window, .little);
    var se = wire.Writer.begin(&b44, 25, 0); // SendEvent, propagate no
    se.card32(w.root);
    se.card32(SubstructureNotifyMask | SubstructureRedirectMask);
    se.bytes(&u);
    _ = try w.conn.send(try se.finish(w.conn.setup.maximum_request_length), &.{});
}

/// Makes the window a dialog of `parent` (another of the app's windows;
/// null: none): WM_TRANSIENT_FOR names it and the type is
/// _NET_WM_WINDOW_TYPE_DIALOG (ICCCM § 4.1.2.6, EWMH), so the window
/// manager keeps it above its parent; `modal` marks it modal to it
/// (_NET_WM_STATE_MODAL: in the state it maps with, a client message
/// once mapped). Null deletes WM_TRANSIENT_FOR, the type normal again.
/// All of it goes or, with no room in the out buffer, none: `Stalled`,
/// kept and sent by a later `wait`, before the window maps at the
/// latest.
pub fn setDialog(w: *Window, parent: ?*Window, modal: bool) Error!void {
    if (w.gone or w.orphaned) return;
    // The first retired: for the root, as `retire` makes its dialogs.
    w.dialog_parent = if (parent) |pw| (if (pw.retired) pw.root else pw.window) else 0;
    w.dialog_modal = modal and parent != null;
    w.dialog_owed = true;
    return w.sendDialog();
}

/// #1137: a splash screen (EWMH's _NET_WM_WINDOW_TYPE_SPLASH): the
/// window manager shows it undecorated, over the app's others, without
/// giving it the focus. Before it maps (`Ui.run` asks as it opens it);
/// no room in the out buffer: `Stalled`, nothing sent.
pub fn setSplash(w: *Window) Error!void {
    if (w.gone or w.orphaned) return;
    if (!w.conn.fits(28)) return error.Stalled;
    try w.changeProperty(w.atoms.net_wm_window_type, p.atom, 32, std.mem.asBytes(&w.atoms.net_wm_window_type_splash));
}

/// Bytes `sendDialog` sends at most: two ChangeProperty (or a
/// DeleteProperty and one), then _NET_WM_STATE's or a client message.
const dialog_bytes = 2 * 28 + (24 + 16) + 44;

/// `setDialog`'s ask, all of it or (no room in the out buffer:
/// `Stalled`) none, owed until `wait` or the first `present` finds room.
fn sendDialog(w: *Window) Error!void {
    if (!w.dialog_owed or w.gone or w.orphaned) return;
    if (!w.conn.fits(dialog_bytes)) return error.Stalled;
    try w.conn.reserve(dialog_bytes);
    w.dialog_owed = false;
    const a = &w.atoms;
    if (w.dialog_parent != 0) {
        try w.changeProperty(p.wm_transient_for, p.window, 32, std.mem.asBytes(&w.dialog_parent));
        try w.changeProperty(a.net_wm_window_type, p.atom, 32, std.mem.asBytes(&a.net_wm_window_type_dialog));
    } else {
        var buf: [12]u8 = undefined;
        var r = wire.Writer.begin(&buf, 19, 0); // DeleteProperty
        r.card32(w.window);
        r.card32(p.wm_transient_for);
        _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
        try w.changeProperty(a.net_wm_window_type, p.atom, 32, std.mem.asBytes(&a.net_wm_window_type_normal));
    }
    const on = w.dialog_modal;
    if (on == w.modal) return;
    w.modal = on;
    if (!w.mapped) {
        var list: [4]u32 = undefined;
        return w.changeProperty(a.net_wm_state, p.atom, 32, std.mem.sliceAsBytes(ewmh.stateAtoms(&list, w.want_maximized, w.want_fullscreen, w.modal, w.atoms)));
    }
    if (w.wm) try w.message(a.net_wm_state, .{ if (on) ewmh.add else ewmh.remove, a.net_wm_state_modal, 0, ewmh.from_app, 0 });
}

/// GetProperty of the root's _NET_SUPPORTING_WM_CHECK: whether an EWMH
/// window manager runs (`wm`).
fn askWm(w: *Window) Error!u64 {
    var buf: [24]u8 = undefined;
    var r = wire.Writer.begin(&buf, 20, 0); // GetProperty, delete false
    r.card32(w.root);
    r.card32(w.atoms.net_supporting_wm_check);
    r.card32(33); // WINDOW
    r.card32(0);
    r.card32(1);
    return w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
}

/// A reply asked at startup, null when the server answered with an
/// error.
fn startupReply(w: *Window, seq: u64, deadline: i64) Error!?[]const u8 {
    return w.conn.awaitReply(seq, deadline) catch |e| switch (e) {
        error.RequestFailed => null,
        else => |x| x,
    };
}

/// A GetProperty reply's atoms: the value when it is ATOM in 32-bit
/// items (another client may have set anything), else none.
fn atomsIn(reply: []const u8) []const u8 {
    const v = wire.propertyValue(reply) catch return "";
    return if (v.type == p.atom and v.format == 32) v.value else "";
}

/// RESOURCE_MANAGER's reply read: STRING in bytes, else nothing set.
fn readResources(w: *Window, reply: []const u8) void {
    const v = wire.propertyValue(reply) catch return;
    const text = if (v.type == p.string and v.format == 8) v.value else "";
    w.res = resources.parse(text, v.bytes_after > 0);
}

/// GetProperty's answer: a window named, else none (an error too).
// ponytail: read once at open; a window manager started later isn't
// seen, nor is the named window checked for the property in turn.
fn takeWm(w: *Window, seq: u64, deadline: i64) Error!bool {
    const r = w.conn.awaitReply(seq, deadline) catch |e| switch (e) {
        error.RequestFailed => return false,
        else => |x| return x,
    };
    return r.len >= 36 and r[1] == 32 and std.mem.readInt(u32, r[16..20], .little) >= 1 and std.mem.readInt(u32, r[32..36], .little) != 0;
}

/// Asks each extension's versions (UseExtension for XKEYBOARD; #936:
/// XFIXES' QueryVersion, which must come before its other requests),
/// one round trip for all; each an info log and null when the server
/// lacks it, refuses it, or has one too old.
fn versions(w: *Window, exts: [5]?Connection.Extension, deadline: i64) Error!void {
    const c = w.conn;
    var seqs: [5]u64 = @splat(0);
    var b8: [8]u8 = undefined;
    var b12: [12]u8 = undefined;
    if (exts[0]) |e| seqs[0] = try c.send(xkb.useExtension(&b8, e.major), &.{});
    if (exts[1]) |e| seqs[1] = try c.send(xinput.queryVersion(&b8, e.major), &.{});
    if (exts[2]) |e| seqs[2] = try c.send(cursor_.Render.queryVersion(&b12, e.major), &.{});
    if (exts[3]) |e| seqs[3] = try c.send(randr.queryVersion(&b12, e.major), &.{});
    if (exts[4]) |e| seqs[4] = try c.send(xfixesQueryVersion(&b12, e.major), &.{});
    if (exts[0] == null) log.info("the X server has no XKEYBOARD: keys come without names or text", .{});
    if (exts[1] == null) log.info("the X server has no XInputExtension: core pointer events, no smooth scrolling", .{});
    if (exts[2] == null) log.info("the X server has no RENDER: the window manager's cursor stays", .{});
    if (exts[3] == null) log.info("the X server has no RANDR: frames every {d} ms", .{default_frame_ms});
    if (exts[4] == null) log.info("the X server has no XFIXES: the compositing manager read once", .{});
    for (exts, seqs, 0..) |ext, seq, i| {
        const e = ext orelse continue;
        const r = c.awaitReply(seq, deadline) catch |err| switch (err) {
            error.RequestFailed => {
                log.info("the X server refused extension {d}'s version (error {d})", .{ e.major, c.last_error });
                continue;
            },
            else => |x| return x,
        };
        switch (i) {
            0 => if (r[1] != 0 and e.first_event >= 64 and e.first_event <= 127) {
                w.xkb_ext = e;
            } else log.info("the X server's XKEYBOARD won't speak 1.0: keys come without names or text", .{}),
            1 => if (xinput.versionOf(r)) |v| if (v[0] >= 2) {
                w.xi = e;
                w.xi_minor = if (v[0] == 2) v[1] else 0;
            } else log.info("the X server's XInput is {d}.{d}, before XI2: core pointer events", .{ v[0], v[1] }),
            2 => w.render = cursor_.Render.ofVersion(e, r),
            4 => if (r.len >= 16 and std.mem.readInt(u32, r[8..12], .little) >= 1 and e.first_event >= 64 and e.first_event <= 127) {
                w.xfixes = e;
            } else log.info("the X server's XFIXES is before 1.0: the compositing manager read once", .{}),
            else => if (randr.versionOk(r) and e.first_event >= 64 and e.first_event <= 126) {
                w.randr_ext = e;
            } else log.info("the X server's RANDR is before 1.3: frames every {d} ms", .{default_frame_ms}),
        }
    }
}

/// Selects the extensions' events and asks what comes after startup:
/// detectable autorepeat, the repeat controls, the keymap, the devices,
/// the cursor formats.
fn selectInput(w: *Window) Error!void {
    const c = w.conn;
    if (w.xkb_ext) |x| {
        try w.ask(.flags);
        var b: [32]u8 = undefined;
        _ = try c.send(xkb.selectEvents(&b, x.major), &.{});
        try w.ask(.controls);
        try w.ask(.map);
    }
    if (w.xi) |x| {
        var b: [24]u8 = undefined;
        _ = try c.send(xinput.selectWindow(&b, x.major, w.window, w.xi_minor), &.{});
        _ = try c.send(xinput.selectRoot(&b, x.major, w.root), &.{});
        try w.ask(.devices);
    }
    if (w.render != null) try w.ask(.formats);
    // RESOURCE_MANAGER's changes (xrdb), and the monitors'.
    var b16: [16]u8 = undefined;
    var cr = wire.Writer.begin(&b16, 2, 0); // ChangeWindowAttributes
    cr.card32(w.root);
    cr.values(&.{.{ 0x800, PropertyChangeMask }}, false);
    _ = try c.send(try cr.finish(c.setup.maximum_request_length), &.{});
    if (w.randr_ext) |x| {
        var b12: [12]u8 = undefined;
        _ = try c.send(randr.selectInput(&b12, x.major, w.root), &.{});
        try w.ask(.screen);
    }
}

/// Sends `a`'s request, unless one is on its way (a sweep of the CRTCs
/// for the resources, owed too): then it's asked again once that one
/// lands; or, owed for room, at the next turn.
fn ask(w: *Window, a: Ask) Error!void {
    if (w.asks_owed.contains(a)) return;
    const sweeping = w.asks_owed.contains(.crtc) or w.asks_owed.contains(.output);
    for (w.pending[0..w.pending_len]) |q| if (q.ask == a or (a == .screen and (q.ask == .crtc or q.ask == .output))) {
        w.again.insert(a);
        return;
    };
    if (a == .screen and sweeping) {
        w.again.insert(a);
        return;
    }
    var buf: [28]u8 = undefined;
    const req = switch (a) {
        .flags => xkb.perClientFlags(&buf, w.xkb_ext.?.major),
        .controls => xkb.getControls(buf[0..8], w.xkb_ext.?.major),
        .map => xkb.getMap(&buf, w.xkb_ext.?.major),
        .devices => xinput.queryDevice(buf[0..8], w.xi.?.major),
        .formats => cursor_.Render.queryFormats(buf[0..4], w.render.?.major),
        .resources => wire.getProperty(buf[0..24], w.root, p.resource_manager, p.string, resources.max_bytes / 4),
        .net_state => wire.getProperty(buf[0..24], w.window, w.atoms.net_wm_state, p.atom, max_states),
        .allowed => wire.getProperty(buf[0..24], w.window, w.atoms.net_wm_allowed_actions, p.atom, max_allowed),
        .screen => randr.getScreenResourcesCurrent(buf[0..8], w.randr_ext.?.major, w.root),
        .crtc => randr.getCrtcInfo(buf[0..12], w.randr_ext.?.major, w.rr.crtcs[w.rr_at], w.rr.config_timestamp),
        .output => randr.getOutputInfo(buf[0..12], w.randr_ext.?.major, w.rr_output, w.rr.config_timestamp),
        .primary => randr.getOutputPrimary(buf[0..8], w.randr_ext.?.major, w.root),
        .origin, .place => translateOrigin(buf[0..16], w.window, w.root),
        .pointer => queryPointer(buf[0..8], w.root),
        .grab_pointer => if (w.grab_device) |dev| xinput.grabDevice(buf[0..28], w.xi.?.major, w.window, w.firstWindow().input_time, dev) else grabPointer(buf[0..24], w.window, w.firstWindow().input_time),
        .grab_keyboard => grabKeyboard(buf[0..16], w.window, w.firstWindow().input_time),
    };
    // No room in the out buffer (#939 review): owed to the next turn
    // (`askOwed`), never `Stalled` out of a reply's handling.
    const seq = w.conn.send(req, &.{}) catch |e| {
        if (e != error.Stalled) return e;
        w.asks_owed.insert(a);
        return;
    };
    w.pending[w.pending_len] = .{ .seq = seq, .ask = a };
    w.pending_len += 1;
    if (a == .origin) w.origin_asked = w.origin_epoch;
    if (a == .grab_pointer) w.grab_asked_xi = w.grab_device != null;
}

/// The questions the out buffer had no room for, asked again.
fn askOwed(w: *Window) Error!void {
    var it = w.asks_owed.iterator();
    while (it.next()) |a| {
        w.asks_owed.remove(a);
        // A grab its menu no longer wants: never sent.
        if (a == .grab_pointer and w.grab_pointer != .asked) continue;
        if (a == .grab_keyboard and w.grab_keyboard != .asked) continue;
        try w.ask(a);
    }
}

/// Whether `a` is on its way.
fn asking(w: *const Window, a: Ask) bool {
    for (w.pending[0..w.pending_len]) |q| if (q.ask == a) return true;
    return false;
}

/// The ask `seq` answers, taken off `pending`.
fn answered(w: *Window, seq: u64) ?Ask {
    for (w.pending[0..w.pending_len], 0..) |q, i| if (q.seq == seq) {
        w.pending[i] = w.pending[w.pending_len - 1];
        w.pending_len -= 1;
        return q.ask;
    };
    return null;
}

/// Takes the reply (or error: `bytes` null) to `a`, then asks again if
/// it changed meanwhile.
fn take(w: *Window, a: Ask, bytes: ?[]const u8) Error!void {
    if (a == .crtc) return w.takeCrtc(bytes);
    if (a == .output) return w.takeOutput(bytes);
    if (a == .origin or a == .grab_pointer or a == .grab_keyboard) return w.takePopupAsk(a, bytes);
    if (bytes) |b| switch (a) {
        .flags => {
            w.detectable = xkb.detectable(b);
            if (!w.detectable) log.info("the X server won't detect autorepeat: its own repeats come as presses", .{});
            w.applyRepeat();
        },
        .controls => {
            w.controls = xkb.parseControls(b) catch {
                log.info("the X server's keyboard controls didn't read: repeat as before", .{});
                return w.askAgain(a);
            };
            w.applyRepeat();
        },
        .map => {
            if (xkb.parseMap(w.gpa, b)) |km| {
                var m = km;
                if (w.controls) |*ctl| xkb.applyRepeats(&m, ctl);
                w.keys.useKeymap(m);
                w.map_retries = 0;
            } else |e| if (e == error.OutOfMemory and w.map_retries < max_map_retries) {
                // Asked again at once (its reply may come in the same
                // turn; at most `max_map_retries` in a row).
                w.map_retries += 1;
                w.again.insert(.map);
            } else log.warn("the X server's keymap didn't read ({t}): {s}", .{ e, if (w.keys.keymap == null) "keys come without names or text" else "keeping the last one" });
        },
        .devices => {
            w.devices = xinput.parseDevices(b, .{ .pressure = w.atoms.abs_pressure, .tilt_x = w.atoms.abs_tilt_x, .tilt_y = w.atoms.abs_tilt_y }) catch blk: {
                log.info("the X server's input devices didn't read: no smooth scrolling, touches or pens", .{});
                break :blk .{};
            };
            w.scroller.reset();
            // #930: a touchscreen gone: its fingers cancelled.
            for (&w.touches) |*slot| if (slot.*) |t| if (w.devices.find(t.source) == null) {
                t.on.push(.{ .touch = .{ .id = @bitCast(t.id), .phase = .cancel, .x = t.x, .y = t.y } });
                slot.* = null;
            };
            // #930 review: a pen unplugged while near: it leaves.
            var near = w.each();
            while (near.next()) |x| if (x.pen) |pn| if (w.devices.find(pn.source) == null) x.leave();
            // #936: a menu's pointer grab before any XI2 event named
            // the master pointer: the first one listed.
            if (w.pointer_device == null) {
                w.pointer_device = w.devices.pointer;
                if (w.grabber) |g| try g.grabs();
            }
        },
        .formats => {
            w.render.?.takeFormats(b);
            var it = w.each();
            while (it.next()) |x| try x.applyCursor();
        },
        .resources => {
            // No room for every window's hints: read again at the next
            // turn (#939 review), never `Stalled`.
            if (!w.conn.fits(rescale_bytes * (1 + w.others.items.len))) {
                w.asks_owed.insert(.resources);
                return w.askAgain(a);
            }
            const had_dpi = w.res.dpi != null;
            w.readResources(b);
            // `Xft.dpi` every window's scale; none (#939): each its
            // monitor's; none known or holding it, its own, unless that
            // was `Xft.dpi`'s: 1 then, and its place asked. Either way
            // the pixels kept.
            const s120 = resources.scaleOf(w.res.dpi);
            var it = w.each();
            while (it.next()) |x| {
                if (w.res.dpi != null) {
                    try x.rescale(s120);
                    continue;
                }
                try x.rescale(x.monitorScale() orelse if (had_dpi) 120 else x.scale120);
                if (had_dpi and x.place == null) {
                    x.place_for_setting = true;
                    try x.askPlace();
                }
            }
            if (w.retired) w.scale120 = s120;
            w.noteOutputs(); // #958: their logical sizes at the new scale
        },
        .net_state => {
            const st = ewmh.stateOf(atomsIn(b), w.atoms);
            w.state.maximized = st.maximized;
            w.state.fullscreen = st.fullscreen;
            // Modal as the window manager keeps it: dropped, a later
            // `setDialog` asks again.
            w.modal = ewmh.has(atomsIn(b), w.atoms.net_wm_state_modal);
            w.assumed = false;
            // A resize that came while this was on its way: the size
            // come back to if it says floating, else nothing.
            if (w.floating()) if (w.floating_size) |size| {
                w.restore_width = w.toLogical(size[0]);
                w.restore_height = w.toLogical(size[1]);
            };
            w.floating_size = null;
        },
        .allowed => {
            const v = wire.propertyValue(b) catch wire.Property{ .type = 0, .format = 0, .value = "", .bytes_after = 0 };
            if (v.type == p.atom and v.format == 32) {
                const n = @min(v.value.len / 4 * 4, w.allowed.len);
                @memcpy(w.allowed[0..n], v.value[0..n]);
                w.allowed_len = n;
            } else w.allowed_len = null;
            w.capabilities = ewmh.capabilitiesOf(w.wm, w.supported[0..w.supported_len], if (w.allowed_len) |n| w.allowed[0..n] else null, w.atoms);
        },
        .screen => if (randr.parseResources(b)) |r| {
            // #958: which is primary, beside the sweep.
            try w.ask(.primary);
            w.rr = r;
            w.rr_at = 0;
            w.rr_best = 0;
            w.monitors_next_len = 0;
            if (r.crtcs_len == 0) {
                w.monitors_len = 0;
                w.pace();
                w.noteOutputs();
            } else try w.ask(.crtc);
        } else |_| {
            log.info("the X server's RandR resources didn't read", .{});
            w.rr_best = 0;
            w.pace();
        },
        // #939: where the window is, and so its monitor's scale.
        .place => if (b[1] == 1) {
            w.place = .{ std.mem.readInt(i16, b[12..14], .little), std.mem.readInt(i16, b[14..16], .little) };
            // Asked as `Xft.dpi` went (`place_for_setting`): its
            // monitor's scale, the pixels kept as a setting's change
            // keeps them; else the scale picked for a move.
            const s120 = w.monitorScale() orelse w.scale120;
            if (!w.place_for_setting) {
                try w.pickScale();
            } else if (s120 == w.scale120 or w.firstWindow().res.dpi != null) {
                w.place_for_setting = false;
            } else if (!w.conn.fits(rescale_bytes)) {
                w.place_owed = true;
            } else {
                w.place_for_setting = false;
                try w.rescale(s120);
            }
        },
        // #939: before it maps, the monitor under the pointer's scale
        // (the window manager may place it there).
        .pointer => if (b[1] == 1 and !w.mapped and w.firstWindow().res.dpi == null) {
            const at: [2]i32 = .{ std.mem.readInt(i16, b[16..18], .little), std.mem.readInt(i16, b[18..20], .little) };
            const top = w.firstWindow();
            for (top.monitors[0..top.monitors_len], top.monitor_scales[0..top.monitors_len]) |m, s120| {
                if (at[0] < m[0] or at[1] < m[1] or at[0] >= m[0] + m[2] or at[1] >= m[1] + m[3]) continue;
                if (s120 == w.scale120) break;
                // No room for the rescale: the pointer asked again at
                // the next turn.
                if (!w.conn.fits(rescale_bytes)) {
                    w.asks_owed.insert(.pointer);
                    break;
                }
                try w.moveRescale(s120);
                break;
            }
        },
        .primary => {
            const v = randr.primaryOf(b) orelse 0;
            if (w.rr_primary != v) {
                w.rr_primary = v;
                w.noteOutputs();
            }
        },
        .crtc, .output, .origin, .grab_pointer, .grab_keyboard => unreachable,
    } else {
        log.info("the X server refused zui's question {t} (error {d})", .{ a, w.conn.last_error });
        if (a == .primary and w.rr_primary != null) {
            w.rr_primary = null;
            w.noteOutputs();
        }
        if (a == .screen) {
            w.rr_best = 0;
            w.pace();
        }
    }
    try w.askAgain(a);
}

/// A CRTC's mode taken (or its error passed over); the next CRTC asked,
/// or after the last the frame time set and the resources asked again
/// if they changed meanwhile.
fn takeCrtc(w: *Window, bytes: ?[]const u8) Error!void {
    if (bytes) |b| if (randr.crtcMode(b)) |mode| if (mode != 0) {
        w.rr_best = @max(w.rr_best, w.rr.rateOf(mode));
    };
    // Where it is: popups are kept on the monitor their anchor is on.
    // #939: its scale 1 until its output's size says otherwise.
    if (bytes) |b| if (randr.crtcRect(b)) |r| if (w.monitors_next_len < w.monitors_next.len) {
        w.monitors_next[w.monitors_next_len] = r;
        w.monitor_scales_next[w.monitors_next_len] = 120;
        w.monitor_outputs_next[w.monitors_next_len] = randr.crtcOutput(b) orelse 0;
        w.monitor_name_lens_next[w.monitors_next_len] = 0;
        w.monitors_next_len += 1;
        // Its output asked for its name whether or not its mode's size is
        // known (none known: no scale from it).
        if (randr.crtcOutput(b)) |out| {
            w.rr_output = out;
            w.rr_mode_px = w.rr.sizeOf(randr.crtcMode(b) orelse 0) orelse .{ 0, 0 };
            return w.ask(.output);
        }
    };
    return w.nextCrtc();
}

/// #939: the last lit CRTC's output's size (or its error passed over):
/// that monitor's scale, then the next CRTC.
fn takeOutput(w: *Window, bytes: ?[]const u8) Error!void {
    if (w.monitors_next_len == 0) return w.nextCrtc();
    const i = w.monitors_next_len - 1;
    // #958: its name, cut at a character, none when not UTF-8.
    if (bytes) |b| w.monitor_name_lens_next[i] = @intCast(keepText(&w.monitor_names_next[i], randr.outputName(b)));
    const mm = if (bytes) |b| if (w.rr_mode_px[0] == 0) null else randr.outputMm(b) else null;
    if (mm) |size| if (randr.monitorScale(w.rr_mode_px, size)) |s120| {
        w.monitor_scales_next[i] = s120;
    } else if (!w.mm_logged) {
        w.mm_logged = true;
        log.info("a monitor's physical size ({d} × {d} mm) says nothing of its density: scale 1 there", .{ size[0], size[1] });
    };
    return w.nextCrtc();
}

/// The next CRTC asked, or after the last the monitors and their scales
/// published, the frame time set, every window's scale picked again
/// (one not mapped yet asks where the pointer is) and the resources
/// asked again if they changed meanwhile.
fn nextCrtc(w: *Window) Error!void {
    w.rr_at += 1;
    if (w.rr_at < w.rr.crtcs_len) return w.ask(.crtc);
    w.monitors = w.monitors_next;
    w.monitor_scales = w.monitor_scales_next;
    w.monitor_outputs = w.monitor_outputs_next;
    w.monitor_names = w.monitor_names_next;
    w.monitor_name_lens = w.monitor_name_lens_next;
    w.monitors_len = w.monitors_next_len;
    w.pace();
    w.noteOutputs();
    var it = w.each();
    while (it.next()) |x| {
        if (x.place != null) try x.pickScale() else try x.askPlace();
        if (x.pointerMatters()) try x.ask(.pointer);
    }
    try w.askAgain(.screen);
}

/// #958: monitor `i`'s scale: `Xft.dpi`'s when set, else its own.
fn outputScale(w: *const Window, i: usize) u32 {
    return if (w.res.dpi != null) resources.scaleOf(w.res.dpi) else w.monitor_scales[i];
}

/// #958: what `outputList` lists, hashed.
fn outputsHash(w: *const Window) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&w.rr_primary));
    for (0..w.monitors_len) |i| {
        h.update(std.mem.asBytes(&w.monitors[i]));
        h.update(std.mem.asBytes(&w.outputScale(i)));
        h.update(std.mem.asBytes(&w.monitor_outputs[i]));
        h.update(w.monitor_names[i][0..w.monitor_name_lens[i]]);
    }
    h.update(std.mem.asBytes(&w.monitors_len));
    return h.final();
}

/// #958: a change counted (`outputChanges`) when what's listed changed,
/// once a frame listed them.
fn noteOutputs(w: *Window) void {
    if (!w.outputs_watching) return;
    const h = w.outputsHash();
    if (h == w.outputs_seen) return;
    w.outputs_seen = h;
    w.output_changes +%= 1;
}

/// #958: whether the monitors can be listed (`outputList`): RandR 1.3
/// there.
pub fn canListOutputs(w: *const Window) bool {
    return w.firstWindow().randr_ext != null;
}

/// #958: the monitors' changes counted from now (`outputChanges`): they
/// are swept anyway, for frame pacing and scales (#791, #939).
pub fn watchOutputs(w: *Window) Error!void {
    const top = w.firstWindow();
    if (top.outputs_watching) return;
    top.outputs_watching = true;
    top.outputs_seen = top.outputsHash();
    top.output_changes +%= 1;
}

/// #958: RandR's lit CRTCs as outputs, in `arena`: each its first
/// output's name, its size in logical pixels at its scale (`Xft.dpi`'s
/// when set, else the monitor's), and whether it's the primary (null
/// when GetOutputPrimary didn't say); no description.
pub fn outputList(w: *const Window, arena: std.mem.Allocator) error{OutOfMemory}![]const WindowFrame.Output {
    const top = w.firstWindow();
    const out = try arena.alloc(WindowFrame.Output, top.monitors_len);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |o| arena.free(o.name);
        arena.free(out);
    }
    for (out, 0..) |*o, i| {
        const s120: i64 = top.outputScale(i);
        const m = top.monitors[i];
        o.* = .{
            .name = try arena.dupe(u8, top.monitor_names[i][0..top.monitor_name_lens[i]]),
            .width = @intCast(@divFloor(@as(i64, m[2]) * 120 + @divFloor(s120, 2), s120)),
            .height = @intCast(@divFloor(@as(i64, m[3]) * 120 + @divFloor(s120, 2), s120)),
            .scale = @as(f32, @floatFromInt(s120)) / 120,
            .primary = if (top.rr_primary) |pr| pr != 0 and top.monitor_outputs[i] == pr else null,
        };
        made += 1;
    }
    return out;
}

/// #958: changes to `outputList` once watched.
pub fn outputChanges(w: *const Window) u32 {
    return w.firstWindow().output_changes;
}

/// #939: the scale of the monitor holding more than half of the window
/// at the size it would have there (floating: its logical size times
/// that scale; else its pixels as they are), from its top-left corner;
/// null when none does or its place isn't known.
fn monitorScale(w: *const Window) ?u32 {
    const at = w.place orelse return null;
    const top = w.firstWindow();
    for (top.monitors[0..top.monitors_len], top.monitor_scales[0..top.monitors_len]) |m, s120| {
        const size: [2]i64 = if (w.floating())
            .{ pixelsAt(w.restore_width, s120), pixelsAt(w.restore_height, s120) }
        else
            .{ w.width, w.height };
        const ow = @max(0, @min(at[0] + size[0], m[0] + m[2]) - @max(at[0], m[0]));
        const oh = @max(0, @min(at[1] + size[1], m[1] + m[3]) - @max(at[1], m[1]));
        if (2 * ow * oh > size[0] * size[1]) return s120;
    }
    return null;
}

/// #939: whether, not mapped yet, where the pointer is may change the
/// window's scale.
fn pointerMatters(w: *const Window) bool {
    return !w.mapped and w.otherScale();
}

/// #939: whether where the window is may change its scale: no
/// `Xft.dpi`, and a monitor at another scale.
fn otherScale(w: *const Window) bool {
    const top = w.firstWindow();
    if (top.res.dpi != null) return false;
    for (top.monitor_scales[0..top.monitors_len]) |s120| if (s120 != w.scale120) return true;
    return false;
}

/// #939: without `Xft.dpi`, the scale of the monitor holding the window
/// (`monitorScale`), if another; none holding it, it stays.
fn pickScale(w: *Window) Error!void {
    if (w.firstWindow().res.dpi != null) return;
    const s120 = w.monitorScale() orelse return;
    if (s120 == w.scale120) return;
    // No room for the hints and the ConfigureWindow now: the place asked
    // again at the next turn, and the scale picked then.
    if (!w.conn.fits(rescale_bytes)) {
        w.place_owed = true;
        return;
    }
    try w.moveRescale(s120);
}

/// What `moveRescale` sends at most: WM_NORMAL_HINTS and a ConfigureWindow.
const rescale_bytes = 128;

/// #939: a new scale from the monitor the window is on (or, before it
/// maps, the pointer's): a floating window keeps its logical size (the
/// hints at the new scale, then a ConfigureWindow to its pixels there);
/// one maximized or fullscreen keeps its pixels (`rescale`); one not
/// mapped yet maps at that size (`setSize`).
// ponytail: the top-left corner kept (no gravity, no _NET_FRAME_EXTENTS);
// one frame at the new scale and the old size until the window
// manager's ConfigureNotify.
fn moveRescale(w: *Window, scale120: u32) Error!void {
    if (!w.floating() and w.mapped) return w.rescale(scale120);
    w.scale120 = scale120;
    if (!w.mapped) return w.setSize(w.restore_width, w.restore_height);
    if (w.asked_width > 0) {
        w.asked_width = w.toPixels(w.restore_width);
        w.asked_height = w.toPixels(w.restore_height);
    }
    try w.normalHints();
    try w.setSize(w.restore_width, w.restore_height);
    w.pushSize();
    if (w.pointer_at) |at| w.events.push(.{ .pointer_motion = at });
}

/// A logical side in pixels at `scale120`, rounded, 1 to `max_pixels`.
fn pixelsAt(logical_side: i32, scale120: u32) i64 {
    return std.math.clamp(@divFloor(@as(i64, logical_side) * scale120 + 60, 120), 1, max_pixels);
}

/// The frame time from the fastest monitor's rate (`rr_best`), else
/// `default_frame_ms` (logged once).
fn pace(w: *Window) void {
    w.frame_ms = randr.frameMs(w.rr_best) orelse blk: {
        if (!w.rr_logged) log.info("RandR names no monitor's refresh rate: frames every {d} ms", .{default_frame_ms});
        w.rr_logged = true;
        break :blk default_frame_ms;
    };
    for (w.others.items) |o| o.frame_ms = w.frame_ms;
}

/// A new scale (RESOURCE_MANAGER changed): the window keeps its pixels,
/// so its logical size changes; the hints in pixels again, a `resize`,
/// and the pointer where it is in the new logical pixels.
fn rescale(w: *Window, scale120: u32) Error!void {
    if (scale120 == w.scale120) return;
    w.scale120 = scale120;
    if (w.floating()) {
        w.restore_width = w.toLogical(w.width);
        w.restore_height = w.toLogical(w.height);
    }
    try w.normalHints();
    w.pushSize();
    if (w.pointer_at) |at| w.events.push(.{ .pointer_motion = at });
}

/// Neither maximized nor fullscreen.
fn floating(w: *const Window) bool {
    if (w.assumed) return !w.want_maximized and !w.want_fullscreen;
    return !w.state.maximized and !w.state.fullscreen;
}

/// A logical size in pixels at the scale, rounded, 1 to `max_pixels`.
fn toPixels(w: *const Window, logical_side: i32) i32 {
    return @intCast(pixelsAt(logical_side, w.scale120));
}

/// Pixels as a logical size, rounded, at least 1.
fn toLogical(w: *const Window, side: i32) i32 {
    const v = @divFloor(@as(i64, side) * 120 + w.scale120 / 2, w.scale120);
    return @intCast(std.math.clamp(v, 1, max_pixels));
}

fn askAgain(w: *Window, a: Ask) Error!void {
    if (!w.again.contains(a)) return;
    w.again.remove(a);
    try w.ask(a);
}

/// The keyboard's repeat as the server says: its controls' delay and rate
/// (and per-key bits) when it detects autorepeat, else none (its own).
fn applyRepeat(w: *Window) void {
    // Through an input method the server's repeats are the keys'.
    const ours = w.detectable and !w.xim_repeat;
    const ctl = w.controls orelse return w.keys.repeatInfo(if (ours) 25 else 0, w.keys.delay);
    w.keys.repeatInfo(if (ours) ctl.rate() else 0, ctl.delay);
    if (w.keys.keymap) |*km| xkb.applyRepeats(km, &ctl);
}

/// The X event masks a window selects (X protocol § Events).
const KeyPressMask = 1 << 0;
const KeyReleaseMask = 1 << 1;
const PropertyChangeMask = 1 << 22;
const FocusChangeMask = 1 << 21;
/// Buttons, crossings and motion: selected only without XI2 (whose
/// events take their place).
const core_pointer = 1 << 2 | 1 << 3 | 1 << 4 | 1 << 5 | 1 << 6;
const ExposureMask = 1 << 15;
const StructureNotifyMask = 1 << 17;
const SubstructureNotifyMask = 1 << 19;
const SubstructureRedirectMask = 1 << 20;

/// Destroys the window and closes the connection. A window opened from
/// another (`openWindow`) destroys its own and is freed; the first one's
/// closing destroys the others' too, and each still open is freed by
/// its own `close`, later. #932: the first, owning the clipboard, hands
/// it to a clipboard manager first (`selection.Selection.save`): the
/// window withdrawn (`retire`), the manager's requests served until it
/// answers, `save_idle_ms` passes without one or `save_total_ms` in all;
/// no manager: the server says so at once.
pub fn close(w: *Window) void {
    if (w.parent) |top| {
        if (!w.orphaned) {
            w.teardown();
            for (top.others.items, 0..) |o, i| if (o == w) {
                _ = top.others.orderedRemove(i);
                break;
            };
            top.fitOut();
        }
        w.memory.free();
        w.keys.deinit();
        const gpa = w.gpa;
        w.* = undefined;
        gpa.destroy(w);
        return;
    }
    for (w.others.items) |o| {
        o.teardown();
        // Its connection gone: nothing sent, `parent` not read again.
        o.orphaned = true;
        o.gone = true;
    }
    w.others.deinit(w.gpa);
    w.others = .empty;
    if (!w.gone and w.clipboard.owned) {
        if (!w.retired) w.retire();
        if (w.clipboard.save(w.selCtx()) catch false) while (w.clipboard.saving(Connection.now())) |ms| {
            w.waitServer(@intCast(@min(ms, std.math.maxInt(i32)))) catch break;
        };
    }
    w.teardown();
    const cx = w.selCtx();
    w.clipboard.deinit(cx);
    w.primary.deinit(cx);
    w.dnd.deinit(cx);
    for (w.drops[0..w.drops_len]) |d| w.gpa.free(d.data);
    w.drops_len = 0;
    w.freeCursors() catch {};
    w.memory.free();
    w.gpa.free(w.scratch);
    w.gpa.free(w.cursor_env_mem);
    w.keys.deinit();
    if (w.zone_env) |*m| m.deinit();
    if (w.dbus_im) |*im| im.deinit();
    w.dbus_im = null;
    w.wall.deinit();
    w.conn.close();
    w.gpa.destroy(w.conn);
}

/// A window's own requests at its close (best effort: the server may be
/// gone): its input method left, its popups, popups' resources, segment,
/// GC and window destroyed; the focus, the grabs and a paste no longer
/// its.
fn teardown(w: *Window) void {
    const top = w.firstWindow();
    // Its requests go whatever the out buffer holds (#940 review): once,
    // past the limit by at most `teardown_room`; left unsent, another
    // window's would stay on the server for the connection's life.
    const limit = w.conn.out_limit;
    w.conn.out_limit = @max(limit, w.conn.queued() + teardown_room);
    defer w.conn.out_limit = limit;
    w.asks_owed = .empty;
    // Its questions on their way: answered for nobody.
    if (top != w) for (w.pending[0..w.pending_len]) |q| {
        top.dropped[top.dropped_at] = q.seq;
        top.dropped_at = (top.dropped_at + 1) % max_dropped;
    };
    w.pending_len = 0;
    w.xim.stop(w.imCtx());
    // #937: its held keys and its focus forgotten by the D-Bus input method.
    if (top.dbus_im) |*im| im.forget(w.dbusCtx()) catch {};
    w.closePopups() catch {};
    // Those the out buffer couldn't destroy: the connection's end does.
    for (w.popups[0..w.popups_len]) |pp| w.gpa.free(pp.pixels);
    w.popups_len = 0;
    if (top.grabber == w) top.grabber = null;
    // #930: its fingers and gesture forgotten.
    for (&top.touches) |*slot| if (slot.*) |t| if (t.on == w) {
        slot.* = null;
    };
    if (top.gesture_on == w) top.gesture_on = null;
    w.dndForget();
    w.freePopupResources() catch {};
    if (!w.gone) w.destroy() catch {};
    if (top.focus_on == w) w.loseFocus();
    w.forgetPastes();
}

/// `w` waits on no paste (closed or retired).
fn forgetPastes(w: *Window) void {
    for (&w.firstWindow().paste_to) |*list| for (list) |*x| if (x.* == w) {
        x.* = null;
    };
}

/// The most windows told of one selection's read; past it the latest
/// isn't (`announce`: the focused, else the first heard, when none is).
const max_paste_to = 16;

/// `w` waits on `which`'s read (0 the clipboard, 1 primary), when one
/// goes on after its paste; a paste answered at once waits on nothing.
fn awaitPaste(w: *Window, which: u1) void {
    const top = w.firstWindow();
    const s = if (which == 0) &top.clipboard else &top.primary;
    if (w.retired or !s.reading()) return;
    const list = &top.paste_to[which];
    for (list) |x| if (x == w) return;
    for (list) |*x| if (x.* == null) {
        x.* = w;
        return;
    };
}

/// The most `teardown` sends: the input method's leaving, each popup's
/// DestroyWindow, the ungrabs, the popups' GC and colormap, the segment,
/// GC and window.
const teardown_room = 1024 + max_popups * 8;

/// The keyboard focus gone with a window that had it: keys held and
/// repeating end, their events nobody's.
fn loseFocus(w: *Window) void {
    const top = w.firstWindow();
    var gone: event.Queue = .{};
    top.keys.leave(&gone);
    top.down = .empty;
    top.focus_on = null;
}

/// FreeGC and FreeColormap of the popups'.
fn freePopupResources(w: *Window) Error!void {
    var buf: [8]u8 = undefined;
    for ([_][2]u32{ .{ 60, w.popup_gc }, .{ 79, w.popup_colormap } }) |x| if (x[1] != 0) {
        var r = wire.Writer.begin(&buf, @intCast(x[0]), 0);
        r.card32(x[1]);
        _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
    };
    w.popup_gc = 0;
    w.popup_colormap = 0;
}

fn destroy(w: *Window) Error!void {
    const wc = w.conn;
    if (w.shm) |*s| try s.detach(wc);
    var buf: [8]u8 = undefined;
    var fg = wire.Writer.begin(&buf, 60, 0); // FreeGC
    fg.card32(w.gc);
    _ = try wc.send(try fg.finish(wc.setup.maximum_request_length), &.{});
    var dw = wire.Writer.begin(&buf, 4, 0); // DestroyWindow
    dw.card32(w.window);
    _ = try wc.send(try dw.finish(wc.setup.maximum_request_length), &.{});
}

/// FreeCursor for each cursor made; their slots tried anew.
fn freeCursors(w: *Window) Error!void {
    for (&w.cursors.values) |*slot| {
        if (slot.* == .xid) {
            var buf: [8]u8 = undefined;
            var fc = wire.Writer.begin(&buf, 95, 0); // FreeCursor
            fc.card32(slot.xid);
            _ = try w.conn.send(try fc.finish(w.conn.setup.maximum_request_length), &.{});
        }
        slot.* = .untried;
    }
}

/// Replaces property `property` of the window with `data` of `type` in
/// `format`-bit items.
fn changeProperty(w: *Window, property: u32, @"type": u32, format: u8, data: []const u8) Error!void {
    return w.changePropertyOn(w.window, property, @"type", format, data);
}

fn changePropertyOn(w: *Window, window: u32, property: u32, @"type": u32, format: u8, data: []const u8) Error!void {
    var buf: [24 + max_title + 8]u8 = undefined;
    var r = wire.Writer.begin(&buf, 18, 0); // ChangeProperty, Replace
    r.card32(window);
    r.card32(property);
    r.card32(@"type");
    r.card8(format);
    r.skip(3);
    r.card32(@intCast(data.len / (format / 8)));
    r.bytes(data);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
}

/// The environment the local zone is read from (`openFromEnv`'s `TZ`,
/// `TZDIR`, `DBUS_SYSTEM_BUS_ADDRESS`, locale; #944: `ZUI_DEBUG` and
/// `XDG_RUNTIME_DIR` for the debug server), null when opened by `open`.
pub fn zoneEnv(w: *const Window) ?*const std.process.Environ.Map {
    return if (w.zone_env) |*m| m else null;
}

/// Starts the input method `env` names (`XMODIFIERS`' `@im=`, as
/// Xlib; `openFromEnv` passes the process's): its server looked for at
/// once, nothing waited for (`xim.zig`). None named: keys as they are.
/// The strings are copied.
pub fn setImEnv(w: *Window, env: xim_.Env) Error!void {
    if (w.orphaned) return;
    try w.xim.start(w.imCtx(), env);
    w.imRepeat();
}

/// Says where the app's caret is (pixels), for input methods, or null
/// when nothing takes text (Wayland's `setTextInput`): with the keyboard
/// focus, keys go through the input method, its windows placed there.
pub fn setTextInput(w: *Window, area: ?Event.Area) Error!void {
    if (w.orphaned or w.retired) return;
    w.text_area = area;
    try w.xim.want(w.imCtx(), area, w.activated);
    try w.dbusWant();
    w.imRepeat();
}

/// #937: XIM started from `openFromEnv`'s environment (kept in
/// `zone_env`), for every window: no D-Bus input method, or one that
/// never got ready.
fn ximFromEnv(w: *Window) Error!void {
    const env = if (w.zone_env) |*m| m else return;
    try w.setImEnv(.{ .modifiers = env.get("XMODIFIERS"), .lc_all = env.get("LC_ALL"), .lc_ctype = env.get("LC_CTYPE"), .lang = env.get("LANG") });
    // Retired: no IM of its own, its server and locale kept for the rest.
    if (w.retired) w.xim.stop(w.imCtx());
    var it = w.each();
    while (it.next()) |x| if (x != w) x.xim.startLike(x.imCtx(), &w.xim) catch {};
}

/// #937: the caret, the focus and the window's place on the root as the
/// D-Bus input method takes them (its caret is the root's); the place
/// asked while unknown.
fn dbusWant(w: *Window) Error!void {
    const top = w.firstWindow();
    const im = if (top.dbus_im) |*m| m else return;
    try im.want(w.dbusCtx(), w.text_area, w.activated and !w.retired, w.origin);
    if (w.origin == null and w.wantsOrigin() and !w.asking(.origin)) try w.askPlace();
}

/// #937: the D-Bus input method wants this window's place on the root.
fn wantsOrigin(w: *const Window) bool {
    return w.firstWindow().dbus_im != null and w.activated and w.text_area != null and !w.origin_failed;
}

fn dbusCtx(w: *Window) InputMethod.Ctx {
    return .{ .now = Connection.now(), .owner = w, .local = imLocal, .push = imPush };
}

/// #937: a key for the D-Bus input method, its keysym through the
/// keymap at the key's state: true when it has it.
fn dbusKey(w: *Window, b: *const [32]u8) Error!bool {
    const top = w.firstWindow();
    const im = if (top.dbus_im) |*m| m else return false;
    // No keymap yet: no keysym to give it, the key the app's.
    if (!im.focused() or top.keys.keymap == null) return false;
    const state = card16(b, 28);
    const sym = top.keys.keysymOf(b[1] - 8, @truncate(state), (state >> 13) & 3);
    return im.key(w.dbusCtx(), .{ .sym = sym, .code = b[1], .state = state, .release = b[0] & 0x7f == 3, .time = card32(b, 4), .raw = b.* });
}

/// What the input method's calls need of the window (tests call it too).
pub fn imCtx(w: *Window) xim_.Ctx {
    return .{ .conn = w.conn, .root = w.root, .window = w.window, .atoms = &w.atoms, .now = Connection.now(), .event_seq = w.firstWindow().event_seq, .owner = w, .local = imLocal, .push = imPush };
}

/// A key the input method gave back, or kept from it: handled as the
/// server's (on the window or one of its popups).
fn imLocal(owner: *anyopaque, b: *const [32]u8) void {
    const w: *Window = @ptrCast(@alignCast(owner));
    if (w.inputOffset(card32(b, 12)) == null) return;
    // Its own modifiers for it, late as it may come; the keyboard's
    // (XKB's StateNotify, the latest key's) back after it.
    // Nor its time: the latest input's stays (a press since).
    const top = w.firstWindow();
    const mods = top.keys.mods;
    const group = top.keys.group;
    const time = top.input_time;
    w.keyEvent(b, b[0] & 0x7f == 2);
    top.keys.mods = mods;
    top.keys.group = group;
    top.input_time = time;
}

fn imPush(owner: *anyopaque, e: Event) void {
    const w: *Window = @ptrCast(@alignCast(owner));
    w.push(e);
}

/// zui's key repeat off while keys go through the input method (the
/// server's repeats go through it), back once they don't.
fn imRepeat(self: *Window) void {
    const w = self.firstWindow();
    var focused = false;
    var it = w.each();
    while (it.next()) |x| focused = focused or x.xim.focused();
    if (w.dbus_im) |*im| focused = focused or im.focused();
    if (focused == w.xim_repeat) return;
    w.xim_repeat = focused;
    w.applyRepeat();
}

/// Puts `text` on the clipboard (plain text): the window owns CLIPBOARD
/// from the latest input's time and answers pastes (`selection.zig`).
/// False when it stays in the window: before any input (logged).
pub fn setClipboard(self: *Window, text: []const u8) Error!bool {
    if (self.orphaned) return false;
    const w = self.firstWindow();
    return copyText(&w.clipboard, w.selCtx(), text);
}

fn copyText(s: *selection.Selection, cx: selection.Ctx, text: []const u8) Error!bool {
    return s.copy(cx, &.{.{ .mime = formats.text, .data = text }}) catch |err| switch (err) {
        error.InvalidFormat => unreachable, // formats.text is valid
        else => |e| e,
    };
}

/// What the selections' calls need of the first window, whose XID owns
/// them and whose properties pastes are read into (#929: every window's
/// copies and pastes are its).
fn selCtx(w: *Window) selection.Ctx {
    return .{ .conn = w.conn, .window = w.window, .root = w.root, .names = &w.names, .atoms = &w.atoms, .scratch = w.scratch, .time = w.input_time, .now = Connection.now(), .answers = .{ &w.clipboard.transfers, &w.primary.transfers, &w.dnd.transfers } };
}

/// The clipboard's text, in a new allocation; null when it holds none,
/// and while another client's text is read (the first call starts it; a
/// `paste` event says it is in, then this returns it).
pub fn readClipboard(self: *Window, gpa: std.mem.Allocator) Error!?[]u8 {
    if (self.orphaned) return null;
    const w = self.firstWindow();
    const d = try w.clipboard.paste(w.selCtx(), gpa, &.{formats.text});
    self.awaitPaste(0);
    return if (d) |x| x.data else null;
}

/// Puts the same thing on the clipboard in several formats (`items`:
/// MIME type and bytes each, copied), as `setClipboard`.
pub fn setClipboardData(self: *Window, items: []const formats.Item) (Error || formats.Error)!bool {
    if (self.orphaned) return false;
    const w = self.firstWindow();
    return w.clipboard.copy(w.selCtx(), items);
}

/// The clipboard's data in the first of `wanted` (best first; plain
/// text's names stand for each other) it has, in a new allocation; null
/// when it has none of them, and while another client's is read (a
/// `paste` event says it is in). Asking for another type while one is
/// read gives null until that read is in.
pub fn readClipboardData(self: *Window, gpa: std.mem.Allocator, wanted: []const []const u8) Error!?formats.Data {
    if (self.orphaned) return null;
    const w = self.firstWindow();
    const d = try w.clipboard.paste(w.selCtx(), gpa, wanted);
    self.awaitPaste(0);
    return d;
}

/// Makes `text` the primary selection (PRIMARY), as `setClipboard`.
pub fn setPrimary(self: *Window, text: []const u8) Error!bool {
    if (self.orphaned) return false;
    const w = self.firstWindow();
    return copyText(&w.primary, w.selCtx(), text);
}

/// The primary selection's text, as `readClipboard`.
pub fn readPrimary(self: *Window, gpa: std.mem.Allocator) Error!?[]u8 {
    if (self.orphaned) return null;
    const w = self.firstWindow();
    const d = try w.primary.paste(w.selCtx(), gpa, &.{formats.text});
    self.awaitPaste(1);
    return if (d) |x| x.data else null;
}

/// The selections' deadlines and owed chunks, then a `paste` event for
/// each read finished; true when one was.
fn tickSelections(w: *Window) Error!bool {
    const cx = w.selCtx();
    try w.clipboard.tick(cx);
    try w.primary.tick(cx);
    return w.announce();
}

fn announce(w: *Window) bool {
    const done = [2]bool{ w.clipboard.announce(), w.primary.announce() };
    if (!done[0] and !done[1]) return false;
    // To each window waiting on a read finished (#929, #940 review),
    // once; none: the focused, else the first still heard (never a
    // retired first's queue).
    var told = false;
    var it = w.each();
    while (it.next()) |x| {
        const asked = for (done, &w.paste_to) |d, *list| {
            if (d and std.mem.indexOfScalar(?*Window, list, x) != null) break true;
        } else false;
        if (!asked) continue;
        x.push(.paste);
        told = true;
    }
    for (done, &w.paste_to) |d, *list| if (d) {
        list.* = @splat(null);
    };
    if (!told) {
        it = w.each();
        if (w.focus_on orelse it.next()) |t| t.push(.paste);
    }
    return true;
}

// #933: drag and drop (XDND).

/// A drag from another client over one of the app's windows.
const DndIn = struct {
    /// The source's window (0: none), the version spoken, the XID it
    /// named as target, the window that is.
    source: u32 = 0,
    version: u32 = 0,
    xid: u32 = 0,
    on: ?*Window = null,
    /// What it offers zui takes; its XdndTypeList on its way.
    kinds: xdnd.Kinds = .{},
    types_seq: u64 = 0,
    /// Its last position on the root; its place in the window answered
    /// once; the TranslateCoordinates on its way, another owed after it.
    root: [2]u16 = .{ 0, 0 },
    placed: bool = false,
    translate_seq: u64 = 0,
    translate_owed: bool = false,
    /// Where it is in `on` (pixels), its `drag_enter` pushed, what the
    /// app takes it as.
    at: Event.Point = .{ .x = 0, .y = 0 },
    entered: bool = false,
    accepted: ?Taken = null,
    /// Dropped: its data being read through XdndSelection.
    dropped: bool = false,
    /// The pointer's ungrab Enter came: over by then without a drop
    /// (0: none).
    ungrab_deadline: i64 = 0,
};

/// What a drop is read as: the type asked, Latin-1 to widen, the kind
/// the app gets (`event.dropKind`'s).
const Taken = struct { atom: u32, latin1: bool, kind: []const u8 };

/// A drop read and not yet taken by the app (`dropData`).
const Drop = struct { kind: []const u8, data: []u8, to: *Window };

/// The app's drag out (`startDrag`).
const DndOut = struct {
    /// The window it started from (null: none going), what it allows,
    /// the button held.
    from: ?*Window = null,
    actions: Event.DragActions = .{},
    button: u32 = 0,
    /// The pointer on the root, its time and the modifiers held; where
    /// the target was last found (its Positions' point).
    root: [2]i32 = .{ 0, 0 },
    found_root: [2]i32 = .{ 0, 0 },
    time: u32 = 0,
    mods: Mods = .{},
    /// The look for the window under the pointer, one at a time; the
    /// pointer moved since it began.
    walk: Walk = .{},
    walk_owed: bool = false,
    /// What it's over, its Enter (or `drag_enter`) sent.
    target: Target = .none,
    entered: bool = false,
    /// An XdndPosition waiting for its XdndStatus (until `deadline`), and
    /// one owed after it; what the last Status said.
    status_owed: bool = false,
    position_owed: bool = false,
    deadline: i64 = 0,
    accepted: bool = false,
    action: u32 = 0,
    /// The kind one of the app's windows takes it as (`acceptDrag`).
    own_kind: ?[]const u8 = null,
    /// The button let go; XdndDrop sent (XdndFinished waited for until
    /// `deadline`).
    released: bool = false,
    dropped: bool = false,
    /// The keyboard grabbed for it (Escape, wherever the focus is), its
    /// GrabKeyboard's answer on its way.
    keyboard: bool = false,
    keyboard_seq: u64 = 0,
};

const Target = union(enum) {
    none,
    /// One of the app's windows, at a point in it.
    ours: struct { w: *Window, at: Event.Point },
    /// Another client's aware window (`xid`), its messages to `dest`
    /// (its proxy, else itself), at `version`.
    peer: struct { xid: u32, dest: u32, version: u32 },
};

/// One step of the look for a drag out's target: `window` asked where
/// the pointer is in it and its child there, its XdndAware and XdndProxy
/// (`seqs`, `left` of them on their way); `proxy_for`: `window` is that
/// window's proxy, its own XdndAware kept.
const Walk = struct {
    window: u32 = 0,
    depth: u8 = 0,
    root: [2]i32 = .{ 0, 0 },
    seqs: [3]u64 = @splat(0),
    left: u8 = 0,
    ours: ?*Window = null,
    child: u32 = 0,
    at: [2]i16 = .{ 0, 0 },
    aware: ?u32 = null,
    proxy: ?u32 = null,
    proxy_for: u32 = 0,
    own_aware: ?u32 = null,
    failed: bool = false,
    /// The root's XdndProxy (a desktop's), the target when nothing aware
    /// is under the pointer (0: none, or tried).
    root_proxy: u32 = 0,
};

/// Tells the client dragging over the window whether its drop would be
/// taken, and as what kind (`text/uri-list`, `text/plain`, `image/png`,
/// `image/jpeg`; null: not here): a fresh XdndStatus when it changes.
/// Only the window the drag is over says.
pub fn acceptDrag(self: *Window, kind: ?[]const u8) Error!void {
    if (self.orphaned) return;
    const top = self.firstWindow();
    const out = &top.dnd_out;
    if (out.from != null and out.target == .ours and out.target.ours.w == self) {
        // Kept across frames: the kind's own name, not the caller's slice.
        const k = event.dropKind(kind orelse "");
        out.own_kind = if (k.len == 0) null else k;
        top.dndShowCursor();
        const owed = out.status_owed;
        out.status_owed = false;
        if (owed and out.released) try top.dndDecide();
        return;
    }
    const in = &top.dnd_in;
    if (in.on != self or in.source == 0 or in.dropped) return;
    const taken = if (kind) |k| in.kinds.typeFor(k) else null;
    const was: u32 = if (in.accepted) |a| a.atom else 0;
    const now: u32 = if (taken) |t| t.atom else 0;
    if (was == now) return;
    in.accepted = if (taken) |t| .{ .atom = t.atom, .latin1 = t.latin1, .kind = t.kind } else null;
    if (in.placed) try owedOk(top.dndStatusTo(in.source, in.xid, in.entered and in.accepted != null));
}

/// The oldest drop on the window by another client (or another of the
/// app's windows) the app hasn't taken (`takeDrop`), once its `drop`
/// event came.
pub fn dropData(self: *Window) ?event.Dropped {
    if (self.orphaned) return null;
    const top = self.firstWindow();
    for (top.drops[0..top.drops_len]) |d| if (d.to == self) return .{ .kind = d.kind, .data = d.data };
    return null;
}

/// Forgets the oldest drop on the window: the app has it.
pub fn takeDrop(self: *Window) void {
    if (self.orphaned) return;
    const top = self.firstWindow();
    for (top.drops[0..top.drops_len], 0..) |d, i| if (d.to == self) return top.dropDrop(i);
}

/// Hands a drag to other clients (XDND), from the button press held:
/// `items` its formats, `actions` what they may do with it. How it
/// ends comes as a `drag_end` event; brought back over the app's windows
/// it comes as a drag there. False, nothing sent, with no button held.
pub fn startDrag(self: *Window, items: []const formats.Item, actions: Event.DragActions, icon: ?Bitmap) (Error || formats.Error)!bool {
    // ponytail: no drag icon (an ARGB override-redirect window of type
    // _NET_WM_WINDOW_TYPE_DND, its input shaped away); the cursor shows
    // the drag. Add it with SHAPE when an app needs the picture.
    _ = icon;
    if (self.orphaned or self.gone or self.retired) return false;
    const top = self.firstWindow();
    const press = self.press orelse {
        log.info("drag and drop: a drag out needs a button held (the X server's implicit grab)", .{});
        return false;
    };
    if (top.dnd_out.from != null) top.dndCancel();
    var cx = top.selCtx();
    cx.time = press.time;
    if (!(top.dnd.copy(cx, items) catch |e| switch (e) {
        error.Stalled => false,
        else => |x| return x,
    })) return false;
    top.dnd_out = .{ .from = self, .actions = actions, .button = press.button, .time = press.time, .root = .{ @intFromFloat(top.pointer_root[0]), @intFromFloat(top.pointer_root[1]) } };
    self.leave();
    self.setDndCursor(.no_drop);
    try owedOk(top.dndGrabKeyboard(self, press.time));
    try owedOk(top.dndLook());
    return true;
}

/// The keyboard grabbed for a drag out from `from` at `time` (owner
/// events: the app's windows hear their keys as ever), so Escape cancels
/// it wherever the focus is (GTK, Qt); not while a menu's grab holds it.
fn dndGrabKeyboard(top: *Window, from: *Window, time: u32) Error!void {
    var it = top.everyWindow();
    while (it.next()) |x| if (x.grab_keyboard != .none) return;
    var buf: [16]u8 = undefined;
    top.dnd_out.keyboard_seq = try top.conn.send(grabKeyboard(&buf, from.window, time), &.{});
    top.dnd_out.keyboard = true;
}

/// Cancels the drag out, if one is going (Escape): no `drag_end` comes.
pub fn cancelDrag(self: *Window) void {
    if (self.orphaned) return;
    const top = self.firstWindow();
    if (top.dnd_out.from != null) top.dndCancel();
}

/// A drop kept for the app, the oldest going when they're full.
fn keepDrop(top: *Window, to: *Window, kind: []const u8, data: []u8) void {
    if (top.drops_len == top.drops.len) top.dropDrop(0);
    top.drops[top.drops_len] = .{ .kind = kind, .data = data, .to = to };
    top.drops_len += 1;
}

fn dropDrop(top: *Window, i: usize) void {
    top.gpa.free(top.drops[i].data);
    std.mem.copyForwards(Drop, top.drops[i .. top.drops_len - 1], top.drops[i + 1 .. top.drops_len]);
    top.drops_len -= 1;
}

/// Sends an XDND message to `dest` (its window field `window`). The
/// out buffer's limit is passed by a message's size at most: a peer
/// waits for each (a Status, a Finished), and each answers one of its
/// own or the user's moves, so they never pile up.
fn dndSend(top: *Window, dest: u32, window: u32, @"type": u32, data: [5]u32) Error!void {
    var buf: [44]u8 = undefined;
    const limit = top.conn.out_limit;
    top.conn.out_limit = @max(limit, top.conn.queued() + buf.len);
    defer top.conn.out_limit = limit;
    _ = try top.conn.send(xdnd.message(&buf, dest, window, @"type", data), &.{});
}

/// XdndStatus to `source` from our window `xid`: taken (as a copy) or
/// not; positions wanted all the time (no rectangle).
fn dndStatusTo(top: *Window, source: u32, xid: u32, accept: bool) Error!void {
    try top.dndSend(source, source, top.atoms.xdnd_status, .{ xid, @as(u32, 2) | @intFromBool(accept), 0, 0, if (accept) top.atoms.xdnd_action_copy else 0 });
}

fn dndFinishedTo(top: *Window, source: u32, xid: u32, accept: bool) Error!void {
    try top.dndSend(source, source, top.atoms.xdnd_finished, .{ xid, @intFromBool(accept), if (accept) top.atoms.xdnd_action_copy else 0, 0, 0 });
}

/// An XDND message (the first window's).
fn dndMessage(top: *Window, m: xdnd.Message) Error!void {
    switch (m) {
        .enter => |e| try top.dndEnter(e),
        .position => |pos| try top.dndPosition(pos),
        .leave => |l| {
            const in = &top.dnd_in;
            if (l.source != 0 and l.source == in.source and l.target == in.xid and !in.dropped) top.dndInEnd();
        },
        .drop => |d| try top.dndDrop(d),
        .status => |s| try top.dndStatus(s),
        .finished => |f| {
            const out = &top.dnd_out;
            if (out.from == null or !out.dropped or f.to != top.window) return;
            const peer = if (out.target == .peer) out.target.peer else return;
            if (f.target != peer.xid and f.target != peer.dest) return;
            top.dndEnd(xdnd.ending(peer.version, f, out.action, out.actions, &top.atoms));
        },
    }
}

/// XdndEnter: a drag from `e.source` over one of our windows (a version
/// before 3 not followed; while a drop is read, another drag isn't).
fn dndEnter(top: *Window, e: xdnd.Enter) Error!void {
    const t = top.ownerOf(e.target, false) orelse return;
    if (e.source == 0 or e.source == top.window) return;
    if (e.version < xdnd.min_version) {
        if (!top.dnd_logged) log.info("drag and drop: a drag of XDND version {d} not followed (3 or later)", .{e.version});
        top.dnd_logged = true;
        return;
    }
    if (top.dnd_in.dropped) return;
    if (top.dnd_in.source != 0) top.dndInEnd();
    top.dnd_in = .{ .source = e.source, .version = @min(e.version, xdnd.version), .xid = e.target, .on = t, .kinds = .of(&e.types, &top.atoms) };
    if (!e.more) return;
    var buf: [24]u8 = undefined;
    top.dnd_in.types_seq = top.conn.send(wire.getProperty(&buf, e.source, top.atoms.xdnd_type_list, p.atom, xdnd.max_types), &.{}) catch |x| switch (x) {
        // Its list unread: its first three types stand.
        error.Stalled, error.OutOfMemory => 0,
        else => |y| return y,
    };
}

/// XdndPosition: where the drag is (its place in the window asked, one
/// at a time, the latest kept); one from a drag we don't follow refused.
fn dndPosition(top: *Window, pos: xdnd.Position) Error!void {
    if (pos.source == 0) return;
    _ = top.ownerOf(pos.target, false) orelse return;
    const in = &top.dnd_in;
    if (pos.source != in.source or pos.target != in.xid or in.dropped) {
        if (top.conn.fits(44)) try owedOk(top.dndStatusTo(pos.source, pos.target, false));
        return;
    }
    in.root = .{ pos.x, pos.y };
    in.ungrab_deadline = 0; // the source is at it still
    if (in.translate_seq != 0) {
        in.translate_owed = true;
        return;
    }
    try owedOk(top.dndTranslate());
}

fn dndTranslate(top: *Window) Error!void {
    const in = &top.dnd_in;
    in.translate_owed = true;
    var buf: [16]u8 = undefined;
    in.translate_seq = try top.conn.send(xdnd.translate(&buf, top.root, in.xid, in.root[0], in.root[1]), &.{});
    in.translate_owed = false;
}

/// The drag's place in its window, or its types, came: its `drag_enter`
/// once both are in (only when it offers something zui takes), a motion
/// after; the Status it's owed.
fn dndInPlaced(top: *Window) Error!void {
    const in = &top.dnd_in;
    // Its types (asked first) are in by its place's answer.
    if (!in.placed) return;
    const on = in.on orelse return;
    if (!in.entered and in.kinds.any()) {
        in.entered = true;
        on.push(.{ .drag_enter = in.kinds.enter(in.at.x, in.at.y) });
    } else if (in.entered) on.push(.{ .drag_motion = in.at });
    try owedOk(top.dndStatusTo(in.source, in.xid, in.entered and in.accepted != null));
}

/// The drag over us ended (left, cancelled, its drop done): a leave
/// when the window heard it come.
fn dndInEnd(top: *Window) void {
    const in = &top.dnd_in;
    if (in.entered) if (in.on) |on| on.push(.drag_leave);
    in.* = .{};
}

/// XdndDrop: taken, its data read as the type the app took it as at
/// the drop's time; else refused at once.
fn dndDrop(top: *Window, d: xdnd.Drop) Error!void {
    const in = &top.dnd_in;
    if (d.source == 0 or d.source != in.source or d.target != in.xid or in.dropped) return;
    const acc = in.accepted orelse return top.dndRefuse();
    if (!in.entered or in.on == null) return top.dndRefuse();
    var cx = top.selCtx();
    cx.time = d.time;
    if (!try top.dnd.readAs(cx, acc.atom, acc.latin1)) return top.dndRefuse();
    in.dropped = true;
}

/// The drop not taken: a leave, XdndFinished saying so.
fn dndRefuse(top: *Window) Error!void {
    const source = top.dnd_in.source;
    const xid = top.dnd_in.xid;
    top.dndInEnd();
    try owedOk(top.dndFinishedTo(source, xid, false));
}

/// A drop's read finished: the drop for the window (its data kept for
/// `dropData`), XdndFinished.
fn dndRead(top: *Window) Error!void {
    const r = top.dnd.takeRead() orelse return;
    const in = &top.dnd_in;
    if (!in.dropped) {
        if (r.ok) top.gpa.free(r.data);
        return;
    }
    const on = in.on orelse {
        if (r.ok) top.gpa.free(r.data);
        return top.dndRefuse();
    };
    if (!r.ok) return top.dndRefuse();
    top.keepDrop(on, in.accepted.?.kind, r.data);
    on.push(.{ .drop = in.at });
    const source = in.source;
    const xid = in.xid;
    in.* = .{};
    try owedOk(top.dndFinishedTo(source, xid, true));
}

/// A reply (null: an error) to one of XDND's questions; false when it
/// isn't one.
fn dndReply(top: *Window, seq: u64, bytes: ?[]const u8) Error!bool {
    const in = &top.dnd_in;
    if (seq != 0 and seq == in.types_seq) {
        in.types_seq = 0;
        var list: [xdnd.max_types]u32 = undefined;
        // An XdndTypeList replaces the Enter's three; none (or another
        // type) leaves them.
        if (bytes) |b| if (wire.propertyValue(b)) |v| {
            if (v.type == p.atom and v.format == 32) in.kinds = .of(xdnd.typeList(v, &list), &top.atoms);
        } else |_| {};
        try top.dndInPlaced();
        return true;
    }
    if (seq != 0 and seq == in.translate_seq) {
        in.translate_seq = 0;
        const r = if (bytes) |b| xdnd.translated(b) else null;
        if (r) |at| {
            in.at = .{ .x = @floatFromInt(at.x), .y = @floatFromInt(at.y) };
            in.placed = true;
            try top.dndInPlaced();
        } else if (in.source != 0) {
            // Its place unknown (an error, another screen): its Position
            // still answered, refused.
            try owedOk(top.dndStatusTo(in.source, in.xid, false));
        }
        if (in.translate_owed and in.source != 0) try owedOk(top.dndTranslate());
        return true;
    }
    if (seq != 0 and seq == top.dnd_out.keyboard_seq) {
        top.dnd_out.keyboard_seq = 0;
        // Refused (another client's grab): Escape where the focus is.
        if (bytes == null or bytes.?[1] != 0) top.dnd_out.keyboard = false;
        return true;
    }
    const walk = &top.dnd_out.walk;
    const i = for (walk.seqs[0..walk.left], 0..) |s, k| {
        if (s != 0 and s == seq) break k;
    } else return false;
    walk.seqs[i] = 0;
    if (bytes) |b| switch (i) {
        0 => if (walk.proxy_for != 0) {
            walk.proxy = if (wire.propertyValue(b)) |v| xdnd.proxyOf(v) else |_| null;
        } else if (xdnd.translated(b)) |r| {
            walk.child = r.child;
            walk.at = .{ r.x, r.y };
        } else {
            walk.failed = true;
        },
        1 => walk.aware = if (wire.propertyValue(b)) |v| xdnd.awareVersion(v) else |_| null,
        else => walk.proxy = if (wire.propertyValue(b)) |v| xdnd.proxyOf(v) else |_| null,
    } else if (i == 0 and walk.proxy_for == 0) walk.failed = true;
    for (walk.seqs[0..walk.left]) |s| if (s != 0) return true;
    try owedOk(top.dndStep());
    return true;
}

/// Starts looking for the window under the pointer (a drag out's
/// target), unless a look goes on: one owed after it then.
fn dndLook(top: *Window) Error!void {
    const out = &top.dnd_out;
    // Dropped: the target is decided.
    if (out.from == null or out.dropped) return;
    if (out.walk.left != 0) {
        out.walk_owed = true;
        return;
    }
    out.walk = .{ .window = top.root, .root = out.root };
    out.walk_owed = true;
    if (!top.conn.fits(16 + 24)) return;
    var buf: [16]u8 = undefined;
    out.walk.seqs[0] = try top.conn.send(xdnd.translate(&buf, top.root, top.root, out.root[0], out.root[1]), &.{});
    // The root's XdndProxy too (a desktop's): the target over nothing
    // else.
    var b24: [24]u8 = undefined;
    out.walk.seqs[2] = try top.conn.send(wire.getProperty(&b24, top.root, top.atoms.xdnd_proxy, p.window, 1), &.{});
    out.walk.left = 3;
    out.walk_owed = false;
}

/// Asks of window `c` (a step down): where the pointer is in it and its
/// child there; another client's also its XdndAware and XdndProxy.
fn dndAsk(top: *Window, c: u32) Error!void {
    const walk = &top.dnd_out.walk;
    const ours = top.ownerOf(c, false);
    const root = walk.root;
    walk.* = .{ .window = c, .depth = walk.depth + 1, .root = root, .ours = ours, .root_proxy = walk.root_proxy };
    if (!top.conn.fits(16 + 2 * 24)) {
        walk.* = .{};
        top.dnd_out.walk_owed = true;
        return;
    }
    var b16: [16]u8 = undefined;
    walk.seqs[0] = try top.conn.send(xdnd.translate(&b16, top.root, c, root[0], root[1]), &.{});
    walk.left = 1;
    if (ours != null) return;
    var b24: [24]u8 = undefined;
    walk.seqs[1] = try top.conn.send(wire.getProperty(&b24, c, top.atoms.xdnd_aware, p.atom, 1), &.{});
    walk.seqs[2] = try top.conn.send(wire.getProperty(&b24, c, top.atoms.xdnd_proxy, p.window, 1), &.{});
    walk.left = 3;
}

/// A step of the look answered: down to the child, to the proxy, or the
/// target found (XDND § Finding the target: the first aware window from
/// the top, its XdndProxy if that names itself too).
fn dndStep(top: *Window) Error!void {
    const out = &top.dnd_out;
    const walk = out.walk;
    out.walk.left = 0;
    if (out.from == null or out.dropped) return;
    if (walk.failed) return top.dndFound(.none, walk);
    if (walk.proxy_for != 0) {
        // The proxy names itself and is aware: messages to it.
        if (walk.proxy == walk.window) if (walk.aware) |v| if (v >= xdnd.min_version) {
            return top.dndFound(.{ .peer = .{ .xid = walk.proxy_for, .dest = walk.window, .version = @min(v, xdnd.version) } }, walk);
        };
        if (walk.own_aware) |v| if (v >= xdnd.min_version) {
            return top.dndFound(.{ .peer = .{ .xid = walk.proxy_for, .dest = walk.proxy_for, .version = @min(v, xdnd.version) } }, walk);
        };
        return top.dndDown(walk.child, walk);
    }
    if (walk.window == top.root) {
        var next = walk;
        next.root_proxy = if (walk.proxy) |px| if (px != top.root) px else 0 else 0;
        return top.dndDown(walk.child, next);
    }
    if (walk.ours) |w| return top.dndFound(.{ .ours = .{ .w = w, .at = .{ .x = @floatFromInt(walk.at[0]), .y = @floatFromInt(walk.at[1]) } } }, walk);
    if (walk.proxy) |px| if (px != walk.window) return top.dndProxyStep(px, walk.window, walk.aware, walk);
    if (walk.aware) |v| if (v >= xdnd.min_version) {
        return top.dndFound(.{ .peer = .{ .xid = walk.window, .dest = walk.window, .version = @min(v, xdnd.version) } }, walk);
    };
    return top.dndDown(walk.child, walk);
}

fn dndDown(top: *Window, child: u32, walk: Walk) Error!void {
    if (child == 0 or walk.depth >= xdnd.max_depth) {
        // Nothing aware under the pointer: the root's proxy, as Qt.
        if (walk.root_proxy != 0) {
            var last = walk;
            last.child = 0;
            last.root_proxy = 0;
            return top.dndProxyStep(walk.root_proxy, top.root, null, last);
        }
        return top.dndFound(.none, walk);
    }
    try top.dndAsk(child);
}

/// Asks of `px`, window `of`'s XdndProxy (its own XdndAware `aware`
/// kept), its own XdndProxy and XdndAware: whether it names itself.
fn dndProxyStep(top: *Window, px: u32, of: u32, aware: ?u32, walk: Walk) Error!void {
    const out = &top.dnd_out;
    if (!top.conn.fits(2 * 24)) {
        out.walk_owed = true;
        return;
    }
    var b24: [24]u8 = undefined;
    out.walk = .{ .window = px, .depth = walk.depth, .root = walk.root, .proxy_for = of, .own_aware = aware, .child = walk.child, .at = walk.at, .root_proxy = walk.root_proxy };
    out.walk.seqs[0] = try top.conn.send(wire.getProperty(&b24, px, top.atoms.xdnd_proxy, p.window, 1), &.{});
    out.walk.seqs[1] = try top.conn.send(wire.getProperty(&b24, px, top.atoms.xdnd_aware, p.atom, 1), &.{});
    out.walk.left = 2;
}

/// The window under the pointer found: a Leave to the one before, an
/// Enter to this one, its position.
fn dndFound(top: *Window, t: Target, walk: Walk) Error!void {
    const out = &top.dnd_out;
    if (out.dropped) return;
    // Its Positions say the point it was found at; the pointer's latest
    // (`out.root`) is the next look's.
    out.found_root = walk.root;
    const same = switch (t) {
        .none => out.target == .none,
        .ours => |o| out.target == .ours and out.target.ours.w == o.w,
        .peer => |pr| out.target == .peer and out.target.peer.xid == pr.xid and out.target.peer.dest == pr.dest,
    };
    if (!same) {
        try top.dndLeaveTarget();
        out.target = t;
        try top.dndEnterTarget();
    } else if (t == .ours) {
        out.target = t;
        t.ours.w.push(.{ .drag_motion = t.ours.at });
    }
    if (out.target == .peer) try top.dndPositionOut();
    if (out.walk_owed) {
        out.walk_owed = false;
        return top.dndLook();
    }
    // The look at the release's point done: the drop.
    if (out.released) try top.dndDecide();
}

/// What the drag out offers, as one of our windows hears it.
fn dndKinds(top: *const Window, x: f32, y: f32) Event.DragEnter {
    var e: Event.DragEnter = .{ .x = x, .y = y };
    const items = top.dnd.items orelse return e;
    for (items.list) |it| {
        const k = event.dropKind(it.mime);
        if (std.mem.eql(u8, k, "text/plain")) e.text = true;
        if (std.mem.eql(u8, k, "text/uri-list")) e.uris = true;
        if (std.mem.eql(u8, k, "image/png")) e.png = true;
        if (std.mem.eql(u8, k, "image/jpeg")) e.jpeg = true;
    }
    return e;
}

fn dndEnterTarget(top: *Window) Error!void {
    const out = &top.dnd_out;
    out.accepted = false;
    out.action = 0;
    out.status_owed = false;
    out.position_owed = false;
    out.own_kind = null;
    switch (out.target) {
        .none => {},
        .ours => |o| {
            var e = top.dndKinds(o.at.x, o.at.y);
            e.own = true; // review of #795: one of the app's windows
            o.w.push(.{ .drag_enter = e });
            // #949 review: its frame says whether it takes it
            // (`acceptDrag`): a drop waits for that, or the Status time.
            out.status_owed = true;
            out.deadline = Connection.now() + top.dnd_status_ms;
        },
        .peer => |pr| {
            var list: [selection.max_targets]u32 = undefined;
            const types = top.dnd.targetList(top.selCtx(), &list, false);
            // Its properties and its Enter go together, never half
            // (passing the limit by these few bytes, as `dndSend`).
            const limit = top.conn.out_limit;
            top.conn.out_limit = @max(limit, top.conn.queued() + 3 * 32 + 4 * list.len + 16 + 44);
            defer top.conn.out_limit = limit;
            const more = types.len > 3;
            if (more) try top.changeProperty(top.atoms.xdnd_type_list, p.atom, 32, std.mem.sliceAsBytes(types));
            if (out.actions.ask) {
                const acts = [_]u32{ top.atoms.xdnd_action_copy, top.atoms.xdnd_action_move };
                try top.changeProperty(top.atoms.xdnd_action_list, p.atom, 32, std.mem.sliceAsBytes(&acts));
                try top.changeProperty(top.atoms.xdnd_action_description, p.string, 8, "Copy\x00Move\x00");
            }
            var first: [3]u32 = @splat(0);
            for (types[0..@min(3, types.len)], 0..) |x, i| first[i] = x;
            try top.dndSend(pr.dest, pr.xid, top.atoms.xdnd_enter, .{ top.window, pr.version << 24 | @intFromBool(more), first[0], first[1], first[2] });
        },
    }
    out.entered = out.target != .none;
    top.dndShowCursor();
}

fn dndLeaveTarget(top: *Window) Error!void {
    const out = &top.dnd_out;
    defer out.entered = false;
    if (!out.entered) return;
    switch (out.target) {
        .none => {},
        .ours => |o| o.w.push(.drag_leave),
        .peer => |pr| try top.dndSend(pr.dest, pr.xid, top.atoms.xdnd_leave, .{ top.window, 0, 0, 0, 0 }),
    }
}

/// XdndPosition to the target (one waiting for its Status at a time).
fn dndPositionOut(top: *Window) Error!void {
    const out = &top.dnd_out;
    const pr = if (out.target == .peer) out.target.peer else return;
    if (out.status_owed) {
        out.position_owed = true;
        return;
    }
    const act = xdnd.actionAtom(xdnd.chooseAction(out.actions, out.mods), &top.atoms);
    try top.dndSend(pr.dest, pr.xid, top.atoms.xdnd_position, .{ top.window, 0, xdnd.packPoint(out.found_root[0], out.found_root[1]), out.time, act });
    out.status_owed = true;
    out.position_owed = false;
    out.deadline = Connection.now() + top.dnd_status_ms;
}

/// XdndStatus from the target.
fn dndStatus(top: *Window, s: xdnd.Status) Error!void {
    const out = &top.dnd_out;
    if (out.from == null or s.to != top.window or out.dropped) return;
    const pr = if (out.target == .peer) out.target.peer else return;
    if (s.target != pr.xid and s.target != pr.dest) return;
    out.status_owed = false;
    // Its action held to what the drag allows (`xdnd.allowedAction`):
    // none of it, not taken.
    const act = if (s.accept) xdnd.allowedAction(s.action, out.actions, &top.atoms) else null;
    out.accepted = act != null;
    out.action = if (act) |x| xdnd.actionAtom(x, &top.atoms) else 0;
    top.dndShowCursor();
    // A Position owed (the release's point) first; the drop after its
    // Status.
    if (out.position_owed) try top.dndPositionOut();
    if (out.released) try top.dndDecide();
}

/// The cursor over the window the drag came from: what the target says.
fn dndShowCursor(top: *Window) void {
    const out = &top.dnd_out;
    const from = out.from orelse return;
    const c: Cursor = switch (out.target) {
        .none => .no_drop,
        .ours => if (out.own_kind != null) .copy else .no_drop,
        .peer => if (!out.accepted) .no_drop else if (out.action == top.atoms.xdnd_action_move) .move else .copy,
    };
    from.setDndCursor(c);
}

fn setDndCursor(w: *Window, c: ?Cursor) void {
    w.dnd_cursor = c;
    owedOk(w.applyCursor()) catch {};
}

/// The pointer during a drag out (the window's implicit grab: its
/// motion and buttons are the drag's, not the app's).
fn dndPointer(top: *Window, motion_: bool, pressed: bool, detail: u32, root_x: f32, root_y: f32, time: u32, mods: u8) Error!void {
    const out = &top.dnd_out;
    // Let go: the release's point and time are the drop's.
    if (out.released) return;
    out.root = .{ @intFromFloat(@round(root_x)), @intFromFloat(@round(root_y)) };
    out.time = time;
    out.mods = top.keys.modsOf(mods);
    if (motion_) return top.dndLook();
    if (pressed or detail != out.button) return;
    out.released = true;
    // #949 review: the press it began from let go (`startDrag` reads it).
    if (out.from) |from| if (from.press) |held| if (held.button == detail) {
        from.press = null;
    };
    // A look on its way or owed, or the pointer moved since the last:
    // the drop waits for the look at the release's point (`dndFound`).
    if (out.walk.left != 0) {
        if (!std.meta.eql(out.walk.root, out.root)) out.walk_owed = true;
        return;
    }
    if (out.walk_owed) return;
    if (!std.meta.eql(out.root, out.found_root)) return top.dndLook();
    try top.dndDecide();
}

/// The button let go: dropped where the target took it, else refused.
fn dndDecide(top: *Window) Error!void {
    const out = &top.dnd_out;
    // Once, and only once the look at the release's point is done
    // (`dndFound` decides then): a Status of the old target meanwhile
    // doesn't drop on it.
    if (out.dropped or out.walk.left != 0 or out.walk_owed) return;
    if (top.dnd.items == null) return top.dndLost();
    switch (out.target) {
        .none => top.dndEnd(.cancelled),
        .ours => |o| {
            if (out.status_owed) return; // its frame's answer first, or its time
            const kind = out.own_kind orelse {
                o.w.push(.drag_leave);
                return top.dndEnd(.cancelled);
            };
            if (o.w != out.from.?) if (top.dnd.items) |items| if (items.pick(&.{kind})) |it| {
                const copy = top.gpa.dupe(u8, it.data) catch {
                    o.w.push(.drag_leave);
                    return top.dndEnd(.cancelled);
                };
                top.keepDrop(o.w, event.dropKind(kind), copy);
            };
            o.w.push(.{ .drop = o.at });
            top.dndEnd(if (out.actions.copy) .copy else .move);
        },
        .peer => |pr| {
            if (out.status_owed) return; // its Status first, or its time
            if (!out.accepted) {
                try owedOk(top.dndSend(pr.dest, pr.xid, top.atoms.xdnd_leave, .{ top.window, 0, 0, 0, 0 }));
                return top.dndEnd(.cancelled);
            }
            try owedOk(top.dndSend(pr.dest, pr.xid, top.atoms.xdnd_drop, .{ top.window, 0, out.time, 0, 0 }));
            out.dropped = true;
            out.deadline = Connection.now() + top.dnd_finish_ms;
        },
    }
}

/// The drag out ended: its window hears how.
fn dndEnd(top: *Window, outcome: Event.DragEnd) void {
    const from = top.dnd_out.from orelse return;
    from.push(.{ .drag_end = outcome });
    top.dndLetGo();
    from.setDndCursor(null);
}

/// The drag out cancelled (Escape, its window closed): a Leave to the
/// target, no `drag_end`.
fn dndCancel(top: *Window) void {
    owedOk(top.dndLeaveTarget()) catch {};
    const from = top.dnd_out.from;
    top.dndLetGo();
    if (from) |w| w.setDndCursor(null);
}

/// A drag out over: the keyboard let go, XdndSelection given up and its
/// copy dropped (no client reads the dragged data after: XDND trusts any
/// client sending a Finished, so this is as far as zui can hold it).
fn dndLetGo(top: *Window) void {
    // Both always go (passing the limit by their few bytes, as `dndSend`):
    // a keyboard left grabbed is the user's whole desktop.
    const limit = top.conn.out_limit;
    top.conn.out_limit = @max(limit, top.conn.queued() + 8 + 16);
    defer top.conn.out_limit = limit;
    if (top.dnd_out.keyboard) owedOk(top.releaseGrab(.grab_keyboard)) catch {};
    top.dnd.disown(top.selCtx()) catch {};
    top.dnd_out = .{};
}

/// XdndSelection lost mid-drag (another client took it): nothing left
/// to give, so the drag out ends, a Leave to its target unless dropped.
fn dndLost(top: *Window) void {
    const out = &top.dnd_out;
    if (out.from == null or top.dnd.items != null) return;
    log.info("drag and drop: another client took XdndSelection; the drag out is cancelled", .{});
    if (!out.dropped) owedOk(top.dndLeaveTarget()) catch {};
    top.dndEnd(.cancelled);
}

/// A peer's window gone (BadWindow on a message to it, no Status or
/// Finished to come): a drag out over it is over it no more (cancelled
/// once let go), a drag from it over the app's window over.
fn dndGone(top: *Window, xid: u32) void {
    if (xid == 0) return;
    const out = &top.dnd_out;
    if (out.from != null and out.target == .peer and (out.target.peer.dest == xid or out.target.peer.xid == xid)) {
        out.entered = false;
        if (out.released) return top.dndEnd(.cancelled);
        out.target = .none;
        out.status_owed = false;
        out.position_owed = false;
        out.accepted = false;
        out.action = 0;
        top.dndShowCursor();
    }
    if (top.dnd_in.source == xid and !top.dnd_in.dropped) top.dndInEnd();
}

/// XDND's deadlines (ms from `now`), for `wait`.
fn dndTimeout(top: *const Window, now: i64) ?i64 {
    const out = &top.dnd_out;
    var due: ?i64 = top.dnd.timeout(now);
    if (out.from != null and (out.status_owed or out.dropped)) due = @min(due orelse std.math.maxInt(i64), @max(0, out.deadline - now));
    const in = &top.dnd_in;
    if (in.ungrab_deadline != 0 and !in.dropped) due = @min(due orelse std.math.maxInt(i64), @max(0, in.ungrab_deadline - now));
    // A look or a place owed is sent by the next turn: owed for a reply
    // on its way, or for room (the socket's POLLOUT wakes `wait`).
    return due;
}

/// Each turn: the drop's read and its deadline, a drag out's Status or
/// Finished not come in time, a look or a place owed for room.
fn tickDnd(top: *Window) Error!void {
    try top.dnd.tick(top.selCtx());
    try top.dndRead();
    top.dndLost();
    const out = &top.dnd_out;
    const now = Connection.now();
    if (out.from != null and now >= out.deadline) {
        if (out.dropped) {
            top.dndEnd(.cancelled);
        } else if (out.status_owed) {
            out.status_owed = false;
            out.accepted = false;
            top.dndShowCursor();
            if (out.position_owed) try owedOk(top.dndPositionOut());
            if (out.released) try top.dndDecide();
        }
    }
    const in = &top.dnd_in;
    if (in.ungrab_deadline != 0 and !in.dropped and now >= in.ungrab_deadline) top.dndInEnd();
    if (out.walk_owed and out.walk.left == 0) try owedOk(top.dndLook());
    if (top.dnd_in.translate_owed and top.dnd_in.translate_seq == 0 and top.dnd_in.source != 0) try owedOk(top.dndTranslate());
}

/// The pointer came into `w` (`mode`: the crossing's): a drag from
/// another client over it is over, its source holding the pointer while
/// it drags (a source that died sends no XdndLeave). An ungrab's Enter
/// gives it `dnd_ungrab_ms`: GTK lets go of the pointer before it sends
/// its XdndDrop. A grab's (or one while grabbed) says nothing.
fn dndPointerIn(top: *Window, w: *Window, mode: u8) void {
    const in = &top.dnd_in;
    if (in.on != w or in.dropped) return;
    switch (mode) {
        notify_normal => top.dndInEnd(),
        notify_ungrab, xi_passive_ungrab => if (in.ungrab_deadline == 0) {
            in.ungrab_deadline = Connection.now() + top.dnd_ungrab_ms;
        },
        else => {},
    }
}

/// A window closing: the drag over it forgotten (a drop being read for
/// it refused when its read ends), its drops freed, a drag out it began
/// cancelled, one over it no longer.
fn dndForget(w: *Window) void {
    const top = w.firstWindow();
    if (top.dnd_in.on == w) {
        if (top.dnd_in.dropped) top.dnd_in.on = null else top.dnd_in = .{};
    }
    var i: usize = 0;
    while (i < top.drops_len) {
        if (top.drops[i].to == w) top.dropDrop(i) else i += 1;
    }
    const out = &top.dnd_out;
    if (out.from == w) {
        top.dndCancel();
    } else if (out.target == .ours and out.target.ours.w == w) {
        out.target = .none;
        out.entered = false;
    }
    if (out.walk.ours == w) out.walk.ours = null;
}

/// Arms the wall-clock timer for `at` (ns since 1970), or disarms it.
pub fn setWallTimer(w: *Window, at: ?i96) bool {
    if (w.orphaned) return false;
    return w.firstWindow().wall.arm(at);
}

/// What the wall-clock timer says.
pub fn takeWallTimer(w: *Window) wall_timer.Wake {
    if (w.orphaned) return .none;
    return w.firstWindow().wall.take();
}

/// Sets the title: WM_NAME and _NET_WM_NAME, cut on a character at
/// `max_title` bytes.
// ponytail: WM_NAME is UTF8_STRING, not the ICCCM's STRING or
// COMPOUND_TEXT: window managers from before EWMH show it as Latin-1.
pub fn setTitle(w: *Window, title: []const u8) Error!void {
    if (w.orphaned) return;
    var n = @min(title.len, max_title);
    while (n > 0 and n < title.len and title[n] & 0xc0 == 0x80) n -= 1;
    try w.changeProperty(p.wm_name, w.atoms.utf8_string, 8, title[0..n]);
    try w.changeProperty(w.atoms.net_wm_name, w.atoms.utf8_string, 8, title[0..n]);
}

/// Names the app (a reverse DNS id, as the desktop entry's): WM_CLASS,
/// its instance and class both the id. Set before the first frame, it
/// is there as the window maps (window managers read it then).
pub fn setAppId(w: *Window, id: []const u8) (Error || error{InvalidAppId})!void {
    if (!app_id.valid(id)) return error.InvalidAppId;
    var buf: [2 * (app_id.max_len + 1)]u8 = undefined;
    const class = std.fmt.bufPrint(&buf, "{s}\x00{s}\x00", .{ id, id }) catch unreachable;
    if (w.orphaned) return;
    try w.changeProperty(p.wm_class, p.string, 8, class);
    // The windows opened after take it too.
    const top = w.firstWindow();
    @memcpy(top.class[0..class.len], class);
    top.class_len = class.len;
}

/// Asks for a size in logical pixels (clamped to 1..`max_pixels`, then
/// times the scale): before the
/// window maps, the size it maps at (WM_NORMAL_HINTS' user size);
/// after, a ConfigureWindow the window manager may grant (its
/// ConfigureNotify says).
pub fn setSize(w: *Window, width: i32, height: i32) Error!void {
    if (w.orphaned) return;
    const lw = std.math.clamp(width, 1, max_pixels);
    const lh = std.math.clamp(height, 1, max_pixels);
    const cw = w.toPixels(lw);
    const ch = w.toPixels(lh);
    var buf: [20]u8 = undefined;
    var r = wire.Writer.begin(&buf, 12, 0); // ConfigureWindow
    r.card32(w.window);
    r.values(&.{ .{ 0x4, @intCast(cw) }, .{ 0x8, @intCast(ch) } }, true);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
    if (w.mapped) return;
    w.asked_width = cw;
    w.asked_height = ch;
    w.width = cw;
    w.height = ch;
    w.restore_width = lw;
    w.restore_height = lh;
    try w.normalHints();
    w.pushSize();
}

/// The smallest and largest size the window may take, logical
/// (WM_NORMAL_HINTS' minimum and maximum in pixels; 0 none).
pub fn setLimits(w: *Window, limits: WindowFrame.Limits) Error!void {
    if (w.orphaned) return;
    w.limits = limits.sane();
    try w.normalHints();
}

/// WM_NORMAL_HINTS (ICCCM § 4.1.2.3) from `limits` and the size asked,
/// in pixels at the scale.
fn normalHints(w: *Window) Error!void {
    var h: [18]u32 = @splat(0);
    if (w.asked_width > 0) {
        h[0] |= 2 | 8; // USSize, PSize
        h[3] = @intCast(w.asked_width);
        h[4] = @intCast(w.asked_height);
    }
    const l = w.limits;
    if (l.min_width > 0 or l.min_height > 0) {
        h[0] |= 16; // PMinSize
        h[5] = @intCast(if (l.min_width > 0) w.toPixels(l.min_width) else 0);
        h[6] = @intCast(if (l.min_height > 0) w.toPixels(l.min_height) else 0);
    }
    if (l.max_width > 0 or l.max_height > 0) {
        h[0] |= 32; // PMaxSize
        h[7] = @intCast(if (l.max_width > 0) w.toPixels(l.max_width) else max_pixels);
        h[8] = @intCast(if (l.max_height > 0) w.toPixels(l.max_height) else max_pixels);
    }
    try w.changeProperty(p.wm_normal_hints, p.wm_size_hints, 32, std.mem.sliceAsBytes(&h));
}

/// Shows `c` over the window: the theme's image (`setCursorEnv`) made a
/// cursor through RENDER, once per shape; with no image for it (or no
/// RENDER) the window manager's.
pub fn setCursor(w: *Window, c: Cursor) Error!void {
    if (w.orphaned) return;
    w.cursor = c;
    try w.applyCursor();
}

/// Says where the cursor theme is (`openFromEnv` passes the
/// environment's); no theme or size given: Xcursor.theme and
/// Xcursor.size from the resources, else 24 at the window's scale. The
/// strings are copied, the cursors made before freed.
// ponytail: the resources' cursor theme and size as they were here; a
// later xrdb isn't followed.
pub fn setCursorEnv(self: *Window, given: xcursor.Env) Error!void {
    if (self.orphaned) return;
    const w = self.firstWindow();
    // The environment's theme and size, else the resources' (Xcursor.*),
    // else 24 at the window's scale.
    var env = given;
    var size_buf: [12]u8 = undefined;
    if (env.theme == null or env.theme.?.len == 0) env.theme = w.res.cursorTheme();
    if (env.size == null or env.size.?.len == 0) {
        env.size = std.fmt.bufPrint(&size_buf, "{d}", .{w.res.cursor_size orelse 24 * w.scale120 / 120}) catch unreachable;
    }
    const copy = try xcursor.dupeEnv(w.gpa, env);
    w.gpa.free(w.cursor_env_mem);
    w.cursor_env_mem = copy.mem;
    w.cursor_env = copy.env;
    try w.freeCursors();
    var it = w.each();
    while (it.next()) |x| {
        x.cursor_shown = null;
        try x.applyCursor();
    }
}

/// Says which environment variables pick the Compose file, as Wayland's
/// (`XCOMPOSEFILE`, `HOME`, `LC_ALL`, `LC_CTYPE`, `LANG`); the strings
/// must outlive the window.
pub fn setComposeEnv(w: *Window, env: @import("../wayland/compose.zig").Env) void {
    if (w.orphaned) return;
    w.firstWindow().keys.compose_env = env;
}

/// Sets the wanted cursor on the window once RENDER's formats are in;
/// an image the out buffer has no room for now waits for the next call.
fn applyCursor(w: *Window) Error!void {
    const want = w.dnd_cursor orelse w.cursor;
    if (w.cursor_shown == want or w.gone or w.orphaned or w.retired) return;
    // The cursors made are the connection's, the first window's.
    const top = w.firstWindow();
    const r = if (top.render) |*x| x else return;
    if (!r.ready()) return;
    const slot = top.cursors.getPtr(want);
    if (slot.* == .untried) {
        // A cursor is cosmetic: failing to load one keeps the window
        // manager's, it never stops the window.
        const env = top.cursor_env orelse return;
        var loaded = (xcursor.load(w.gpa, env, want, xcursor.size(env)) catch null) orelse {
            log.info("no themed cursor for {t}: the window manager's stays", .{want});
            slot.* = .missing;
            return w.defineCursor(0);
        };
        defer loaded.deinit(w.gpa);
        if (!w.conn.fits(loaded.pixels.len + 256)) return;
        slot.* = if (try r.make(w.conn, top.scratch, w.root, &loaded)) |id| .{ .xid = id } else .missing;
    }
    try w.defineCursor(if (slot.* == .xid) slot.xid else 0);
}

/// ChangeWindowAttributes' cursor: `xid`, or 0 for the parent's.
fn defineCursor(w: *Window, xid: u32) Error!void {
    try w.cursorOn(w.window, xid);
    w.cursor_shown = w.dnd_cursor orelse w.cursor;
    w.cursor_xid = xid;
    // Popups show the window's cursor (those the out buffer can't take
    // now at the next sync).
    for (w.popups[0..w.popups_len]) |*pp| if (!pp.destroyed and w.room(16)) {
        try w.cursorOn(pp.xid, xid);
        pp.cursor = xid;
    };
}

fn cursorOn(w: *Window, window: u32, xid: u32) Error!void {
    var buf: [16]u8 = undefined;
    var r = wire.Writer.begin(&buf, 2, 0); // ChangeWindowAttributes
    r.card32(window);
    r.values(&.{.{ 0x4000, xid }}, false);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
}

/// Says who draws the title bar and borders: `.client` takes the
/// window manager's frame away (_MOTIF_WM_HINTS with no decorations, as
/// GTK's client-side decorations do), `.server` puts it back (the hint
/// deleted, if set). `decorations` says which; without a window manager
/// no frame shows either way.
// ponytail: no _GTK_FRAME_EXTENTS (the shadow zui's frame draws isn't
// told to the window manager, which snaps and tiles to the window's
// edge).
pub fn setDecorations(w: *Window, d: WindowFrame.Decorations) Error!void {
    if (w.orphaned) return;
    switch (d) {
        .client => {
            try w.changeProperty(w.atoms.motif_wm_hints, w.atoms.motif_wm_hints, 32, std.mem.sliceAsBytes(&ewmh.motif_no_decorations));
            w.motif = true;
        },
        .server => if (w.motif) {
            var buf: [12]u8 = undefined;
            var r = wire.Writer.begin(&buf, 19, 0); // DeleteProperty
            r.card32(w.window);
            r.card32(w.atoms.motif_wm_hints);
            _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
            w.motif = false;
        },
    }
    w.decorations = d;
}

/// Asks the window manager for what the window's title bar or borders
/// were used for (EWMH, `ewmh.zig`): maximize and fullscreen through
/// _NET_WM_STATE (before the window maps, the state it maps with),
/// minimize through WM_CHANGE_STATE, move and resize from the button
/// press held (_NET_WM_MOVERESIZE, the press's grab let go first; the
/// pointer then leaves, the window manager has it), the window menu at
/// a point (_GTK_SHOW_WINDOW_MENU). `close` queues a `close` event.
/// Without a window manager, or what it supports, the rest do nothing.
// ponytail: a minimize before the window maps is dropped (WM_HINTS'
// initial state would do).
pub fn request(w: *Window, r: WindowFrame.Request) Error!void {
    if (r == .close) return w.push(.close);
    if (!w.wm or w.gone) return;
    const a = &w.atoms;
    switch (r) {
        .maximize, .unmaximize, .fullscreen, .unfullscreen => {
            const on = r == .maximize or r == .fullscreen;
            const maximize = r == .maximize or r == .unmaximize;
            if (!w.mapped) {
                // Nothing the window manager can't do.
                if (on and !(if (maximize) w.capabilities.maximize else w.capabilities.fullscreen)) return;
                if (maximize) w.want_maximized = on else w.want_fullscreen = on;
                var list: [4]u32 = undefined;
                const atoms = ewmh.stateAtoms(&list, w.want_maximized, w.want_fullscreen, w.modal, w.atoms);
                return w.changeProperty(a.net_wm_state, p.atom, 32, std.mem.sliceAsBytes(atoms));
            }
            const first = if (maximize) a.net_wm_state_maximized_vert else a.net_wm_state_fullscreen;
            const second = if (maximize) a.net_wm_state_maximized_horz else 0;
            try w.message(a.net_wm_state, .{ if (on) ewmh.add else ewmh.remove, first, second, ewmh.from_app, 0 });
        },
        .minimize => if (w.mapped) try w.message(a.wm_change_state, .{ ewmh.iconic, 0, 0, 0, 0 }),
        .move, .resize => {
            if (!w.moveresize) return;
            const dir = ewmh.direction(r) orelse return;
            const held = w.press orelse return;
            try w.ungrab(held);
            try w.message(a.net_wm_moveresize, .{ coord(held.root_x), coord(held.root_y), dir, held.button, ewmh.from_app });
            w.press = null;
            w.ungrab_enter = true;
            w.leave();
        },
        .window_menu => |at| {
            if (!w.capabilities.window_menu) return;
            const held = w.press orelse return;
            try w.ungrab(held);
            try w.message(a.gtk_show_window_menu, .{ held.device orelse 0, coord(held.root_x + (at.x - held.x)), coord(held.root_y + (at.y - held.y)), 0, 0 });
            w.press = null;
            w.ungrab_enter = true;
            w.leave();
        },
        .close => unreachable,
    }
}

/// A position for a client message: whole pixels, NaN 0.
fn coord(v: f32) u32 {
    if (std.math.isNan(v)) return 0;
    const n: i32 = @intFromFloat(std.math.clamp(@round(v), -32768, 32767));
    return @bitCast(n);
}

/// A ClientMessage about the window to the root (the window manager).
fn message(w: *Window, @"type": u32, data: [5]u32) Error!void {
    var buf: [44]u8 = undefined;
    _ = try w.conn.send(ewmh.clientMessage(&buf, w.root, w.window, @"type", data), &.{});
}

/// Lets go of the implicit grab a held press made (XI2's, or the
/// core's), so the window manager can take the pointer.
fn ungrab(w: *Window, held: Press) Error!void {
    var buf: [12]u8 = undefined;
    if (held.device) |dev| if (w.xi) |x| {
        _ = try w.conn.send(xinput.ungrabDevice(&buf, x.major, dev, held.time), &.{});
        return;
    };
    var r = wire.Writer.begin(&buf, 27, 0); // UngrabPointer
    r.card32(held.time);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
}

/// Asks the window manager to bring the window to the front and focus
/// it (_NET_ACTIVE_WINDOW) at the time in `token` (a launcher's startup
/// id, `..._TIME<n>`), else the latest input's. The window manager
/// decides; before the window maps, sent once it does; nothing without
/// one.
/// #931: a token that is a startup id (another launch's, handed over by
/// `Ui.singleInstance`) also ends that launch's busy cursor: its
/// "remove:" sent at once, mapped or not, window manager or not.
// ponytail: with no time in the token and no input yet the time is 0
// (CurrentTime), which focus-stealing prevention may refuse.
pub fn activate(w: *Window, token: []const u8) Error!void {
    return w.activateBy(token, true);
}

fn activateBy(w: *Window, token: []const u8, startup: bool) Error!void {
    if (w.orphaned) return;
    const top = w.firstWindow();
    const time = ewmh.timeOfToken(token) orelse top.input_time;
    if (!w.mapped) {
        if (w.wm) w.activate_at = time;
    } else try w.activeWindow(time);
    if (startup and ewmh.validStartupId(token)) {
        @memcpy(top.remove_id[0..token.len], token);
        top.remove_len = token.len;
        try owedOk(top.sendStartup());
    }
}

/// #931: another launch's activation (`Ui.singleInstance`): its startup
/// id when it has one (its `_TIME<n>` and "remove:"), else, for an
/// xdg-activation token (nothing to X11), the latest input's time and
/// no "remove:".
pub fn activateLaunch(w: *Window, token: []const u8, startup_id: []const u8) Error!void {
    if (startup_id.len > 0) return w.activateBy(startup_id, true);
    if (token.len > 0) try w.activateBy("", false);
}

/// #931: the startup ids' "remove:" owed (the launch's own once any of
/// the app's windows maps, or the first is retired: the app shows what
/// it will; an `activate`'s), each whole in the out buffer or kept
/// (`Stalled`) for a later `wait` or `present`.
fn sendStartup(self: *Window) Error!void {
    const w = self.firstWindow();
    if (w.gone or w.orphaned) return;
    const shown = w.retired or for (w.others.items) |o| {
        if (o.mapped) break true;
    } else w.mapped;
    if (w.startup_owed and shown) {
        try w.startupRemove(w.startup_id[0..w.startup_len]);
        w.startup_owed = false;
    }
    if (w.remove_len > 0) {
        try w.startupRemove(w.remove_id[0..w.remove_len]);
        w.remove_len = 0;
    }
}

/// The "remove:" of `id` about the first window, its pieces all queued
/// or (no room: `Stalled`) none.
fn startupRemove(w: *Window, id: []const u8) Error!void {
    var buf: [ewmh.max_startup_bytes]u8 = undefined;
    const chunks = ewmh.startupChunks(&buf, id) orelse return;
    const n = chunks.len * 44;
    if (!w.conn.fits(n)) return error.Stalled;
    try w.conn.reserve(n);
    for (chunks, 0..) |*c, i| {
        var piece: [44]u8 = undefined;
        _ = try w.conn.send(ewmh.startupEvent(&piece, w.root, w.window, if (i == 0) w.atoms.net_startup_info_begin else w.atoms.net_startup_info, c), &.{});
    }
}

/// The window's _NET_WM_USER_TIME at the latest press (EWMH), owed by
/// a press (`user_time_owed`) until it fits the out buffer; with a
/// window manager only.
fn sendUserTime(w: *Window) Error!void {
    if (!w.user_time_owed) return;
    if (!w.wm or w.gone or w.user_time == 0) {
        w.user_time_owed = false;
        return;
    }
    try w.changeProperty(w.atoms.net_wm_user_time, p.cardinal, 32, std.mem.asBytes(&w.user_time));
    w.user_time_owed = false;
}

/// #1040: a startup id for another process the app starts, its window
/// then let to the front: `<app>-<pid>-<n>_TIME<latest input's time>`
/// (the time is what window managers read), announced to launchers with
/// `_NET_STARTUP_INFO`'s `new:` (when the out buffer has room: the id
/// works without it), answered at once for `takeLaunchToken` by `req`.
pub fn launchToken(w: *Window, req: u32) Error!bool {
    // Review of #1040: an orphan's parent and connection are gone.
    if (w.orphaned) return false;
    const top = w.firstWindow();
    const name: []const u8 = if (top.class_len > 0) std.mem.sliceTo(top.class[0..top.class_len], 0) else "zui";
    top.launch_seq +%= 1;
    var idb: [ewmh.max_startup_id]u8 = undefined;
    const pid = linux.getpid();
    const id = std.fmt.bufPrint(&idb, "{s}-{d}-{d}_TIME{d}", .{ name, pid, top.launch_seq, top.input_time }) catch return top.launch_answers.push(.{ .request = req, .token = null });
    // One the app couldn't hand on (past `launch.max_token`) isn't
    // announced either (review of #1040).
    const token = launch.Token.of(req, .startup_id, id) orelse return top.launch_answers.push(.{ .request = req, .token = null });
    if (!top.gone and !top.orphaned) {
        var buf: [ewmh.max_startup_new_bytes]u8 = undefined;
        if (ewmh.startupNewChunks(&buf, id, name, top.conn.setup.screen_number)) |chunks| {
            const n = chunks.len * 44;
            if (top.conn.fits(n)) {
                try top.conn.reserve(n);
                for (chunks, 0..) |*c, i| {
                    var piece: [44]u8 = undefined;
                    _ = try top.conn.send(ewmh.startupEvent(&piece, top.root, top.window, if (i == 0) top.atoms.net_startup_info_begin else top.atoms.net_startup_info, c), &.{});
                }
            }
        }
    }
    return top.launch_answers.push(.{ .request = req, .token = token });
}

/// The oldest launch token made (`launchToken`), null for none.
pub fn takeLaunchToken(w: *Window) ?launch.Answer {
    return w.firstWindow().launch_answers.pop();
}

/// `activate` at the latest input's time (#564: another window of the
/// app asked).
pub fn raise(w: *Window) Error!void {
    if (w.orphaned) return;
    try w.activeWindow(w.firstWindow().input_time);
}

fn activeWindow(w: *Window, time: u32) Error!void {
    if (!w.wm or !w.mapped or w.gone) return;
    try w.message(w.atoms.net_active_window, .{ ewmh.from_app, time, 0, 0, 0 });
}

/// The window's handle for other clients: its XID in hex, what a portal
/// dialog takes as its parent (`x11:<xid>`, `handle_kind`).
pub fn exportHandle(w: *Window) Error!?[]const u8 {
    return std.fmt.bufPrint(&w.handle_buf, "{x}", .{w.window}) catch unreachable;
}

/// Puts `e` in the window's queue as if the server had sent it.
pub fn inject(w: *Window, e: Event) void {
    w.events.push(e);
}

/// The next event, or null when there is none.
pub fn nextEvent(w: *Window) ?Event {
    return w.events.pop();
}

/// The buffer to draw the next frame into, at the window's size; the
/// last frame is in it (one buffer). Made again when the size changed.
// ponytail: one buffer, so a frame waits for the server to have read
// the last (ShmCompletion); two would draw while it reads.
pub fn frame(w: *Window) Error!Buffer {
    if (w.orphaned) return error.Disconnected;
    if (w.shm) |*s| if (s.pending > 0 and !s.waiting(Connection.now())) {
        // A completion that never came: the server may still read the
        // memory, so the frame goes whole into new memory, a new segment.
        log.info("no ShmCompletion in {d} ms: the frame goes whole into new memory", .{present_.Shm.completion_ms});
        try s.retire(w.conn);
        w.memory_width = 0;
        w.stale = true;
    };
    if (w.memory_width != w.width or w.memory_height != w.height) {
        if (w.shm) |*s| try s.detach(w.conn);
        w.memory.free();
        w.drawn = false;
        w.memory_width = 0;
        w.memory_height = 0;
        const n = @as(usize, @intCast(w.width)) * @as(usize, @intCast(w.height)) * 4;
        w.memory = try present_.Memory.make(n);
        w.memory_width = w.width;
        w.memory_height = w.height;
        w.fitOut();
        if (w.shm) |*s| if (!s.broken) try s.attach(w.conn, &w.memory);
    }
    return .{
        .pixels = w.pixels(),
        .width = w.memory_width,
        .height = w.memory_height,
        .scale = w.scale(),
        .stride = @intCast(w.memory_width),
    };
}

/// The out buffer's limit: room for the largest frame of every window on
/// the connection and of each popup in strips (and their headers) while
/// the server reads slowly; past it they wait. Without it a frame bigger
/// than the limit never sends its last rows (each try starts again at the
/// top). Worked out again as frames are made and windows close.
fn fitOut(self: *Window) void {
    const w = self.firstWindow();
    var most: usize = 0;
    var all = w.everyWindow();
    while (all.next()) |x| {
        most = @max(most, x.memory.mem.len);
        for (x.popups[0..x.popups_len]) |pp| most = @max(most, pp.pixels.len * 4);
    }
    w.conn.out_limit = @max(Connection.default_out_limit, most + most / 64 + (64 << 10));
}

fn pixels(w: *const Window) []u32 {
    return @as([*]u32, @ptrCast(w.memory.mem.ptr))[0 .. w.memory.mem.len / 4];
}

/// Shows `f` (from `frame`): maps the window first time, then puts the
/// `damage` areas (null: all of it) in it, through shared memory or in
/// strips. The next frame comes `frame_ms` later, and once the server
/// has read the shared memory.
pub fn present(w: *Window, f: Buffer, damage: ?[]const Area) Error!void {
    if (w.retired) return;
    if (w.gone) return;
    if (!w.mapped) {
        // What the window manager reads as it maps it: the dialog's too;
        // no room for it yet, the map waits for a later frame.
        try owedOk(w.sendDialog());
        if (w.dialog_owed) return;
        var buf: [8]u8 = undefined;
        var r = wire.Writer.begin(&buf, 8, 0); // MapWindow
        r.card32(w.window);
        _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
        w.mapped = true;
        w.assumed = true;
        if (w.activate_at) |time| {
            w.activate_at = null;
            try w.activeWindow(time);
        }
        try owedOk(w.sendStartup());
    }
    const t = Connection.now();
    const all = [_]Area{.{ .x = 0, .y = 0, .width = f.width, .height = f.height }};
    const areas: []const Area = if (w.stale or w.owed) &all else damage orelse &all;
    w.stale = false;
    w.owed = false;
    for (areas) |a| if (!try w.put(a)) break;
    w.drawn = true;
    w.next_frame_ms = t + w.frame_ms;
}

/// Puts area `a` of the frame in memory in the window, clipped to it.
/// False when strips didn't fit the out buffer: the next frame goes
/// whole (`stale`).
fn put(w: *Window, a: Area) Error!bool {
    const x0 = std.math.clamp(a.x, 0, w.memory_width);
    const y0 = std.math.clamp(a.y, 0, w.memory_height);
    const x1 = std.math.clamp(a.x +| a.width, x0, w.memory_width);
    const y1 = std.math.clamp(a.y +| a.height, y0, w.memory_height);
    if (x1 == x0 or y1 == y0) return true;
    const clipped: Area = .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
    if (present_.Shm.usable(&w.shm)) {
        try w.shm.?.put(w.conn, w.window, w.gc, w.depth, w.memory_width, w.memory_height, clipped);
    } else if (!try present_.putStrips(w.conn, w.scratch, w.window, w.gc, w.depth, w.pixels(), @intCast(w.memory_width), clipped)) {
        w.owed = true;
        return false;
    }
    return true;
}

/// Whether the next `present` must send the whole frame though it draws
/// the same: nothing shown yet, or shared memory refused since.
pub fn needsCommit(w: *const Window) bool {
    return w.stale or w.owed;
}

/// Paces a frame that showed nothing new: the next comes `frame_ms`
/// later.
pub fn requestFrame(w: *Window) Error!void {
    const t = Connection.now();
    if (w.next_frame_ms <= t) w.next_frame_ms = t + w.frame_ms;
}

/// Whether a frame may be drawn now: its time has come, the last one's
/// requests are written, and the server has read its shared memory (or
/// `Shm.completion_ms` went by).
pub fn canDraw(w: *const Window) bool {
    if (w.gone or w.retired or w.conn.wantsWrite()) return false;
    const t = Connection.now();
    if (w.shm) |s| if (s.waiting(t)) return false;
    return t >= w.next_frame_ms;
}

/// Waits up to `timeout_ms` (null: forever, cut to the next frame's
/// time of any window) for the server, `wake_fd`, `watch_fds`,
/// `app_fds` or the wall timer, and handles what the server sent. Any
/// window's waits for all of them (#929: the first's socket and fds).
/// False on timeout.
pub fn wait(self: *Window, timeout_ms: ?i32) Error!bool {
    if (self.orphaned) return false;
    const w = self.firstWindow();
    const timer = 2 + max_watched;
    // #937: the D-Bus input method's bus.
    const ime = timer + 1;
    const app = timer + 2;
    var all: [app + max_app_fds]linux.pollfd = undefined;
    const fds = all[0 .. app + @min(w.app_fds_len, max_app_fds)];
    @memcpy(fds[app..], w.app_fds[0 .. fds.len - app]);
    fds[0] = .{ .fd = w.conn.fd, .events = if (w.conn.wantsWrite()) linux.POLL.IN | linux.POLL.OUT else linux.POLL.IN, .revents = 0 };
    fds[1] = .{ .fd = w.wake_fd, .events = linux.POLL.IN, .revents = 0 };
    for (fds[2..timer], w.watch_fds) |*f, fd| f.* = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
    fds[timer] = .{ .fd = w.wall.fd, .events = linux.POLL.IN, .revents = 0 };
    fds[ime] = .{ .fd = -1, .events = linux.POLL.IN, .revents = 0 };
    if (w.dbus_im) |*im| fds[ime] = .{ .fd = im.fd(), .events = if (im.wantsWrite()) linux.POLL.IN | linux.POLL.OUT else linux.POLL.IN, .revents = 0 };
    var timeout: i32 = timeout_ms orelse -1;
    const t = Connection.now();
    // Each window's next frame, a completion owed and its input method.
    var it = w.each();
    while (it.next()) |x| {
        if (x.gone) continue;
        var due = x.next_frame_ms;
        if (x.shm) |s| if (s.waiting(t)) {
            due = @max(due, s.since + present_.Shm.completion_ms);
        };
        if (due > t) timeout = soonest(timeout, due - t);
        if (x.xim.timeout(t)) |ms| timeout = soonest(timeout, ms);
    }
    for ([_]?i64{ w.keys.timeout(t), w.clipboard.timeout(t), w.primary.timeout(t), w.dndTimeout(t), if (w.dbus_im) |*im| im.timeout(t) else null }) |due_ms| if (due_ms) |ms| {
        timeout = soonest(timeout, ms);
    };
    // Messages read last turn and not handled yet: no waiting.
    if (w.conn.ready()) timeout = 0;
    while (true) {
        const rc = linux.poll(fds.ptr, fds.len, timeout);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
    if (fds[0].revents & linux.POLL.OUT != 0) try w.conn.flush();
    const readable = fds[0].revents & ~@as(i16, linux.POLL.OUT) != 0 or w.conn.ready();
    if (readable) try w.dispatch();
    it = w.each();
    while (it.next()) |x| {
        if (x.gone) continue;
        if (x.owed and x.drawn and !w.conn.wantsWrite()) {
            // The server read what was queued: the whole frame, now.
            x.owed = false;
            _ = try x.put(.{ .x = 0, .y = 0, .width = x.memory_width, .height = x.memory_height });
        }
        if (w.conn.wantsWrite()) continue;
        // So too popups whose strips didn't fit, and a sync put off.
        for (x.popups[0..x.popups_len]) |*pp| if (pp.stale and pp.drawn and pp.mapped and !pp.done and !pp.destroyed) {
            pp.stale = false;
            if (!try x.putPopup(pp, .{ .x = 0, .y = 0, .width = pp.pixels_width, .height = pp.pixels_height })) {
                pp.stale = true;
                break;
            }
        };
        if (x.sync_owed) {
            x.sync_owed = false;
            x.popup_changes +%= 1;
        }
        try owedOk(x.sendDialog());
    }
    try owedOk(w.withdraw());
    try owedOk(w.sendStartup());
    try owedOk(w.selectPointers());
    // #939: a place and questions put off for room; so too a user time
    // (#940 review: the server may send nothing to dispatch).
    it = w.each();
    while (it.next()) |x| if (!x.gone) {
        if (x.place_owed) try owedOk(x.askPlace());
        try owedOk(x.askOwed());
        try owedOk(x.sendUserTime());
    };
    // Retired, the first still asks the connection's questions (the
    // keymap, devices, monitors, resources): its window's go with it.
    if (w.retired) {
        for ([_]Ask{ .net_state, .allowed, .origin, .place, .grab_pointer, .grab_keyboard }) |a| w.asks_owed.remove(a);
        try owedOk(w.askOwed());
    }
    var woken = false;
    for (fds[1..]) |f| woken = woken or f.revents != 0;
    // Held keys repeat into the window with the keyboard.
    const repeated = w.keys.tick(&(w.focus_on orelse w).events, Connection.now());
    const pasted = try w.tickSelections();
    try w.tickDnd();
    var typed = false;
    it = w.each();
    while (it.next()) |x| typed = try x.xim.tick(x.imCtx()) or typed;
    // #937: what the D-Bus input method sent (to the window it's for)
    // and its deadlines; never ready: XIM instead.
    if (w.dbus_im) |*im| {
        typed = try im.poll(w.dbusCtx()) or typed;
        typed = try im.tick(w.dbusCtx()) or typed;
        if (im.failed()) {
            im.deinit();
            w.dbus_im = null;
            try w.ximFromEnv();
        }
    }
    w.imRepeat();
    return readable or woken or repeated or pasted or typed;
}

/// #932: `wait` for `close`'s hand-over of the clipboard: the server
/// alone, up to `timeout_ms` (cut to the selections' deadlines): its
/// requests written, what it sent handled, the selections ticked. The
/// wake, watched, wall-timer and app fds aren't polled: nothing drains
/// them now, and after `Ui.deinit` they may be closed (POLLNVAL).
pub fn waitServer(w: *Window, timeout_ms: i32) Error!void {
    var timeout = timeout_ms;
    for ([_]?i64{ w.clipboard.timeout(Connection.now()), w.primary.timeout(Connection.now()) }) |due| if (due) |ms| {
        timeout = soonest(timeout, ms);
    };
    if (w.conn.ready()) timeout = 0;
    var fds = [1]linux.pollfd{.{ .fd = w.conn.fd, .events = if (w.conn.wantsWrite()) linux.POLL.IN | linux.POLL.OUT else linux.POLL.IN, .revents = 0 }};
    while (true) {
        const rc = linux.poll(&fds, 1, timeout);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
    if (fds[0].revents & linux.POLL.OUT != 0) try w.conn.flush();
    if (fds[0].revents & ~@as(i16, linux.POLL.OUT) != 0 or w.conn.ready()) try w.dispatch();
    try owedOk(w.withdraw());
    _ = try w.tickSelections();
}

/// A request owed again (`Stalled`, out of memory): kept for a later
/// turn; other errors are the connection's.
fn owedOk(r: Error!void) Error!void {
    r catch |e| switch (e) {
        error.Stalled, error.OutOfMemory => {},
        else => |x| return x,
    };
}

/// `timeout` (ms, negative: none) cut to `ms` from now.
fn soonest(timeout: i32, ms: i64) i32 {
    const soon: i32 = @intCast(std.math.clamp(ms, 0, std.math.maxInt(i32)));
    return if (timeout < 0) soon else @min(timeout, soon);
}

/// Reads what the server sent, without blocking, and handles it: at
/// most `max_reads` reads and `max_messages` messages (the rest next
/// turn: `wait` doesn't block while some are read). Any window's
/// handles them for all (#929).
pub fn dispatch(self: *Window) Error!void {
    if (self.orphaned) return;
    const w = self.firstWindow();
    var handled: usize = 0;
    for (0..max_reads) |_| {
        handled += try w.drain(max_messages - handled);
        if (handled == max_messages or !try w.conn.receive()) break;
    }
    var it = w.each();
    while (it.next()) |x| if (x.leave_until == 0) x.flushLeave();
    _ = w.announce();
    it = w.each();
    while (it.next()) |x| x.pushSize();
    it = w.each();
    while (it.next()) |x| try owedOk(x.sendUserTime());
    w.imRepeat();
}

/// Handles at most `most` whole messages read; how many it did (the
/// first window's: it routes them).
fn drain(w: *Window, most: usize) Error!usize {
    var n: usize = 0;
    while (n < most) : (n += 1) {
        const m = try w.conn.next() orelse break;
        // A leave held for an enter into another of the same window's
        // surfaces: anything else comes after it (an enter into another
        // window too: a leave and an enter); one for a popup the app
        // destroyed, until its crossings are in (`leave_until`).
        const into = w.enterInto(m.bytes);
        var it = w.each();
        while (it.next()) |x| if (x.held_leave and x != into and (x.leave_until == 0 or into != null)) x.flushLeave();
        // That popup's DestroyNotify (the server's): its crossings came
        // before it; with no enter, the pointer left.
        if (m.kind == .event and m.bytes.len == 32 and m.bytes[0] == 17) {
            it = w.each();
            while (it.next()) |x| if (x.leave_until != 0 and x.leave_until == std.mem.readInt(u32, m.bytes[8..12], .little)) x.flushLeave();
        }
        switch (m.kind) {
            .event => if (m.bytes[0] == wire.generic_event) {
                try w.handleGeneric(m.bytes);
            } else if (m.bytes.len == 32) {
                w.event_seq = m.seq;
                try w.handleEvent(m.bytes[0..32]);
            },
            .err => try w.handleError(m.bytes, m.seq),
            .reply => try w.handleReply(m.seq, m.bytes),
        }
    }
    return n;
}

/// A reply to the window that asked: its input method's, its own
/// questions (`pending`), the selections' (the first's).
fn handleReply(w: *Window, seq: u64, bytes: []const u8) Error!void {
    var it = w.each();
    while (it.next()) |x| if (try x.xim.reply(x.imCtx(), seq, bytes)) return;
    if (w.answeredBy(seq)) |a| return a[0].take(a[1], bytes);
    if (w.wasDropped(seq)) return;
    if (w.names.reply(seq, bytes)) return;
    if (try w.dndReply(seq, bytes)) return;
    if (!try w.clipboard.reply(w.selCtx(), seq, bytes) and !try w.primary.reply(w.selCtx(), seq, bytes)) _ = try w.dnd.reply(w.selCtx(), seq, bytes);
}

/// The window whose question `seq` answers (a retired first's too), and
/// which; taken off its `pending`.
fn answeredBy(w: *Window, seq: u64) ?struct { *Window, Ask } {
    if (w.answered(seq)) |a| return .{ w, a };
    for (w.others.items) |o| if (o.answered(seq)) |a| return .{ o, a };
    return null;
}

/// Whether `seq` was a closed window's question (`dropped`): taken off.
fn wasDropped(w: *Window, seq: u64) bool {
    for (&w.dropped) |*d| if (d.* != 0 and d.* == seq) {
        d.* = 0;
        return true;
    };
    return false;
}

/// A `resize` event when the size changed since the last one.
fn pushSize(w: *Window) void {
    const size: Event.Size = .{ .width = w.width, .height = w.height, .scale = w.scale() };
    if (std.meta.eql(size, w.reported_size)) return;
    w.reported_size = size;
    w.events.push(.{ .resize = size });
}

/// The scale as a factor.
pub fn scale(w: *const Window) f32 {
    return @as(f32, @floatFromInt(w.scale120)) / 120;
}

/// `e` after the size it came after.
fn push(w: *Window, e: Event) void {
    w.pushSize();
    w.events.push(e);
}

fn card32(b: *const [32]u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn card16(b: *const [32]u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

/// An event (the first window's: what the connection has once is its,
/// the rest goes to the window the event names, #929; one naming none
/// of ours, or one closed, is dropped).
fn handleEvent(w: *Window, b: *const [32]u8) Error!void {
    // MIT-SHM's completion: the window whose segment it names (another
    // segment's, one let go, ours to drop).
    if (w.shm) |s| if (b[0] == s.first_event) {
        var it = w.each();
        while (it.next()) |x| if (x.shm) |*xs| if (xs.seg != 0 and xs.seg == card32(b, 12)) {
            _ = xs.event(b);
            break;
        };
        return;
    };
    // XKB's events from the server only (another client's has the top
    // bit, and so no extension's number).
    if (w.xkb_ext) |x| if (b[0] == x.first_event) return w.xkbEvent(b);
    // #936: XFIXES' SelectionNotify (its first event) of the
    // compositing manager's selection: it came or went. Another
    // selection's goes on.
    if (w.xfixes) |x| if (b[0] == x.first_event and card32(b, 12) == w.atoms.net_wm_cm_s) return w.compositorChanged(b);
    // RandR's screen or CRTC changes, from the server: the rates again.
    if (w.randr_ext) |x| if (b[0] == x.first_event + randr.screen_change_notify or b[0] == x.first_event + randr.notify) return w.ask(.screen);
    // The windows' own structure only from the server (another client's
    // SendEvent sets the top bit); ClientMessages are always sent ones.
    switch (b[0]) {
        12, 12 | 0x80 => { // Expose: the last frame back
            const xid = card32(b, 4);
            const t = w.ownerOf(xid, true) orelse return;
            if (xid == t.window) {
                if (t.drawn) _ = try t.put(.{ .x = card16(b, 8), .y = card16(b, 10), .width = card16(b, 12), .height = card16(b, 14) });
            } else if (t.popupByXid(xid)) |pp| if (pp.drawn) {
                if (!try t.putPopup(pp, .{ .x = card16(b, 8), .y = card16(b, 10), .width = card16(b, 12), .height = card16(b, 14) })) pp.stale = true;
            };
        },
        // ConfigureNotify: the server's of the window, its size; a
        // window manager's synthetic one too (ICCCM § 4.1.5, the
        // window moved in its frame), its size not taken. Either way
        // the window's place on the root asked again (#936). A
        // popup's, the server's only.
        22, 22 | 0x80 => {
            const xid = card32(b, 8);
            const t = w.ownerOf(xid, true) orelse return;
            if (xid == t.window) {
                if (b[0] == 22) t.configured(b);
                try t.askPlace();
            } else if (b[0] == 22) if (t.popupByXid(xid)) |pp| {
                // One answering a move of ours before the last: passed over.
                if (w.event_seq >= pp.configure_seq) t.popupConfigured(pp, b);
            };
        },
        // MapNotify, ReparentNotify: mapped by the server (the window
        // manager); its state read from then on.
        19, 21 => {
            const t = w.ownerOf(card32(b, 8), false) orelse return;
            // Mapped again (restored): popups of their own again.
            if (b[0] == 19 and t.unmapped) {
                t.unmapped = false;
                t.popup_changes +%= 1;
            }
            if (!t.wm_mapped and t.mapped) {
                t.wm_mapped = true;
                try t.ask(.net_state);
            }
            // #939: where it is mapped (and reparented): its scale.
            try t.askPlace();
        },
        17 => { // DestroyNotify
            var it = w.each();
            while (it.next()) |x| if (try x.xim.destroyed(x.imCtx(), b)) return;
            const xid = card32(b, 8);
            const t = w.ownerOf(xid, true) orelse return;
            if (t.popupByXid(xid)) |pp| {
                // Another client destroyed a popup: done, its XID not ours.
                t.leftDestroyed(xid);
                t.fingersGone(xid);
                pp.destroyed = true;
                try t.endPopup(pp);
            } else if (!t.gone) {
                t.gone = true;
                t.push(.close);
                for (t.popups[0..t.popups_len]) |*pp| try t.endPopup(pp);
            }
        },
        // UnmapNotify: a popup unmapped by another client: done; the
        // window (minimized): its popups' windows destroyed, none made
        // until it maps again.
        18 => {
            const xid = card32(b, 8);
            const t = w.ownerOf(xid, true) orelse return;
            if (t.popupByXid(xid)) |pp| {
                try t.endPopup(pp);
            } else {
                t.unmapped = true;
                t.popup_changes +%= 1;
                try t.closePopups();
            }
        },
        33, 33 | 0x80 => { // ClientMessage
            var it = w.each();
            while (it.next()) |x| if (try x.xim.clientMessage(x.imCtx(), b)) return;
            if (xdnd.parse(b, &w.atoms)) |m| return w.dndMessage(m);
            const t = w.ownerOf(card32(b, 4), false) orelse return;
            if (b[1] == 32 and card32(b, 8) == w.atoms.wm_protocols) {
                const what = card32(b, 12);
                if (what == w.atoms.wm_delete_window) t.push(.close);
                if (what == w.atoms.net_wm_ping) try t.pong(b);
            }
        },
        28 => try w.propertyNotify(b), // PropertyNotify
        // Selections (ICCCM § 2): requests and clears only from the
        // server; a SelectionNotify is the owner's SendEvent.
        29 => if (!w.clipboard.clear(w.selCtx(), b) and !w.primary.clear(w.selCtx(), b)) {
            _ = w.dnd.clear(w.selCtx(), b);
        },
        30 => if (!try w.clipboard.request(w.selCtx(), b) and !try w.primary.request(w.selCtx(), b)) {
            _ = try w.dnd.request(w.selCtx(), b);
        },
        31, 31 | 0x80 => if (!try w.clipboard.notify(w.selCtx(), b) and !try w.primary.notify(w.selCtx(), b)) {
            _ = try w.dnd.notify(w.selCtx(), b);
        },
        // KeyPress, KeyRelease: through the window's input method when it
        // takes them.
        2, 3 => {
            const xid = card32(b, 12);
            const t = w.ownerOf(xid, true) orelse return;
            if (t.inputOffset(xid) == null or b[1] < 8) return;
            if (b[0] == 2) {
                w.input_time = card32(b, 4);
                t.user_time = w.input_time;
                t.user_time_owed = true;
            }
            if (!try t.dbusKey(b) and !try t.xim.key(t.imCtx(), b)) t.keyEvent(b, b[0] == 2);
            try w.retryGrabs(card32(b, 4));
        },
        // FocusIn, FocusOut: a child's isn't the window's, nor one while
        // the keyboard is grabbed; the pointer's window's under
        // PointerRoot focus (NotifyPointer) is only without a window
        // manager (GTK's rule).
        9, 10 => {
            const t = w.ownerOf(card32(b, 4), false) orelse return;
            if (b[1] != notify_inferior and (b[1] != notify_pointer or !w.wm) and b[8] != notify_while_grabbed) try t.focus(b[0] == 9);
        },
        4, 5, 6, 7, 8 => if (w.xi == null) {
            const xid = card32(b, 12);
            const t = w.ownerOf(xid, true) orelse return;
            if (t.inputOffset(xid)) |off| try t.corePointer(b, off);
            if (b[0] == 4 or b[0] == 5) try w.retryGrabs(card32(b, 4));
        },
        else => {},
    }
}

/// The window's ConfigureNotify: its size.
fn configured(w: *Window, b: *const [32]u8) void {
    w.width = std.math.clamp(card16(b, 20), 1, max_pixels);
    w.height = std.math.clamp(card16(b, 22), 1, max_pixels);
    // The size it comes back to: a floating one's, not one the
    // window manager gives as it maximizes (its state on its
    // way: the configure came first).
    // A state read on its way, whatever the state was: kept
    // until it says floating (a restore's configure comes while
    // the state is still maximized), dropped if it doesn't.
    if (w.asking(.net_state)) {
        w.floating_size = .{ w.width, w.height };
    } else if (w.floating()) {
        w.restore_width = w.toLogical(w.width);
        w.restore_height = w.toLogical(w.height);
    }
}

/// A property changed (from the server: another client's SendEvent
/// isn't heard): the resources on the root; a window's state and
/// allowed actions once it maps (before, its _NET_WM_STATE is ours).
fn propertyNotify(w: *Window, b: *const [32]u8) Error!void {
    const window = card32(b, 4);
    const atom = card32(b, 8);
    // A paste's chunks on our property, a requestor's deletes on its own.
    const cx = w.selCtx();
    if (try w.clipboard.propertyChanged(cx, window, atom, b[16]) or try w.primary.propertyChanged(cx, window, atom, b[16]) or try w.dnd.propertyChanged(cx, window, atom, b[16])) return;
    // The input methods' properties; the root's list of servers is
    // every one's.
    var claimed = false;
    var it = w.each();
    while (it.next()) |x| if (try x.xim.propertyChanged(x.imCtx(), window, atom, b[16])) {
        claimed = true;
        if (window != w.root) break;
    };
    if (claimed) return;
    if (window == w.root and atom == p.resource_manager) return w.ask(.resources);
    const t = w.ownerOf(window, false) orelse return;
    if (!t.mapped) return;
    if (atom == w.atoms.net_wm_state) return if (t.wm_mapped) t.ask(.net_state);
    if (atom == w.atoms.net_wm_allowed_actions) return t.ask(.allowed);
}

/// A crossing or focus change's detail for a child window's, and a focus
/// change's for the window the pointer is in while focus follows it.
const notify_inferior = 2;
const notify_pointer = 5;
/// The X error for a window that isn't there.
const bad_window = 3;
const bad_value = 2;
const bad_access = 10;
/// A crossing or focus change's mode: not of a grab, and a focus change
/// while the keyboard is grabbed.
const notify_normal = 0;
const notify_ungrab = 2;
const notify_while_grabbed = 3;
/// XI2's crossing of a passive grab let go (XI2proto.h's
/// XINotifyPassiveUngrab).
const xi_passive_ungrab = 5;

/// A key from the server for this window: the modifiers and group its
/// state says, then the key through the keymap (the first window's). A
/// press of a key already down is the server's repeat, dropped while zui
/// repeats; keycodes under 8 aren't keys.
fn keyEvent(w: *Window, b: *const [32]u8, pressed: bool) void {
    const code = b[1];
    if (code < 8) return;
    const top = w.firstWindow();
    const state = card16(b, 28);
    top.keys.modifiers(state & 0xff, 0, 0, (state >> 13) & 3);
    if (pressed) {
        top.input_time = card32(b, 4);
        // Through an input method the server's repeats are the keys'.
        if (top.down.isSet(code) and top.detectable and !top.xim_repeat) return;
        top.down.set(code);
    } else top.down.unset(code);
    w.pushSize();
    top.keys.key(&w.events, code - 8, pressed, Connection.now());
}

/// The keyboard focus coming to the window or going: an enter or leave
/// when it changes. One window has it at a time (#929): coming to this
/// one, it leaves the one that had it.
fn focus(w: *Window, in: bool) Error!void {
    if (in == w.activated) return;
    const top = w.firstWindow();
    if (in) if (top.focus_on) |o| if (o != w) try o.focus(false);
    w.activated = in;
    // Keys the input method holds come before the leave.
    if (!in) try w.xim.want(w.imCtx(), w.xim.area, false);
    if (!in) try w.dbusWant();
    w.pushSize();
    if (in) {
        top.keys.enter(&w.events);
        top.focus_on = w;
    } else {
        top.keys.leave(&w.events);
        top.down = .empty;
        if (top.focus_on == w) top.focus_on = null;
    }
    if (in) try w.xim.want(w.imCtx(), w.xim.area, true);
    // #937: its place on the root asked again (it may have moved).
    if (in and w.wantsOrigin() and !w.asking(.origin)) try w.askPlace();
    if (in) try w.dbusWant();
    w.imRepeat();
}

/// XKB's events: the keymap or controls asked again, the modifiers and
/// group taken.
fn xkbEvent(w: *Window, b: *const [32]u8) Error!void {
    switch (@as(xkb.Kind, @fromBackingInt(@intCast(b[1])))) {
        .new_keyboard => {
            try w.ask(.map);
            try w.ask(.controls);
        },
        .map => try w.ask(.map),
        .controls => try w.ask(.controls),
        .state => {
            const st = xkb.stateOf(b);
            w.keys.modifiers(st.mods, 0, 0, st.group);
        },
        _ => {},
    }
}

/// Whether a pointer event (a button's, `button`, else a motion) is
/// taken by a grab (#929): while one window's menus grab, one on another
/// of the app's windows is dropped and its press ends them (GTK), and
/// over another client's window so too (`grabbedAway`).
fn grabTakes(w: *Window, is_button: bool, pressed: bool, detail: u32) Error!bool {
    const g = w.firstWindow().grabber orelse w;
    if (g == w and !w.grabbedAway()) return false;
    if (is_button) try g.awayPress(pressed, detail);
    return true;
}

/// A button, motion or crossing without XI2 (core events: X protocol
/// § Events, ButtonPress).
fn corePointer(w: *Window, b: *const [32]u8, off: [2]f32) Error!void {
    const top = w.firstWindow();
    if (b[0] >= 4 and b[0] <= 6) {
        const rx: f32 = @floatFromInt(@as(i16, @bitCast(card16(b, 20))));
        const ry: f32 = @floatFromInt(@as(i16, @bitCast(card16(b, 22))));
        top.pointer_root = .{ rx, ry };
        if (top.dnd_out.from != null) return top.dndPointer(b[0] == 6, b[0] == 4, b[1], rx, ry, card32(b, 4), @truncate(card16(b, 28)));
    }
    if (b[0] >= 4 and b[0] <= 6 and try w.grabTakes(true, b[0] == 4, b[1])) return;
    const x = @as(f32, @floatFromInt(@as(i16, @bitCast(card16(b, 24))))) + off[0];
    const y = @as(f32, @floatFromInt(@as(i16, @bitCast(card16(b, 26))))) + off[1];
    const mods = w.firstWindow().keys.modsOf(@truncate(card16(b, 28)));
    switch (b[0]) {
        4, 5 => w.button(b[1], b[0] == 4, .{ .x = x, .y = y, .root_x = @floatFromInt(@as(i16, @bitCast(card16(b, 20)))), .root_y = @floatFromInt(@as(i16, @bitCast(card16(b, 22)))), .button = b[1], .time = card32(b, 4), .device = null }, mods),
        6 => w.motion(x, y),
        7 => {
            top.dndPointerIn(w, b[30]);
            if (b[1] != notify_inferior and (b[30] == notify_normal or w.takeUngrabEnter(b[30] == notify_ungrab))) w.crossIn(card32(b, 12), x, y);
        },
        else => if (b[1] != notify_inferior and b[30] == notify_normal) {
            w.leftSurface(card32(b, 12));
        },
    }
}

/// A button: a wheel's notch, or a button pressed or released (the
/// press kept while held, `at`, for a move or the window menu).
fn button(w: *Window, detail: u32, pressed: bool, at: Press, mods: @import("../key.zig").Mods) void {
    switch (xinput.press(detail)) {
        .wheel => |d| if (pressed) {
            var sc = xinput.notch(d);
            sc.mods = mods;
            w.push(.{ .scroll = sc });
        },
        .button => |which| {
            w.notePress(at, pressed);
            w.push(.{ .pointer_button = .{ .button = which, .pressed = pressed, .x = at.x, .y = at.y, .time = at.time, .mods = mods } });
        },
    }
}

/// A button (or a pen's tip, #930) pressed or released: the latest
/// input's time, the window's user time, the press held for a move or
/// the window menu.
fn notePress(w: *Window, at: Press, pressed: bool) void {
    if (pressed) {
        w.firstWindow().input_time = at.time;
        w.user_time = at.time;
        w.user_time_owed = true;
        w.press = at;
        w.ungrab_enter = false;
    } else if (w.press) |held| if (held.button == at.button) {
        w.press = null;
    };
}

fn motion(w: *Window, x: f32, y: f32) void {
    const at: Event.Point = .{ .x = x, .y = y };
    if (w.pointer_at != null and std.meta.eql(w.pointer_at.?, at)) return;
    w.pointer_at = at;
    w.push(.{ .pointer_motion = at });
}

/// Whether an ungrab's Enter is the pointer back after a move (once).
fn takeUngrabEnter(w: *Window, ungrab_enter: bool) bool {
    if (!ungrab_enter or !w.ungrab_enter) return false;
    w.ungrab_enter = false;
    return true;
}

fn enter(w: *Window, x: f32, y: f32) void {
    w.outside = false;
    w.pen = null;
    w.firstWindow().scroller.reset();
    w.pointer_at = .{ .x = x, .y = y };
    w.push(.{ .pointer_enter = .{ .x = x, .y = y } });
}

/// The pointer left; a pen near (#930) leaves (`Ui` follows it with the
/// pointer's leave).
fn leave(w: *Window) void {
    w.outside = true;
    w.pointer_at = null;
    if (w.pen) |pn| {
        w.pen = null;
        w.push(.{ .pen = .{ .tool = pn.tool, .phase = .leave, .x = pn.x, .y = pn.y, .pressure = pn.values.pressure, .tilt_x = pn.values.tilt_x, .tilt_y = pn.values.tilt_y } });
    } else w.push(.pointer_leave);
}

/// #930: a tablet tool's button or motion `d` (in the window's pixels)
/// as `pen` events (`Ui` follows each with the pointer event it means):
/// the first from a tool since the pointer came in, or after another
/// tool, enters (another tool there leaves first); its tip (button 1)
/// is `down`/`up`, its stylus buttons (3, 2) BTN_STYLUS and
/// BTN_STYLUS2; others nothing.
fn penEvent(w: *Window, d: *const xinput.Pointer, pen: *const xinput.Pen, mods: @import("../key.zig").Mods) void {
    const near = if (w.pen) |pn| pn.source == d.sourceid else false;
    if (!near) {
        if (w.pen != null) w.leave();
        w.outside = false;
        w.pen = .{ .source = d.sourceid, .tool = if (pen.eraser) .eraser else .pen };
    }
    const pn = &w.pen.?;
    pn.values = xinput.penValues(pen, d, pn.values);
    pn.x = d.x;
    pn.y = d.y;
    w.pointer_at = .{ .x = d.x, .y = d.y };
    var step: Event.Pen = .{ .tool = pn.tool, .phase = .motion, .x = d.x, .y = d.y, .pressure = pn.values.pressure, .tilt_x = pn.values.tilt_x, .tilt_y = pn.values.tilt_y, .down = pn.down, .time = d.time, .mods = mods };
    if (!near) {
        step.phase = .enter;
        w.push(.{ .pen = step });
    }
    if (d.evtype == xinput.ev.motion) {
        if (near) w.push(.{ .pen = step });
        return;
    }
    const pressed = d.evtype == xinput.ev.button_press;
    switch (d.detail) {
        1 => {
            w.notePress(.{ .x = d.x, .y = d.y, .root_x = d.root_x, .root_y = d.root_y, .button = 1, .time = d.time, .device = d.deviceid }, pressed);
            pn.down = pressed;
            step.down = pressed;
            step.phase = if (pressed) .down else .up;
        },
        2, 3 => {
            step.phase = .button;
            step.button = if (d.detail == 3) 0x14b else 0x14c;
            step.pressed = pressed;
        },
        else => return,
    }
    w.push(.{ .pen = step });
}

/// #930: every finger down cancelled (a menu grabs), and the gesture
/// going on.
fn cancelTouches(w: *Window) void {
    for (&w.touches) |*slot| if (slot.*) |t| {
        t.on.push(.{ .touch = .{ .id = @bitCast(t.id), .phase = .cancel, .x = t.x, .y = t.y } });
        slot.* = null;
    };
    if (w.gesture_on) |to| to.push(.{ .gesture = .{ .kind = w.gesture_kind, .phase = .cancel, .fingers = w.gesture_fingers, .scale = w.gesture_scale } });
    w.gesture_on = null;
}

/// #930 review: surface `xid` (a popup) destroyed: the fingers that
/// began on it cancelled (the server sends them no more).
fn fingersGone(w: *Window, xid: u32) void {
    const top = w.firstWindow();
    for (&top.touches) |*slot| if (slot.*) |t| if (t.surface == xid) {
        t.on.push(.{ .touch = .{ .id = @bitCast(t.id), .phase = .cancel, .x = t.x, .y = t.y } });
        slot.* = null;
    };
}

/// #930 review: whether a menu's pointer grab is held (granted): only
/// then do touches come emulated, as clicks. Asked, refused or given
/// up, they still come as touches.
fn menuGrabsTouches(w: *Window) bool {
    const g = w.firstWindow().grabber orelse return false;
    return g.grab_pointer == .held;
}

/// #930: a touch (XI 2.2), the first window's: a finger's begin, update
/// or end in the window it touched, each finger by its touch id and
/// source. A touchpad's (dependent touch) passed over: the pointer is
/// its; while a menu's grab is held, too (its taps come emulated, as
/// clicks); a popup destroyed cancels the fingers on it (`fingersGone`);
/// past `max_touches` fingers, and updates of fingers not down, too.
fn touchEvent(w: *Window, b: []const u8) void {
    var d = xinput.deviceEvent(b) orelse return;
    if (w.menuGrabsTouches()) return;
    if (w.devices.find(d.sourceid)) |dev| if (dev.touch == .dependent) return;
    const t = w.ownerOf(d.event, true) orelse return;
    const off = t.inputOffset(d.event) orelse return;
    d.x += off[0];
    d.y += off[1];
    const slot = for (&w.touches) |*sl| {
        if (sl.*) |f| if (f.id == d.detail and f.source == d.sourceid) break sl;
    } else null;
    switch (d.evtype) {
        xinput.ev.touch_begin => {
            if (slot != null) return; // a begin twice: the first stands
            const free = for (&w.touches) |*sl| {
                if (sl.* == null) break sl;
            } else return;
            free.* = .{ .id = d.detail, .source = d.sourceid, .on = t, .surface = d.event, .x = d.x, .y = d.y };
            // A tap's time is the latest input's (copies, popups' grabs).
            w.input_time = d.time;
            t.user_time = d.time;
            t.user_time_owed = true;
            t.push(.{ .touch = .{ .id = @bitCast(d.detail), .phase = .down, .x = d.x, .y = d.y, .time = d.time } });
        },
        else => {
            const sl = slot orelse return;
            const f = &sl.*.?;
            if (f.on != t) return;
            f.x = d.x;
            f.y = d.y;
            const up = d.evtype == xinput.ev.touch_end;
            t.push(.{ .touch = .{ .id = @bitCast(d.detail), .phase = if (up) .up else .motion, .x = d.x, .y = d.y, .time = d.time } });
            if (up) sl.* = null;
        },
    }
}

/// #930: a pinch or swipe (XI 2.4), the first window's: its begin to
/// the window it's over, its updates and end there. Begun while a menu's
/// grab is held: passed over. A scale that isn't a size keeps the last
/// (16.16 values are always finite).
fn gestureEvent(w: *Window, b: []const u8) void {
    const g = xinput.gestureEvent(b) orelse return;
    const kind: Event.Gesture.Kind = if (g.pinch()) .pinch else .swipe;
    const step = g.evtype - @as(u16, if (g.pinch()) xinput.ev.pinch_begin else xinput.ev.swipe_begin);
    if (step == 0) {
        if (w.menuGrabsTouches()) return;
        const t = w.ownerOf(g.event, true) orelse return;
        if (w.gesture_on) |to| to.push(.{ .gesture = .{ .kind = w.gesture_kind, .phase = .cancel, .fingers = w.gesture_fingers, .scale = w.gesture_scale } });
        w.gesture_on = t;
        w.gesture_kind = kind;
        w.gesture_fingers = g.fingers;
        w.gesture_scale = 1;
        return t.push(.{ .gesture = .{ .kind = kind, .phase = .begin, .fingers = g.fingers } });
    }
    const to = w.gesture_on orelse return;
    if (kind != w.gesture_kind) return;
    if (step == 2) {
        w.gesture_on = null;
        return to.push(.{ .gesture = .{ .kind = kind, .phase = if (g.flags & xinput.gesture_cancelled != 0) .cancel else .end, .fingers = w.gesture_fingers, .scale = w.gesture_scale } });
    }
    var e: Event.Gesture = .{ .kind = kind, .phase = .update, .fingers = w.gesture_fingers, .dx = g.dx, .dy = g.dy };
    if (kind == .pinch) {
        if (g.scale > 0) w.gesture_scale = g.scale;
        e.rotation = g.angle;
    }
    e.scale = w.gesture_scale;
    to.push(.{ .gesture = e });
}

/// An XI2 event (a GenericEvent of XInputExtension's, from the server):
/// the master pointer's buttons, motion with smooth scrolling, crossings,
/// each to the window it names (#929); a device change or a new
/// hierarchy asks the devices again.
fn handleGeneric(w: *Window, b: []const u8) Error!void {
    const x = w.xi orelse return;
    if (b.len < 32 or b[1] != x.major) return;
    switch (xinput.evtypeOf(b) orelse return) {
        xinput.ev.button_press, xinput.ev.button_release, xinput.ev.motion => {
            var d = xinput.deviceEvent(b) orelse return;
            const dev = w.devices.find(d.sourceid);
            // #930: a touchscreen's emulated pointer: its touches are
            // heard instead, but while a menu's grab is held (its taps click).
            if (d.flags & xinput.pointer_emulated != 0 and w.xi_minor >= 2 and !w.menuGrabsTouches()) if (dev) |dv| if (dv.touch == .direct) return;
            const t = w.ownerOf(d.event, true) orelse return;
            const off = t.inputOffset(d.event) orelse return;
            d.x += off[0];
            d.y += off[1];
            w.pointer_device = d.deviceid;
            w.pointer_root = .{ d.root_x, d.root_y };
            if (w.dnd_out.from != null) return w.dndPointer(d.evtype == xinput.ev.motion, d.evtype == xinput.ev.button_press, d.detail, d.root_x, d.root_y, d.time, d.mods);
            const taken = try t.grabTakes(d.evtype != xinput.ev.motion, d.evtype == xinput.ev.button_press, d.detail);
            if (d.evtype != xinput.ev.motion) try w.retryGrabs(d.time);
            if (taken) return;
            if (dev) |dv| if (dv.pen) |*pen| return t.penEvent(&d, pen, w.keys.modsOf(d.mods));
            // Another device after a pen: the pen left, the pointer
            // comes in where this one is.
            if (t.pen != null) {
                t.leave();
                t.enter(d.x, d.y);
            }
            if (d.evtype == xinput.ev.motion) {
                t.motion(d.x, d.y);
                // A wheel's emulated valuators: its button scrolled
                // already, but the baseline moves with them.
                const sc = w.scroller.scroll(w.devices.find(d.sourceid), &d);
                if (d.flags & xinput.pointer_emulated == 0) if (sc) |s| {
                    var m = s;
                    m.mods = w.keys.modsOf(d.mods);
                    t.push(.{ .scroll = m });
                };
                return;
            }
            // Wheels the server also sends as scroll valuators; other
            // emulated buttons (a touchscreen's taps) are clicks, as GTK.
            // The first after the pointer came in is a notch: its
            // motion only set the baseline.
            if (d.flags & xinput.pointer_emulated != 0 and d.detail >= 4 and d.detail <= 7) {
                if (d.evtype == xinput.ev.button_press and w.scroller.seeded(d.sourceid)) switch (xinput.press(d.detail)) {
                    .wheel => |n| {
                        var m = xinput.notch(n);
                        m.mods = w.keys.modsOf(d.mods);
                        t.push(.{ .scroll = m });
                    },
                    .button => {},
                };
                return;
            }
            t.button(d.detail, d.evtype == xinput.ev.button_press, .{ .x = d.x, .y = d.y, .root_x = d.root_x, .root_y = d.root_y, .button = d.detail, .time = d.time, .device = d.deviceid }, w.keys.modsOf(d.mods));
        },
        xinput.ev.enter, xinput.ev.leave => {
            const c = xinput.crossingEvent(b) orelse return;
            // A grab's or ungrab's crossing (a window manager's
            // click-to-focus) isn't the pointer leaving, as Qt takes it.
            const t = w.ownerOf(c.event, true) orelse return;
            const off = t.inputOffset(c.event) orelse return;
            if (c.evtype == xinput.ev.enter) w.dndPointerIn(t, c.mode);
            if (c.detail == notify_inferior) return;
            if (c.mode != notify_normal and !t.takeUngrabEnter(c.evtype == xinput.ev.enter and c.mode == notify_ungrab)) return;
            // Out of the window into a popup (or back): a motion, once
            // the enter that follows says so (`held_leave`).
            if (c.evtype == xinput.ev.enter) t.crossIn(c.event, c.x + off[0], c.y + off[1]) else t.leftSurface(c.event);
        },
        xinput.ev.device_changed => {
            w.scroller.reset();
            if (b[20] == 2) try w.ask(.devices); // XIDeviceChange: its classes changed
        },
        xinput.ev.hierarchy => try w.ask(.devices),
        xinput.ev.touch_begin, xinput.ev.touch_update, xinput.ev.touch_end => if (w.xi_minor >= 2) w.touchEvent(b),
        xinput.ev.pinch_begin...xinput.ev.swipe_end => if (w.xi_minor >= 4) w.gestureEvent(b),
        else => {},
    }
}

/// Answers _NET_WM_PING: the message back to the root, its window the
/// root (EWMH § _NET_WM_PING).
fn pong(w: *Window, b: *const [32]u8) Error!void {
    var buf: [44]u8 = undefined;
    var r = wire.Writer.begin(&buf, 25, 0); // SendEvent, propagate no
    r.card32(w.root);
    r.card32(SubstructureNotifyMask | SubstructureRedirectMask);
    var back = b.*;
    back[0] = 33;
    std.mem.writeInt(u32, back[4..8], w.root, .little);
    r.bytes(&back);
    _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
}

/// An error, to what asked (the first window's: it routes them).
fn handleError(w: *Window, b: []const u8, seq: u64) Error!void {
    var claimed = false;
    var it = w.each();
    while (it.next()) |x| {
        // The IM server's owner is every window's input method's: its
        // BadWindow goes to each, as XIM_SERVERS' changes do.
        const owner = x.xim.owner;
        if (!try x.xim.failed(x.imCtx(), seq, b)) continue;
        claimed = true;
        if (b.len < 8 or b[1] != bad_window or owner == 0 or std.mem.readInt(u32, b[4..8], .little) != owner) return;
    }
    if (claimed) return;
    if (w.answeredBy(seq)) |a| return a[0].take(a[1], null);
    if (w.wasDropped(seq)) return;
    if (w.names.failed(seq)) return;
    // #933: a peer gone mid-drag (its window, a property's): quiet.
    if (try w.dndReply(seq, null)) return;
    // SendEvent to a window gone: an XDND peer's ends its drag; a
    // requestor's its answers (the selections'), else quiet.
    const bad_send = b.len >= 11 and b[1] == bad_window and b[10] == 25;
    if (bad_send) w.dndGone(std.mem.readInt(u32, b[4..8], .little));
    // Each: a requestor gone may have had an answer from each.
    const clip = try w.clipboard.failed(w.selCtx(), seq, b);
    const prim = try w.primary.failed(w.selCtx(), seq, b);
    if (try w.dnd.failed(w.selCtx(), seq, b) or prim or clip or bad_send) return;
    if (w.render) |*r| if (r.failed(b) or (b[10] == 53 and r.refuse(b))) {
        // Cursors made may not be: the window manager's again.
        it = w.each();
        while (it.next()) |x| if (!x.gone) try x.defineCursor(0);
        return;
    };
    if (w.shm) |s| if (b[10] == s.major) {
        // Shared memory broken for every window (one MIT-SHM): the one
        // whose segment or window it names takes the error (a put's
        // completion not coming), the others are broken too.
        const res = std.mem.readInt(u32, b[4..8], .little);
        var mine: ?*Window = null;
        var all = w.everyWindow();
        while (all.next()) |x| if (x.shm) |xs| if (mine == null and ((xs.seg != 0 and xs.seg == res) or x.window == res)) {
            mine = x;
        };
        if (mine == null) mine = w;
        all = w.everyWindow();
        while (all.next()) |x| try x.shmFailed(b, x == mine);
        return;
    };
    // #930: touches and gestures refused (a server that won't take
    // them, or one of their selections another client's): the pointer
    // alone, on every window and popup.
    if (w.xi) |x| if (b.len >= 11 and b[10] == x.major and std.mem.readInt(u16, b[8..10], .little) == xinput.op.select_events and (b[1] == bad_value or b[1] == bad_access) and w.xi_minor >= 2) {
        log.info("the X server refused touch and gesture events (error {d}): the pointer alone", .{b[1]});
        // #949 review: those going on end first: no more of their events.
        w.firstWindow().cancelTouches();
        var all = w.everyWindow();
        while (all.next()) |o| o.xi_minor = 0;
        const top = w.firstWindow();
        top.select_owed = true;
        return owedOk(top.selectPointers());
    };
    if (w.logged.isSet(b[1])) return;
    w.logged.set(b[1]);
    log.warn("X error {d} for request {d}.{d}", .{ b[1], b[10], std.mem.readInt(u16, b[8..10], .little) });
}

/// #930: XISelectEvents of the pointer's events alone on every window
/// and popup, after the server refused more (`select_owed`, the
/// first's): all of them or, out of memory, none, owed to the next
/// `wait`; sent whatever the out buffer holds (a few requests past its
/// limit: left unsent, a window would hear no pointer).
fn selectPointers(w: *Window) Error!void {
    if (!w.select_owed) return;
    const x = w.xi orelse return;
    var n: usize = 0;
    var all = w.everyWindow();
    while (all.next()) |o| if (!o.gone and o.window != 0) {
        n += 24;
        for (o.popups[0..o.popups_len]) |*pp| if (pp.xid != 0 and !pp.destroyed) {
            n += 24;
        };
    };
    const limit = w.conn.out_limit;
    w.conn.out_limit = @max(limit, w.conn.queued() + n);
    defer w.conn.out_limit = limit;
    try w.conn.reserve(n);
    w.select_owed = false;
    var b: [24]u8 = undefined;
    all = w.everyWindow();
    while (all.next()) |o| if (!o.gone and o.window != 0) {
        _ = try w.conn.send(xinput.selectWindow(&b, x.major, o.window, 0), &.{});
        for (o.popups[0..o.popups_len]) |*pp| if (pp.xid != 0 and !pp.destroyed) {
            _ = try w.conn.send(xinput.selectWindow(&b, x.major, pp.xid, 0), &.{});
        };
    };
}

/// Every window, a retired first too.
fn everyWindow(w: *Window) Each {
    return .{ .top = w.firstWindow(), .retired_too = true };
}

/// MIT-SHM's error for this window (`mine`) or another: shared memory
/// broken from now on; what it didn't show, in strips now.
fn shmFailed(w: *Window, b: []const u8, mine: bool) Error!void {
    const s = if (w.shm) |*x| x else return;
    const was = s.broken;
    if (mine) _ = s.failed(b) else s.broken = true;
    if (!was and w.drawn and !w.gone) {
        w.stale = true;
        _ = try w.put(.{ .x = 0, .y = 0, .width = w.memory_width, .height = w.memory_height });
    }
}

// #793: popups on windows of their own.

/// Whether this window shows popups on windows of their own
/// (`syncPopups`): a compositing manager runs (an owner of the screen's
/// _NET_WM_CM_S<n> at `open`) and the screen has an ARGB visual, so
/// their shadows are see-through; the window is mapped (and the server
/// hasn't unmapped it since: minimized); the server said where it is.
/// Otherwise popups stay in the window. #936: the compositing manager
/// followed through XFIXES (`compositorChanged`); without XFIXES read
/// once at `open`.
// ponytail: without a compositing manager popups stay in the window:
// a solid popup without its shadow, its window cut to the box by
// SHAPE's bounding and input regions, would do (a story of its own:
// "X11: opaque popups without a compositor"). Without XFIXES the
// compositor is read once at `open`.
pub fn canPopup(w: *const Window) bool {
    return w.composited and w.argb_visual != null and w.mapped and !w.unmapped and !w.native_off and !w.gone;
}

/// Whether the out buffer has room for `n` more bytes now; when not, a
/// sync is owed once it has (`sync_owed`): popups' requests wait for
/// room rather than fail.
fn room(w: *Window, n: usize) bool {
    if (w.conn.fits(n)) return true;
    w.sync_owed = true;
    return false;
}

/// A new opening: the window's place asked for an earlier one (and
/// any on its way) isn't used for it.
fn forgetOrigin(w: *Window) void {
    w.origin = null;
    w.origin_epoch +%= 1;
}

/// Grabbed, with the pointer in none of the window's surfaces: its
/// events are over another client's window.
fn grabbedAway(w: *const Window) bool {
    return w.outside and (w.grab_pointer == .asked or w.grab_pointer == .held);
}

/// A pointer event over another client's window while grabbed: not the
/// widgets'; a press (a wheel's aside) ends the menus, as a compositor's
/// popup_done.
fn awayPress(w: *Window, pressed: bool, detail: u32) Error!void {
    if (!pressed or xinput.press(detail) != .button) return;
    for (w.popups[0..w.popups_len]) |*pp| if (pp.ask.grab) try w.endPopup(pp);
}

/// Makes this window's popups on windows of their own what `asks` says
/// (`canPopup` first; `WindowFrame.Popup`, the window's pixels): each new
/// one an override-redirect window on the root (`popup.zig`) placed by
/// zui next to its anchor, on the monitor it is on; one whose anchor,
/// size, side, gap or margin changed moved (ConfigureWindow); the rest
/// destroyed, the newest first. The window's place on the root is asked
/// as the first opens (TranslateCoordinates, never waited for): until
/// it comes nothing is made, and its answer is a change
/// (`popup_changes`). A popup opening from another (`parent`) is made
/// once that one shows (`presentPopup`). While a menu (`grab`) is open
/// the pointer (XI2's master pointer, or the core one) and the keyboard
/// are grabbed with owner events, at the latest press's time: a press
/// elsewhere comes to the window, outside it; the last menu gone lets
/// them go. A grabbing popup ended by another client (`Place.done`)
/// stays closed until it is no longer asked for; a tooltip's is made
/// again. Input on a popup comes as the window's, at its place there.
// ponytail: a compositor that shadows popup menus (picom) may shadow
// the shadow zui draws.
pub fn syncPopups(w: *Window, asks: []const WindowFrame.Popup) Error!void {
    if (w.orphaned) return;
    if (w.retired) return w.closePopups();
    if (!w.canPopup()) {
        try w.closePopups();
        return;
    }
    if (w.place_owed) try w.askPlace();
    // Those not asked for, or asked differently: the newest first. One
    // the out buffer can't take now waits, so does the rest.
    var i = w.popups_len;
    while (i > 0) {
        i -= 1;
        const pp = &w.popups[i];
        const keep = for (asks) |a| {
            if (a.key != pp.ask.key) continue;
            break a.parent == pp.ask.parent and a.grab == pp.ask.grab and !(pp.done and !a.grab);
        } else false;
        if (!keep and !try w.dropPopup(i)) return;
    }
    const wanted = for (asks) |a| {
        if (a.key != 0) break true;
    } else false;
    // #949 review: not while the D-Bus input method waits for it.
    if (!wanted and w.popups_len == 0 and !w.wantsOrigin()) w.forgetOrigin();
    for (asks) |a| {
        if (a.key == 0) continue;
        if (w.popupOf(a.key)) |pp| {
            try w.reposition(pp, a);
            if (pp.cursor != w.cursor_xid and !pp.destroyed and w.room(16)) {
                try w.cursorOn(pp.xid, w.cursor_xid);
                pp.cursor = w.cursor_xid;
            }
            continue;
        }
        // The one it opens from must show first; the caller syncs again.
        if (a.parent != 0) {
            const over = w.popupOf(a.parent) orelse continue;
            if (!over.mapped or over.done) continue;
        }
        if (w.popups_len == max_popups) {
            if (!w.popups_warned) log.warn("more than {d} popups open: the rest left out", .{max_popups});
            w.popups_warned = true;
            continue;
        }
        if (w.origin == null) {
            // Asked for this opening (one on its way for an earlier one:
            // asked again after it).
            if ((!w.asking(.origin) or w.origin_asked != w.origin_epoch) and w.room(16)) try w.ask(.origin);
            continue;
        }
        try w.openPopup(a);
    }
    try w.grabs();
}

/// Popup `key`; null for none.
fn popupOf(w: *Window, key: u64) ?*popup.Popup {
    for (w.popups[0..w.popups_len]) |*pp| if (pp.ask.key == key) return pp;
    return null;
}

/// The popup whose window is `xid`, while it is ours.
fn popupByXid(w: *Window, xid: u32) ?*popup.Popup {
    for (w.popups[0..w.popups_len]) |*pp| if (pp.xid == xid and !pp.destroyed) return pp;
    return null;
}

/// Where input on `xid` goes in the window's pixels: the window's own
/// at 0, 0; a popup's at its place there; null for windows not ours.
fn inputOffset(w: *const Window, xid: u32) ?[2]f32 {
    if (xid == w.window) return .{ 0, 0 };
    const o = w.origin orelse return null;
    for (w.popups[0..w.popups_len]) |*pp| if (pp.xid == xid and !pp.destroyed) {
        const at = pp.placed.window();
        return .{ @floatFromInt(at[0] - o[0]), @floatFromInt(at[1] - o[1]) };
    };
    return null;
}

/// Bytes a popup's opening sends at most, WM_CLASS aside.
const open_bytes = 256;

/// The most times a menu's refused grabs are asked again an opening
/// (#936): three asks in all.
const max_grab_retries = 2;

/// Opens popup `a`: its colormap and GC with the first, then its
/// window, its type, WM_TRANSIENT_FOR, its pointer events and cursor.
/// Nothing when the out buffer can't take all of it now (a sync owed:
/// `room`), nor without XIDs for all it makes (`OutOfIds`).
fn openPopup(w: *Window, a: WindowFrame.Popup) Error!void {
    const c = w.conn;
    const top = w.firstWindow();
    const bytes = open_bytes + 24 + wire.pad4(top.class_len);
    if (!w.room(bytes)) return;
    try c.reserve(bytes);
    const visual = w.argb_visual.?;
    const max = c.setup.maximum_request_length;
    var buf: [64]u8 = undefined;
    // Every XID first: none sent, none kept, unless all of them are.
    const colormap = if (w.popup_colormap == 0) try c.newId() else w.popup_colormap;
    const xid = try c.newId();
    const gc_id = if (w.popup_gc == 0) try c.newId() else w.popup_gc;
    if (w.popup_colormap == 0) {
        var cm = wire.Writer.begin(&buf, 78, 0); // CreateColormap, alloc None
        cm.card32(colormap);
        cm.card32(w.root);
        cm.card32(visual);
        _ = try c.send(try cm.finish(max), &.{});
        w.popup_colormap = colormap;
    }
    const placed = popup.place(a, w.origin.?, w.monitors[0..w.monitors_len], .{ c.setup.screen.width, c.setup.screen.height });
    const mask: u32 = popup.ExposureMask | popup.StructureNotifyMask | @as(u32, if (w.xi == null) core_pointer else 0);
    _ = try c.send(popup.createWindow(&buf, xid, w.root, placed.window(), visual, w.popup_colormap, mask), &.{});
    w.popups[w.popups_len] = .{ .ask = a, .xid = xid, .placed = placed, .cursor = w.cursor_xid };
    w.popups_len += 1;
    w.popup_changes +%= 1;
    if (w.popup_gc == 0) {
        var gc = wire.Writer.begin(&buf, 55, 0); // CreateGC
        gc.card32(gc_id);
        gc.card32(xid);
        gc.values(&.{.{ 0x10000, 0 }}, false); // graphics-exposures off
        _ = try c.send(try gc.finish(max), &.{});
        w.popup_gc = gc_id;
    }
    // #936: typed by what it is; the app's WM_CLASS once it has one.
    const kind = if (!a.grab) w.atoms.net_wm_window_type_tooltip else switch (a.kind) {
        .menu => w.atoms.net_wm_window_type_popup_menu,
        .dropdown_menu => w.atoms.net_wm_window_type_dropdown_menu,
        .combo => w.atoms.net_wm_window_type_combo,
    };
    try w.changePropertyOn(xid, w.atoms.net_wm_window_type, p.atom, 32, std.mem.asBytes(&kind));
    try w.changePropertyOn(xid, p.wm_transient_for, p.window, 32, std.mem.asBytes(&w.window));
    if (top.class_len > 0) try w.changePropertyOn(xid, p.wm_class, p.string, 8, top.class[0..top.class_len]);
    if (w.xi) |x| {
        var b24: [24]u8 = undefined;
        _ = try c.send(xinput.selectWindow(&b24, x.major, xid, w.xi_minor), &.{});
    }
    if (w.cursor_xid != 0) try w.cursorOn(xid, w.cursor_xid);
}

/// Places popup `pp` again for `a`: moved when its place changed (the
/// app hears it, and draws it there once told: `popupPlaces`); where it
/// was while the out buffer has no room for the move.
fn reposition(w: *Window, pp: *popup.Popup, a: WindowFrame.Popup) Error!void {
    pp.ask = a;
    const placed = popup.place(a, w.origin.?, w.monitors[0..w.monitors_len], .{ w.conn.setup.screen.width, w.conn.setup.screen.height });
    if (std.meta.eql(placed, pp.placed)) return;
    if (!pp.destroyed) {
        if (!w.room(28)) return;
        var buf: [28]u8 = undefined;
        pp.configure_seq = try w.conn.send(popup.configureWindow(&buf, pp.xid, placed.window()), &.{});
    }
    pp.placed = placed;
    pp.reported = false;
    w.popup_changes +%= 1;
}

/// A popup's ConfigureNotify from the server (another client moved it):
/// its place from then on. Its size stays ours: another client can't
/// make us allocate pixels for any size it likes; what it shows past
/// them is the window's background.
fn popupConfigured(w: *Window, pp: *popup.Popup, b: *const [32]u8) void {
    const m = pp.placed.margin;
    const x: i32 = @as(i16, @bitCast(card16(b, 16)));
    const y: i32 = @as(i16, @bitCast(card16(b, 18)));
    const placed: popup.Placed = .{ .box = .{ x + m, y + m, pp.placed.box[2], pp.placed.box[3] }, .margin = m };
    if (std.meta.eql(placed, pp.placed)) return;
    pp.placed = placed;
    pp.reported = false;
    w.popup_changes +%= 1;
}

/// Popup `pp` ended by someone else: done (`Place.done`), the grabs let
/// go if it was the last menu.
fn endPopup(w: *Window, pp: *popup.Popup) Error!void {
    if (pp.done) return;
    pp.done = true;
    w.popup_changes +%= 1;
    try w.grabs();
}

/// Destroys popup `i` (unless another client did), keeping the others'
/// order; with the last one gone the window's place is asked again at
/// the next opening. False, nothing changed, when the out buffer can't
/// take its DestroyWindow now (a sync owed).
fn dropPopup(w: *Window, i: usize) Error!bool {
    const pp = w.popups[i];
    if (!pp.destroyed) {
        if (!w.room(8)) return false;
        var buf: [8]u8 = undefined;
        var dw = wire.Writer.begin(&buf, 4, 0); // DestroyWindow
        dw.card32(pp.xid);
        _ = try w.conn.send(try dw.finish(w.conn.setup.maximum_request_length), &.{});
    }
    std.mem.copyForwards(popup.Popup, w.popups[i .. w.popups_len - 1], w.popups[i + 1 .. w.popups_len]);
    w.popups_len -= 1;
    w.gpa.free(pp.pixels);
    w.popup_changes +%= 1;
    if (w.popups_len == 0 and !w.wantsOrigin()) w.forgetOrigin();
    w.fingersGone(pp.xid);
    // Ours: the server's UnmapNotify, the crossings, then DestroyNotify.
    if (!pp.destroyed and w.pointer_in == pp.xid) {
        w.leftDestroyed(pp.xid);
        w.leave_until = pp.xid;
    }
    return true;
}

/// Destroys every popup, the newest first (those the out buffer can't
/// take now at a later sync), and lets go of the grabs.
fn closePopups(w: *Window) Error!void {
    while (w.popups_len > 0) if (!try w.dropPopup(w.popups_len - 1)) break;
    try w.grabs();
}

/// The server couldn't say where the window is: popups stay in it from
/// then on (logged once), those open destroyed.
fn endNative(w: *Window, why: []const u8) Error!void {
    if (!w.native_off) log.info("{s}: popups stay in the window", .{why});
    w.native_off = true;
    w.popup_changes +%= 1;
    try w.closePopups();
}

/// The grabs as the popups want them: while a menu is open the keyboard
/// and the pointer (XI2's master pointer once its events named it, else
/// the core pointer without XI2), asked once each; with none, let go,
/// and a pointer left outside the window leaves.
// ponytail: with XI2 before any event named one, the first master
// pointer XIQueryDevice lists (not XIGetClientPointer's); a refused
// grab asked again only at input (`retryGrabs`), not on a timer.
fn grabs(w: *Window) Error!void {
    const want = for (w.popups[0..w.popups_len]) |*pp| {
        if (pp.ask.grab and !pp.done) break true;
    } else false;
    const top = w.firstWindow();
    if (want) {
        // One window's menus grab at a time (#929): another's end first,
        // its grabs let go before this one's are asked.
        if (top.grabber) |g| if (g != w) {
            for (g.popups[0..g.popups_len]) |*pp| if (pp.ask.grab) try g.endPopup(pp);
            if (top.grabber == g) return; // its ungrabs didn't fit yet
        };
        // #930: the fingers down are the menu's no more.
        if (top.grabber == null) top.cancelTouches();
        top.grabber = w;
        const keyboard = w.grab_keyboard == .none;
        const pointer = w.grab_pointer == .none and (w.xi == null or top.pointer_device != null);
        if ((keyboard or pointer) and !w.room(16 + 28)) return;
        if (keyboard) {
            try w.ask(.grab_keyboard);
            w.grab_keyboard = .asked;
        }
        if (pointer) {
            w.grab_device = if (w.xi != null) top.pointer_device else null;
            try w.ask(.grab_pointer);
            w.grab_pointer = .asked;
        }
        return;
    }
    const pointer = w.grab_pointer == .asked or w.grab_pointer == .held;
    const keyboard = w.grab_keyboard == .asked or w.grab_keyboard == .held;
    // The next opening tries afresh.
    w.grab_tries = 0;
    w.grab_logged = false;
    if ((pointer or keyboard) and !w.room(12 + 8)) return;
    if (top.grabber == w) top.grabber = null;
    // Grabs asked again while one was on its way, or owed for room:
    // not now.
    w.again.remove(.grab_pointer);
    w.again.remove(.grab_keyboard);
    w.asks_owed.remove(.grab_pointer);
    w.asks_owed.remove(.grab_keyboard);
    if (pointer) try w.releaseGrab(.grab_pointer);
    w.grab_pointer = .none;
    if (keyboard) try w.releaseGrab(.grab_keyboard);
    w.grab_keyboard = .none;
    // Grabbed, the pointer outside came to the window: it's gone (a
    // leave held already: owed once).
    if (pointer and !w.held_leave) if (w.pointer_at) |at| if (at.x < 0 or at.y < 0 or at.x >= @as(f32, @floatFromInt(w.width)) or at.y >= @as(f32, @floatFromInt(w.height))) w.leave();
}

/// Whether another of the app's windows has `a`'s grab asked or held.
fn grabbedElsewhere(w: *Window, a: Ask) bool {
    var it = w.each();
    while (it.next()) |x| if (x != w and (if (a == .grab_pointer) x.grab_pointer else x.grab_keyboard) != .none) return true;
    return false;
}

/// Lets the pointer's (XI2's device, else the core's) or the keyboard's
/// grab go, at CurrentTime.
fn releaseGrab(w: *Window, a: Ask) Error!void {
    const max = w.conn.setup.maximum_request_length;
    if (a == .grab_pointer) {
        var buf: [12]u8 = undefined;
        if (w.grab_device) |dev| {
            _ = try w.conn.send(xinput.ungrabDevice(&buf, w.xi.?.major, dev, 0), &.{});
        } else {
            var r = wire.Writer.begin(&buf, 27, 0); // UngrabPointer, CurrentTime
            r.card32(0);
            _ = try w.conn.send(try r.finish(max), &.{});
        }
        return;
    }
    var buf: [8]u8 = undefined;
    var r = wire.Writer.begin(&buf, 32, 0); // UngrabKeyboard, CurrentTime
    r.card32(0);
    _ = try w.conn.send(try r.finish(max), &.{});
}

/// A key or a button (pressed or let go) at server `time`: the grabs
/// the server refused of the menus open asked again (#936: another
/// client's grab may have ended), at most `max_grab_retries` times an
/// opening. At that input's time: an earlier one may be before the last
/// grab's (GrabInvalidTime).
fn retryGrabs(w: *Window, time: u32) Error!void {
    const top = w.firstWindow();
    const g = top.grabber orelse return;
    if (g.grab_tries >= max_grab_retries) return;
    var again = false;
    inline for (.{ &g.grab_pointer, &g.grab_keyboard }) |grab| if (grab.* == .refused) {
        grab.* = .none;
        again = true;
    };
    if (!again) return;
    g.grab_tries += 1;
    const latest = top.input_time;
    top.input_time = time;
    defer top.input_time = latest;
    try g.grabs();
}

/// XFIXES' SelectionNotify (#936) of the compositing manager's
/// selection: owned, or its owner gone (its window destroyed, its
/// client closed). Every window hears it: popups of
/// their own from now on, or in the window (`canPopup`), those open
/// destroyed at the next sync.
fn compositorChanged(w: *Window, b: *const [32]u8) void {
    const on = b[1] == 0 and card32(b, 8) != 0;
    if (on != w.composited) log.info("{s}", .{if (on) "a compositing manager started: popups on windows of their own" else "the compositing manager quit: popups in the window"});
    var it = w.everyWindow();
    while (it.next()) |x| if (x.composited != on) {
        x.composited = on;
        x.popup_changes +%= 1;
    };
}

/// The window may have moved (#936: a ConfigureNotify): its place on the
/// root asked again while popups are open, so they follow; #939: and,
/// once the server mapped it with RandR there, for its monitor's scale;
/// with no room in the out buffer, owed to the next sync or turn.
fn askPlace(w: *Window) Error!void {
    // #937: so too while the D-Bus input method has its caret.
    const popups = (w.popups_len > 0 and !w.native_off) or w.wantsOrigin();
    const scaled = w.wm_mapped and w.firstWindow().randr_ext != null and w.otherScale();
    // Not asked: not known (asked when a monitor or the setting changes).
    if (!scaled) w.place = null;
    if (!popups and !scaled) return;
    if (!w.room(32)) {
        w.place_owed = true;
        return;
    }
    w.place_owed = false;
    if (popups) try w.ask(.origin);
    if (scaled) try w.ask(.place);
}

/// The answers to the popups' questions: the window's place on the root
/// (another screen's, or an error: popups stay in the window), a grab's
/// status (refused: logged, the popup open ungrabbed).
fn takePopupAsk(w: *Window, a: Ask, bytes: ?[]const u8) Error!void {
    switch (a) {
        // An answer for an earlier opening: not this one's.
        // A new place (the window moved, #936): the popups follow at the
        // next sync (`reposition`).
        .origin => if (w.origin_asked != w.origin_epoch) {} else if (bytes) |b| if (b[1] == 1) {
            const at: [2]i32 = .{ std.mem.readInt(i16, b[12..14], .little), std.mem.readInt(i16, b[14..16], .little) };
            if (w.origin == null or !std.mem.eql(i32, &w.origin.?, &at)) w.popup_changes +%= 1;
            w.origin = at;
            try w.dbusWant();
        } else {
            w.origin_failed = true;
            try w.endNative("the window is on another screen");
        } else {
            w.origin_failed = true;
            try w.endNative("the X server couldn't say where the window is");
        },
        .grab_pointer, .grab_keyboard => {
            const g = if (a == .grab_pointer) &w.grab_pointer else &w.grab_keyboard;
            const status: u8 = if (bytes) |b| (if (a == .grab_pointer and w.grab_asked_xi) xinput.grabStatus(b) else b[1]) else 255;
            // Granted with nothing wanting it (its menu closed and no
            // ungrab after it): let go, unless another of the app's
            // windows grabs now (the grab is the client's: it moved).
            if (status == 0 and g.* == .none and !w.grabbedElsewhere(a)) try owedOk(w.releaseGrab(a));
            // Asked again meanwhile: the next answer is the grab's.
            if (g.* == .asked and !w.again.contains(a)) {
                if (status == 0) {
                    // #949 review: the fingers down since it was asked
                    // are the menu's no more (their ends dropped now).
                    if (a == .grab_pointer) w.firstWindow().cancelTouches();
                    g.* = .held;
                } else {
                    // Asked again at the next input (`retryGrabs`), a
                    // few times an opening.
                    if (w.grab_tries >= max_grab_retries and !w.grab_logged) log.info("the X server refused the {t} grab (status {d}): the popup stays open, ungrabbed", .{ a, status });
                    if (w.grab_tries >= max_grab_retries) w.grab_logged = true;
                    g.* = .refused;
                }
            }
        },
        else => unreachable,
    }
    try w.askAgain(a);
}

/// The window an enter (XI2's, else the core's) comes into: one of its
/// surfaces; null for any other message.
fn enterInto(w: *Window, b: []const u8) ?*Window {
    if (b.len < 32) return null;
    if (b[0] == wire.generic_event) {
        const x = w.xi orelse return null;
        if (b[1] != x.major or xinput.evtypeOf(b) != xinput.ev.enter) return null;
        const c = xinput.crossingEvent(b) orelse return null;
        return w.ownerOf(c.event, true);
    }
    if (w.xi != null or b[0] != 7) return null;
    return w.ownerOf(std.mem.readInt(u32, b[12..16], .little), true);
}

/// The pointer in at `x`, `y`: after a leave held, a motion (it went
/// from one of the window's surfaces to another).
fn crossIn(w: *Window, xid: u32, x: f32, y: f32) void {
    w.pointer_in = xid;
    if (w.held_leave) {
        w.held_leave = false;
        return w.motion(x, y);
    }
    w.enter(x, y);
}

/// The pointer left surface `xid` (held: `crossIn`).
fn leftSurface(w: *Window, xid: u32) void {
    if (w.pointer_in == xid) w.pointer_in = 0;
    w.held_leave = true;
}

/// Surface `xid` destroyed (#936) with the pointer in it: its Leave,
/// if one comes, names a surface the window no longer has; one is held,
/// as the pointer leaving it (an enter into the window after it is a
/// motion).
fn leftDestroyed(w: *Window, xid: u32) void {
    if (xid == 0 or w.pointer_in != xid) return;
    w.pointer_in = 0;
    w.held_leave = true;
}

/// A leave held with no enter after it: the pointer left (one for a
/// popup the app destroyed at its DestroyNotify, `drain`).
fn flushLeave(w: *Window) void {
    w.leave_until = 0;
    if (!w.held_leave) return;
    w.held_leave = false;
    w.leave();
}

/// Where each of this window's popups is (`syncPopups`), in the
/// window's pixels; allocated with `gpa`. A frame built with these
/// draws them there (`popupFrame`).
pub fn popupPlaces(w: *Window, gpa: std.mem.Allocator) error{OutOfMemory}![]WindowFrame.Place {
    const out = try gpa.alloc(WindowFrame.Place, w.popups_len);
    const o = w.origin orelse .{ 0, 0 };
    for (out, w.popups[0..w.popups_len]) |*pl, *pp| {
        const b = pp.placed.box;
        pl.* = .{ .key = pp.ask.key, .done = pp.done, .box = .{
            .x = @floatFromInt(b[0] - o[0]),
            .y = @floatFromInt(b[1] - o[1]),
            .w = @floatFromInt(b[2]),
            .h = @floatFromInt(b[3]),
        } };
        pp.reported = true;
    }
    return out;
}

/// A popup's pixels (`popupFrame`): `frame` to draw into, its top left
/// corner at `x`, `y` in the window's pixels (the box less the margin),
/// and whether it must be drawn whole (`fresh`: new pixels, or a put
/// that didn't fit).
pub const PopupFrame = struct { frame: Buffer, x: i32, y: i32, fresh: bool };

/// Pixels to draw popup `key` into, at the window's scale; null until a
/// frame was told its place (`popupPlaces`), and once it's done.
pub fn popupFrame(w: *Window, key: u64) Error!?PopupFrame {
    const pp = w.popupOf(key) orelse return null;
    if (pp.done or pp.destroyed or !pp.reported) return null;
    const at = pp.placed.window();
    if (pp.pixels_width != at[2] or pp.pixels_height != at[3]) {
        const px = try w.gpa.alloc(u32, @as(usize, @intCast(at[2])) * @as(usize, @intCast(at[3])));
        w.gpa.free(pp.pixels);
        pp.pixels = px;
        pp.pixels_width = at[2];
        pp.pixels_height = at[3];
        pp.drawn = false;
        pp.stale = true;
        w.fitOut();
    }
    const o = w.origin.?;
    return .{
        .frame = .{ .pixels = pp.pixels, .width = at[2], .height = at[3], .scale = w.scale(), .stride = @intCast(at[2]) },
        .x = at[0] - o[0],
        .y = at[1] - o[1],
        .fresh = pp.stale or !pp.drawn,
    };
}

/// Shows popup `key`'s frame (`popupFrame`): maps its window the first
/// time, then puts `damage` (null, or a fresh frame: all of it) there in
/// PutImage strips at depth 32. Popups opening from it can be made
/// after this (`syncPopups`).
// ponytail: popups go in strips, not through MIT-SHM (one segment
// sized to the largest would do); drawn at the window's scale.
pub fn presentPopup(w: *Window, key: u64, f: Buffer, damage: ?[]const Area) Error!void {
    _ = f; // the popup's own pixels, which `popupFrame` gave
    const pp = w.popupOf(key) orelse return;
    if (pp.done or pp.destroyed or pp.pixels.len == 0) return;
    if (!pp.mapped) {
        if (!w.room(8)) {
            pp.stale = true;
            return;
        }
        var buf: [8]u8 = undefined;
        var r = wire.Writer.begin(&buf, 8, 0); // MapWindow
        r.card32(pp.xid);
        _ = try w.conn.send(try r.finish(w.conn.setup.maximum_request_length), &.{});
        pp.mapped = true;
    }
    const all = [_]Area{.{ .x = 0, .y = 0, .width = pp.pixels_width, .height = pp.pixels_height }};
    const areas: []const Area = if (pp.stale or !pp.drawn) &all else damage orelse &all;
    pp.stale = false;
    for (areas) |a| if (!try w.putPopup(pp, a)) {
        pp.stale = true;
        break;
    };
    pp.drawn = true;
}

/// Puts area `a` of popup `pp`'s pixels in its window, clipped to them;
/// false when the out buffer had no room for all of it.
fn putPopup(w: *Window, pp: *popup.Popup, a: Area) Error!bool {
    const x0 = std.math.clamp(a.x, 0, pp.pixels_width);
    const y0 = std.math.clamp(a.y, 0, pp.pixels_height);
    const x1 = std.math.clamp(a.x +| a.width, x0, pp.pixels_width);
    const y1 = std.math.clamp(a.y +| a.height, y0, pp.pixels_height);
    if (x1 == x0 or y1 == y0) return true;
    return present_.putStrips(w.conn, w.scratch, pp.xid, w.popup_gc, 32, pp.pixels, @intCast(pp.pixels_width), .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 });
}

/// QueryPointer of `window` (#939: the root): where the pointer is.
fn queryPointer(buf: *[8]u8, window: u32) []const u8 {
    var r = wire.Writer.begin(buf, 38, 0);
    r.card32(window);
    return r.finish(2) catch unreachable;
}

/// TranslateCoordinates of `window`'s 0, 0 onto `root`: where it is.
fn translateOrigin(buf: *[16]u8, window: u32, root: u32) []const u8 {
    var r = wire.Writer.begin(buf, 40, 0);
    r.card32(window);
    r.card32(root);
    r.int16(0);
    r.int16(0);
    return r.finish(4) catch unreachable;
}

/// XFixesQueryVersion (#936): 5.0 asked.
fn xfixesQueryVersion(buf: *[12]u8, major: u8) []const u8 {
    var r = wire.Writer.begin(buf, major, 0);
    r.card32(5);
    r.card32(0);
    return r.finish(3) catch unreachable;
}

/// XFixesSelectSelectionInput (#936): `selection`'s SetSelectionOwner,
/// SelectionWindowDestroy and SelectionClientClose reported on `window`.
fn selectSelectionInput(buf: *[24]u8, major: u8, window: u32, sel: u32) []const u8 {
    var r = wire.Writer.begin(buf, major, 2);
    r.card32(window);
    r.card32(sel);
    r.card32(7);
    return r.finish(4) catch unreachable;
}

/// GrabPointer on `window` with owner events, the core pointer's events,
/// asynchronous, at `time`.
fn grabPointer(buf: *[24]u8, window: u32, time: u32) []const u8 {
    var r = wire.Writer.begin(buf, 26, 1);
    r.card32(window);
    r.card16(core_pointer);
    r.card8(1); // pointer mode Async
    r.card8(1); // keyboard mode Async
    r.card32(0); // confine-to None
    r.card32(0); // cursor None
    r.card32(time);
    return r.finish(6) catch unreachable;
}

/// GrabKeyboard on `window` with owner events, asynchronous, at `time`.
fn grabKeyboard(buf: *[16]u8, window: u32, time: u32) []const u8 {
    var r = wire.Writer.begin(buf, 31, 1);
    r.card32(window);
    r.card32(time);
    r.card8(1);
    r.card8(1);
    r.skip(2);
    return r.finish(4) catch unreachable;
}

const testing = std.testing;
const test_server = @import("test_server.zig");
const Fake = test_server.Fake;

/// A window on the fake server (test-only).
fn openOn(f: *Fake) !Window {
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w = try open(testing.allocator, c, "Hello");
    errdefer w.close();
    try settle(&w);
    return w;
}

/// Waits for the replies the window asked for after startup.
fn settle(w: *Window) !void {
    for (0..200) |_| {
        if (w.pending_len == 0) return;
        _ = try w.wait(10);
    }
    return error.Timeout;
}

/// The string data of a ChangeProperty request.
/// The last ChangeProperty of `atom`'s data (its first bytes), copied
/// into `buf`.
fn propertyData(f: *Fake, atom: u32, buf: *[test_server.Request.kept]u8) []const u8 {
    const r = findProperty(f, atom) orelse return "";
    const n = @min(r.card32(20) * (r.bytes[16] / 8), test_server.Request.kept - 24);
    @memcpy(buf[0..n], r.bytes[24..][0..n]);
    return buf[0..n];
}

fn findProperty(f: *Fake, atom: u32) ?test_server.Request {
    var reqs: [256]test_server.Request = undefined;
    var found: ?test_server.Request = null;
    for (f.requests(&reqs)) |r| if (r.opcode == 18 and r.card32(8) == atom) {
        found = r;
    };
    return found;
}

test "x11: open creates the window with ICCCM and EWMH properties, and maps it only at the first frame" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var pb: [test_server.Request.kept]u8 = undefined;
    try w.setAppId("org.example.Hello");
    try f.waitCount(18, null, 9);
    const cw = f.nth(1, null, 0).?;
    try testing.expectEqual(w.window, cw.card32(4));
    try testing.expectEqual(0x100, cw.card32(8)); // the root
    try testing.expectEqual(0x811, cw.card32(28)); // back-pixmap, bit gravity, event mask
    try testing.expectEqual(ExposureMask | StructureNotifyMask | KeyPressMask | KeyReleaseMask | FocusChangeMask | PropertyChangeMask, cw.card32(40));
    // The root's property changes heard (RESOURCE_MANAGER).
    const root_attrs = f.nth(2, null, 0).?;
    try testing.expectEqual([3]u32{ 0x100, 0x800, PropertyChangeMask }, [3]u32{ root_attrs.card32(4), root_attrs.card32(8), root_attrs.card32(12) });
    try testing.expectEqual(0, f.count(8, null)); // not mapped
    try testing.expectEqualStrings("Hello", propertyData(f, p.wm_name, &pb));
    try testing.expectEqualStrings("Hello", propertyData(f, f.atom("_NET_WM_NAME"), &pb));
    try testing.expectEqualStrings("org.example.Hello\x00org.example.Hello\x00", propertyData(f, p.wm_class, &pb));
    const protocols = propertyData(f, f.atom("WM_PROTOCOLS"), &pb);
    try testing.expectEqual(f.atom("WM_DELETE_WINDOW"), std.mem.readInt(u32, protocols[0..4], .little));
    try testing.expectEqual(f.atom("_NET_WM_PING"), std.mem.readInt(u32, protocols[4..8], .little));
    const pid = propertyData(f, f.atom("_NET_WM_PID"), &pb);
    try testing.expectEqual(@as(u32, @intCast(linux.getpid())), std.mem.readInt(u32, pid[0..4], .little));
    try testing.expect(findProperty(f, p.wm_client_machine) != null);
    try testing.expectEqual(f.atom("_NET_WM_WINDOW_TYPE_NORMAL"), std.mem.readInt(u32, propertyData(f, f.atom("_NET_WM_WINDOW_TYPE"), &pb)[0..4], .little));
    try testing.expectEqual(Event{ .resize = .{ .width = 800, .height = 600, .scale = 1 } }, w.nextEvent().?);
    try testing.expectError(error.InvalidAppId, w.setAppId("no spaces allowed"));

    // The first frame maps it, after WM_CLASS.
    const px = try w.frame();
    try w.present(px, null);
    try f.waitCount(8, null, 1);
    try testing.expect(f.nth(8, null, 0).?.seq > findProperty(f, p.wm_class).?.seq);
    const second = try w.frame();
    try testing.expect(!w.canDraw()); // paced: shared memory read, and a frame's time
    w.next_frame_ms = 0;
    w.shm.?.pending = 0;
    try w.present(second, &.{.{ .x = 0, .y = 0, .width = 1, .height = 1 }});
    try testing.expectEqual(1, f.count(8, null)); // once
}

test "x11: open fails cleanly part way, and out of memory anywhere leaks nothing" {
    {
        const f = try Fake.start(.{ .atom_zero = true });
        defer f.stop();
        try testing.expectError(error.Malformed, openOn(f));
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const f = try Fake.start(.{});
            defer f.stop();
            const c = try Connection.open(gpa, f.takeClient(), null, 0, 1000);
            var w = try open(gpa, c, "t");
            defer w.close();
            _ = try w.frame();
        }
    }.run, .{});
}

test "x11: a frame goes through shared memory, and the next waits for its completion" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const px = try w.frame();
    @memset(px.pixels, 0xff112233);
    try w.present(px, null);
    try f.waitCount(test_server.shm_major, present_.shm_attach_fd, 1);
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 1);
    const put_req = f.nth(test_server.shm_major, present_.shm_put_image, 0).?;
    try testing.expectEqual(800, put_req.card16(20)); // src width
    try testing.expectEqual(600, put_req.card16(22));
    try testing.expectEqual(0, f.count(72, null));
    // The server sees the frame in the memory it was given.
    const shared = linux.mmap(null, 4, .{ .READ = true }, .{ .TYPE = .SHARED }, f.shm_fd, 0);
    defer _ = linux.munmap(@ptrFromInt(shared), 4);
    try testing.expectEqual(0xff112233, @as(*const u32, @ptrFromInt(shared)).*);
    // No frame while the completion hasn't come.
    w.next_frame_ms = 0;
    try testing.expect(!w.canDraw());
    _ = try w.wait(1000);
    try testing.expectEqual(0, w.shm.?.pending);
    try testing.expect(w.canDraw());
    // A damaged area alone after.
    try w.present(px, &.{.{ .x = 10, .y = 20, .width = 30, .height = 40 }});
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 2);
    const second = f.nth(test_server.shm_major, present_.shm_put_image, 1).?;
    try testing.expectEqual(10, second.card16(16));
    try testing.expectEqual(20, second.card16(18));
    try testing.expectEqual(30, second.card16(20));
    try testing.expectEqual(40, second.card16(22));
}

/// The areas the fake's PutImages covered, as a mask of `width` ×
/// `height` (test-only), each pixel's count.
fn covered(f: *Fake, out: []u8, width: usize) !void {
    @memset(out, 0);
    var reqs: [1024]test_server.Request = undefined;
    for (f.requests(&reqs)) |r| if (r.opcode == 72) {
        const pw = r.card16(12);
        const ph = r.card16(14);
        const x: usize = r.card16(16);
        const y: usize = r.card16(18);
        try testing.expectEqual(24 + pw * ph * 4, r.len);
        for (0..ph) |j| for (0..pw) |i| {
            out[(y + j) * width + x + i] += 1;
        };
    };
}

test "x11: without MIT-SHM, frames go in strips that cover the damage exactly" {
    const f = try Fake.start(.{ .shm = false, .test_setup = .{ .max_request = 4096 / 4 } });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try testing.expectEqual(null, w.shm);
    try w.setSize(100, 50);
    const px = try w.frame();
    for (px.pixels, 0..) |*q, i| q.* = @intCast(i);
    try w.present(px, null);
    // 4096 bytes a request: 10 rows of 100 pixels each.
    try f.waitCount(72, null, 5);
    var mask: [100 * 50]u8 = undefined;
    try covered(f, &mask, 100);
    for (mask) |m| try testing.expectEqual(1, m);
    try testing.expect(w.canDraw() == false); // paced
    // A damaged area alone, then one past the edge, clipped.
    w.next_frame_ms = 0;
    try w.present(px, &.{ .{ .x = 3, .y = 4, .width = 5, .height = 6 }, .{ .x = 90, .y = 45, .width = 50, .height = 50 } });
    try f.waitCount(72, null, 7);
    try covered(f, &mask, 100);
    for (0..50) |y| for (0..100) |x| {
        const in_a = x >= 3 and x < 8 and y >= 4 and y < 10;
        const in_b = x >= 90 and y >= 45;
        try testing.expectEqual(@as(u8, 1) + @intFromBool(in_a) + @intFromBool(in_b), mask[y * 100 + x]);
    };
    // The pixels as they are in memory.
    const strip = f.nth(72, null, 5).?;
    try testing.expectEqual(4 * 100 + 3, std.mem.readInt(u32, strip.bytes[24..28], .little));
}

test "x11: MIT-SHM before 1.2 (no ShmAttachFd) is as none" {
    const f = try Fake.start(.{ .shm_minor = 1 });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try testing.expectEqual(null, w.shm);
}

test "x11: a row longer than a request is split in pieces" {
    const f = try Fake.start(.{ .shm = false, .test_setup = .{ .max_request = 4096 / 4 } });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setSize(2000, 3);
    const px = try w.frame();
    try w.present(px, null);
    // (4096 - 24) / 4 = 1018 pixels a request: two a row.
    try f.waitCount(72, null, 6);
    var mask: [2000 * 3]u8 = undefined;
    try covered(f, &mask, 2000);
    for (mask) |m| try testing.expectEqual(1, m);
    try testing.expectEqual(1018, f.nth(72, null, 0).?.card16(12));
    try testing.expectEqual(982, f.nth(72, null, 1).?.card16(12));
}

test "x11: shared memory refused, the frame goes again in strips and later ones too" {
    const f = try Fake.start(.{ .attach_fails = true });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const px = try w.frame();
    try w.present(px, null);
    try testing.expect(!w.needsCommit());
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 1);
    // The BadAccess, then the put's BadShmSeg.
    for (0..100) |_| if (w.shm.?.pending > 0) {
        _ = try w.wait(1000);
    };
    try testing.expect(w.shm.?.broken);
    try f.waitCount(72, null, 1); // the whole frame in strips
    try f.waitSeq(w.conn.sent); // all of it written
    w.next_frame_ms = 0;
    try testing.expect(w.canDraw());
    // The next frame whole, though only a corner changed: 8 strips of
    // 81 rows (a request's 256 KiB).
    try f.waitSeq(w.conn.sent);
    const before = f.count(72, null);
    try w.present(try w.frame(), &.{.{ .x = 0, .y = 0, .width = 2, .height = 2 }});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(before + 8, f.count(72, null));
    try testing.expectEqual(1, f.count(test_server.shm_major, present_.shm_put_image));
}

/// An event's 32 bytes (test-only).
fn ev(code: u8, fields: []const struct { usize, u32 }) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = code;
    for (fields) |x| std.mem.writeInt(u32, b[x[0]..][0..4], x[1], .little);
    return b;
}

fn configure(window: u32, width: u16, height: u16) [32]u8 {
    var b = ev(22, &.{ .{ 4, window }, .{ 8, window } });
    std.mem.writeInt(u16, b[20..22], width, .little);
    std.mem.writeInt(u16, b[22..24], height, .little);
    return b;
}

fn expose(window: u32, x: u16, y: u16, width: u16, height: u16) [32]u8 {
    var b = ev(12, &.{.{ 4, window }});
    for ([_]u16{ x, y, width, height }, 0..) |v, i| std.mem.writeInt(u16, b[8 + 2 * i ..][0..2], v, .little);
    return b;
}

test "x11: Expose puts the last frame back where it says" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    _ = w.nextEvent();
    f.send(&expose(w.window, 0, 0, 10, 10)); // before any frame: nothing
    _ = try w.wait(1000);
    _ = try w.frame(); // nor while the first is being drawn
    f.send(&expose(w.window, 0, 0, 10, 10));
    _ = try w.wait(1000);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, f.count(72, null));
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    const strips = f.count(72, null);
    f.send(&expose(w.window, 5, 6, 7, 8));
    _ = try w.wait(1000);
    try f.waitCount(72, null, strips + 1);
    const r = f.nth(72, null, -1).?;
    try testing.expectEqual([4]u16{ 7, 8, 5, 6 }, [4]u16{ r.card16(12), r.card16(14), r.card16(16), r.card16(18) });
    try testing.expectEqual(null, w.nextEvent()); // nothing for the app
}

test "x11: two events in one read: configures coalesced, order kept" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    _ = w.nextEvent();
    f.send(&(configure(w.window, 300, 200) ++ configure(w.window, 310, 210) ++ configure(w.window, 320, 220)));
    _ = try w.wait(1000);
    try testing.expectEqual(Event{ .resize = .{ .width = 320, .height = 220, .scale = 1 } }, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    // Expose and configure: the frame put back as it is in memory, then the size.
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    const strips = f.count(72, null);
    f.send(&(expose(w.window, 0, 0, 5, 5) ++ configure(w.window, 400, 300)));
    _ = try w.wait(1000);
    try f.waitCount(72, null, strips + 1);
    try testing.expectEqual(Event{ .resize = .{ .width = 400, .height = 300, .scale = 1 } }, w.nextEvent().?);
    // A size and a close, in the order they came.
    var del = ev(33, &.{ .{ 4, w.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    del[1] = 32;
    f.send(&(configure(w.window, 500, 400) ++ del));
    _ = try w.wait(1000);
    try testing.expectEqual(Event{ .resize = .{ .width = 500, .height = 400, .scale = 1 } }, w.nextEvent().?);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    f.send(&(del ++ configure(w.window, 600, 500)));
    _ = try w.wait(1000);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    try testing.expectEqual(Event{ .resize = .{ .width = 600, .height = 500, .scale = 1 } }, w.nextEvent().?);
    // Sizes clamped; another window's ignored.
    f.send(&(configure(w.window, 0, 0xffff) ++ configure(w.window + 1, 9, 9)));
    _ = try w.wait(1000);
    try testing.expectEqual(Event{ .resize = .{ .width = 1, .height = max_pixels, .scale = 1 } }, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
}

test "x11: WM_DELETE_WINDOW closes, _NET_WM_PING is answered to the root, others ignored" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    _ = w.nextEvent();
    var ping = ev(33, &.{ .{ 4, w.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("_NET_WM_PING") }, .{ 16, 1234 }, .{ 20, w.window } });
    ping[1] = 32;
    ping[0] |= 0x80; // sent by the window manager
    f.send(&ping);
    _ = try w.wait(1000);
    try f.waitCount(25, null, 1);
    const r = f.nth(25, null, 0).?;
    try testing.expectEqual(0x100, r.card32(4)); // to the root
    try testing.expectEqual(SubstructureNotifyMask | SubstructureRedirectMask, r.card32(8));
    try testing.expectEqual(33, r.bytes[12]);
    try testing.expectEqual(0x100, r.card32(16)); // its window the root
    try testing.expectEqual(1234, r.card32(28)); // the timestamp kept
    try testing.expectEqual(null, w.nextEvent());
    // Another protocol, format 8, another window, another type: nothing.
    var other = ev(33, &.{ .{ 4, w.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, 77 } });
    other[1] = 32;
    var format8 = ev(33, &.{ .{ 4, w.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    format8[1] = 8;
    var elsewhere = ev(33, &.{ .{ 4, w.window + 5 }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    elsewhere[1] = 32;
    var typed = ev(33, &.{ .{ 4, w.window }, .{ 8, 99 }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    typed[1] = 32;
    f.send(&(other ++ format8 ++ elsewhere ++ typed));
    _ = try w.wait(1000);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expectEqual(1, f.count(25, null));
}

test "x11: DestroyNotify ends the window: a close, no more frames" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    _ = w.nextEvent();
    f.send(&ev(17, &.{ .{ 4, w.window + 3 }, .{ 8, w.window + 3 } })); // another's
    _ = try w.wait(1000);
    try testing.expectEqual(null, w.nextEvent());
    f.send(&(ev(17, &.{ .{ 4, w.window }, .{ 8, w.window } }) ++ ev(17, &.{ .{ 4, w.window }, .{ 8, w.window } })));
    _ = try w.wait(1000);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expect(w.gone and !w.canDraw());
}

test "x11: titles cut on a character; WM_NORMAL_HINTS carry the size asked and the limits" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var pb: [test_server.Request.kept]u8 = undefined;
    var long: [max_title + 1]u8 = @splat('a');
    @memcpy(long[max_title - 1 ..][0..2], "é");
    try w.setTitle(&long);
    try f.waitCount(18, null, 11); // #933: XdndAware too
    try testing.expectEqual(max_title - 1, findProperty(f, p.wm_name).?.card32(20));

    try w.setLimits(.{ .min_width = 200, .min_height = 100 });
    try w.setSize(640, 480);
    try testing.expectEqual(640, w.width);
    _ = w.nextEvent();
    try testing.expectEqual(Event{ .resize = .{ .width = 640, .height = 480, .scale = 1 } }, w.nextEvent().?);
    try f.waitCount(12, null, 1);
    const cfg = f.nth(12, null, 0).?;
    try testing.expectEqual(0xc, cfg.card16(8));
    try testing.expectEqual([2]u32{ 640, 480 }, [2]u32{ cfg.card32(12), cfg.card32(16) });
    try f.waitSeq(w.conn.sent); // the hints after it
    var hints = propertyData(f, p.wm_normal_hints, &pb);
    try testing.expectEqual(18 * 4, hints.len);
    try testing.expectEqual(2 | 8 | 16, std.mem.readInt(u32, hints[0..4], .little));
    try testing.expectEqual(640, std.mem.readInt(u32, hints[12..16], .little));
    try testing.expectEqual(200, std.mem.readInt(u32, hints[20..24], .little));

    // Mapped: asked of the window manager, the size its ConfigureNotify's.
    try w.present(try w.frame(), null);
    try w.setSize(10_000_000, 300);
    try f.waitCount(12, null, 2);
    try testing.expectEqual(max_pixels, f.nth(12, null, 1).?.card32(12));
    try testing.expectEqual(640, w.width);
    try w.setLimits(.{ .max_width = 900 });
    try f.waitSeq(w.conn.sent);
    hints = propertyData(f, p.wm_normal_hints, &pb);
    try testing.expectEqual(2 | 8 | 32, std.mem.readInt(u32, hints[0..4], .little));
    try testing.expectEqual([2]u32{ 900, max_pixels }, [2]u32{ std.mem.readInt(u32, hints[28..32], .little), std.mem.readInt(u32, hints[32..36], .little) });
}

test "x11: a hostile server: errors logged once and passed over, unknown events ignored, a hang-up an error" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    _ = w.nextEvent();
    var err = ev(0, &.{});
    err[1] = 3; // BadWindow
    var unknown = ev(99, &.{});
    unknown[1] = 0xff;
    var reply = ev(1, &.{}); // a reply nobody waits for
    reply[1] = 0;
    const generic = ev(wire.generic_event, &.{.{ 4, 2 }}); // and 8 more bytes
    f.send(&(err ++ err ++ unknown ++ reply ++ generic ++ @as([8]u8, @splat(0xee))));
    _ = try w.wait(1000);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expect(w.logged.isSet(3));
    // A length past what any message has: Malformed.
    const huge = ev(1, &.{.{ 4, 0x1000_0000 }});
    f.send(&huge);
    try testing.expectError(error.Malformed, w.wait(1000));
}

test "x11: the server hanging up is Disconnected" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    f.hangUp();
    try testing.expectError(error.Disconnected, w.wait(1000));
}

test "x11: wait wakes for the wake fd and times out, cut to the next frame's time" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    defer for (sp) |fd| {
        _ = linux.close(fd);
    };
    w.wake_fd = sp[0];
    try testing.expect(!try w.wait(0));
    _ = linux.write(sp[1], "x", 1);
    try testing.expect(try w.wait(1000));
    var b: [1]u8 = undefined;
    _ = linux.read(sp[0], &b, 1);
    // Forever, but a frame is due soon: back by then.
    w.next_frame_ms = Connection.now() + 20;
    const t0 = Connection.now();
    try testing.expect(!try w.wait(null));
    try testing.expect(Connection.now() - t0 < 1000);
}

test "x11: a server that stops reading never blocks the frame loop; what's queued goes once it reads" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    _ = w.nextEvent();
    try w.setSize(2000, 1000); // 8 MB a frame: past any socket buffer
    try f.waitSeq(w.conn.sent);
    f.pause(true);
    const wake: linux.fd_t = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
    defer _ = linux.close(wake);
    w.wake_fd = wake;
    const px = try w.frame();
    @memset(px.pixels, 0xff445566);
    const t = Connection.now();
    try w.present(px, null);
    try testing.expect(Connection.now() - t < 1000);
    try testing.expect(w.conn.wantsWrite());
    w.next_frame_ms = 0;
    try testing.expect(!w.canDraw()); // its strips still queued
    // The loop still wakes.
    _ = linux.write(wake, std.mem.asBytes(&@as(u64, 1)), 8);
    try testing.expect(try w.wait(5000));
    try testing.expect(Connection.now() - t < 2000);
    w.wake_fd = -1; // taken (as `Ui.run`'s waker would)
    // Exposes meanwhile don't grow the buffer past its limit: the frame
    // is owed whole instead.
    for (0..4) |_| f.send(&expose(w.window, 0, 0, 2000, 1000));
    const until = Connection.now() + 10_000;
    while (!w.owed and Connection.now() < until) _ = try w.wait(10);
    try testing.expect(w.owed);
    try testing.expect(w.conn.queued() <= w.conn.out_limit);
    f.pause(false);
    while ((w.conn.wantsWrite() or w.owed) and Connection.now() < until) _ = try w.wait(100);
    try testing.expect(!w.owed and !w.conn.wantsWrite());
    try testing.expect(w.canDraw());
    try f.waitSeq(w.conn.sent);
    // Every pixel sent at least once, the last request whole.
    const last = f.nth(72, null, -1).?;
    try testing.expectEqual(f.seq, last.seq);
}

test "x11: DestroyNotify and ConfigureNotify another client sends are ignored" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    _ = w.nextEvent();
    var destroy_ev = ev(17, &.{ .{ 4, w.window }, .{ 8, w.window } });
    destroy_ev[0] |= 0x80;
    var size = configure(w.window, 300, 200);
    size[0] |= 0x80;
    f.send(&(destroy_ev ++ size));
    _ = try w.wait(1000);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expect(!w.gone);
    try testing.expectEqual(800, w.width);
}

test "x11: MIT-SHM that errs or announces impossible numbers is as none, never a failed open" {
    inline for (.{
        test_server.Options{ .shm_query_fails = .extension },
        test_server.Options{ .shm_query_fails = .version },
        test_server.Options{ .shm_announced = .{ 100, test_server.shm_first_event } },
        test_server.Options{ .shm_announced = .{ test_server.shm_major, 40 } },
        test_server.Options{ .shm_announced = .{ test_server.shm_major, 130 } },
    }) |o| {
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        try testing.expectEqual(null, w.shm);
    }
}

test "x11: a ShmCompletion that never comes: after its time the next frame goes whole (review of #938: into new memory)" {
    const f = try Fake.start(.{ .no_completion = true });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.present(try w.frame(), null);
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 1);
    w.next_frame_ms = 0;
    try testing.expect(!w.canDraw());
    // Another client's (synthetic) completion isn't the server's.
    var fake_done = ev(test_server.shm_first_event | 0x80, &.{.{ 12, w.shm.?.seg }});
    f.send(&fake_done);
    _ = try w.wait(100);
    try testing.expectEqual(1, w.shm.?.pending);
    // `wait` wakes when its time is up.
    const t = Connection.now();
    while (!w.canDraw()) _ = try w.wait(5000);
    try testing.expect(Connection.now() - t >= present_.Shm.completion_ms - 20);
    try testing.expect(Connection.now() - t < present_.Shm.completion_ms + 1000);
    const old_seg = w.shm.?.seg;
    try w.present(try w.frame(), &.{.{ .x = 0, .y = 0, .width = 1, .height = 1 }});
    try f.waitCount(test_server.shm_major, present_.shm_put_image, 2);
    const second = f.nth(test_server.shm_major, present_.shm_put_image, 1).?;
    try testing.expectEqual(800, second.card16(20)); // whole
    try testing.expectEqual(600, second.card16(22));
    try testing.expectEqual(1, w.shm.?.pending);
    // Review of #938: the server may still read the old memory, so the
    // frame was drawn into new memory under a segment of its own, and a
    // late completion of the old one isn't the new one's.
    try testing.expectEqual(2, f.count(test_server.shm_major, present_.shm_attach_fd));
    try testing.expect(second.card32(32) != old_seg);
    var late = ev(test_server.shm_first_event, &.{.{ 12, old_seg }});
    f.send(&late);
    _ = try w.wait(100);
    _ = try w.wait(100);
    try testing.expectEqual(1, w.shm.?.pending);
}

test "x11: a flood of events is handled a turn's worth at a time" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setSize(4, 4);
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    const before = f.count(72, null);
    var flood: [2 * max_messages * 32]u8 = undefined;
    for (0..2 * max_messages) |i| flood[i * 32 ..][0..32].* = expose(w.window, 0, 0, 1, 1);
    f.send(&flood);
    std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    _ = try w.wait(1000);
    try f.waitSeq(w.conn.sent);
    try testing.expect(f.count(72, null) - before <= max_messages);
    try testing.expect(w.conn.ready()); // the rest next turn, without waiting
    w.next_frame_ms = 0;
    const t = Connection.now();
    var turns: usize = 0;
    while (w.conn.ready() and turns < 10) : (turns += 1) try testing.expect(try w.wait(1000));
    try testing.expect(Connection.now() - t < 500);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2 * max_messages, f.count(72, null) - before);
}

test "x11: ShmAttachFd shares the memory read-only" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    _ = try w.frame();
    try f.waitCount(test_server.shm_major, present_.shm_attach_fd, 1);
    try testing.expectEqual(1, f.nth(test_server.shm_major, present_.shm_attach_fd, 0).?.bytes[8]);
}

test "x11: openFromEnv reaches the server in its socket dir with the host's cookie" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var host: linux.utsname = undefined;
    _ = linux.uname(&host);
    const name = std.mem.sliceTo(&host.nodename, 0);
    // An Xauthority file: another display's cookie, then ours.
    var xa: std.ArrayList(u8) = .empty;
    defer xa.deinit(testing.allocator);
    for ([_][2][]const u8{ .{ "8", "not-this-one" }, .{ "7", "0123456789abcdef" } }) |e| {
        for ([_][]const u8{ "\x01\x00", name, e[0], auth.name, e[1] }, 0..) |part, k| {
            if (k > 0) try xa.appendSlice(testing.allocator, &.{ @intCast(part.len >> 8), @truncate(part.len) });
            try xa.appendSlice(testing.allocator, part);
        }
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "xauth", .data = xa.items });
    var path_buf: [128]u8 = undefined;
    const xauth = try std.fmt.bufPrint(&path_buf, "{s}/xauth", .{dir});
    const f = try Fake.startAt(.{}, dir, 7);
    defer f.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DISPLAY", ":7");
    try env.put("XAUTHORITY", xauth);
    try env.put("TZ", "UTC");
    try env.put("DESKTOP_STARTUP_ID", "launcher-1_TIME42");
    var w = try openFromEnvIn(testing.allocator, &env, "t", dir);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try f.waitSetup();
    try f.waitSeq(w.conn.sent);
    const sid = propertyOn(f, w.window, f.atom("_NET_STARTUP_ID")).?;
    try testing.expectEqualStrings("launcher-1_TIME42", sid.bytes[24..][0..sid.card32(20)]);
    try testing.expectEqualStrings("0123456789abcdef", f.cookie());
    try testing.expectEqualStrings("UTC", w.zoneEnv().?.get("TZ").?);
    try testing.expectError(error.ConnectionRefused, openFromEnvIn(testing.allocator, &env, "t", "/nonexistent"));
}

/// An Xauthority entry (test-only).
const XauthEntry = struct { family: u16, address: []const u8, number: []const u8, data: []const u8 };

/// An Xauthority file of `entries` in `tmp`, its path in `buf`
/// (test-only).
fn writeXauth(tmp: *testing.TmpDir, entries: []const XauthEntry, buf: []u8) ![]const u8 {
    var xa: std.ArrayList(u8) = .empty;
    defer xa.deinit(testing.allocator);
    for (entries) |e| {
        try xa.appendSlice(testing.allocator, &.{ @intCast(e.family >> 8), @truncate(e.family) });
        for ([_][]const u8{ e.address, e.number, auth.name, e.data }) |part| {
            try xa.appendSlice(testing.allocator, &.{ @intCast(part.len >> 8), @truncate(part.len) });
            try xa.appendSlice(testing.allocator, part);
        }
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "xauth", .data = xa.items });
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/xauth", .{tmp.sub_path});
}

/// This host's name (test-only).
fn hostName(buf: *linux.utsname) []const u8 {
    _ = linux.uname(buf);
    return std.mem.sliceTo(&buf.nodename, 0);
}

/// Opens a window from `$DISPLAY` = `host`:`f.port - 6000` with the
/// Xauthority file at `xauth`, settled (test-only).
fn openTcp(f: *Fake, host: []const u8, xauth: []const u8, gpa: std.mem.Allocator) !Window {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var buf: [80]u8 = undefined;
    try env.put("DISPLAY", try std.fmt.bufPrint(&buf, "{s}:{d}", .{ host, f.port - Connection.tcp_port }));
    try env.put("XAUTHORITY", xauth);
    return openFromEnvIn(gpa, &env, "t", "/nonexistent");
}

test "x11: a display over TCP (#928): 127.0.0.1's cookie is this host's, no MIT-SHM asked, frames in strips, no fds" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fake.startTcp(.{}, .{ .ip4 = .{ 127, 0, 0, 1 } });
    defer f.stop();
    var uts: linux.utsname = undefined;
    var num: [8]u8 = undefined;
    const n = try std.fmt.bufPrint(&num, "{d}", .{f.port - Connection.tcp_port});
    var path_buf: [128]u8 = undefined;
    // xcb's rule: loopback is this host's FamilyLocal entry, not an
    // Internet one for 127.0.0.1.
    const xauth = try writeXauth(&tmp, &.{
        .{ .family = auth.family_internet, .address = &.{ 127, 0, 0, 1 }, .number = n, .data = "internet-loopbak" },
        .{ .family = auth.family_local, .address = hostName(&uts), .number = n, .data = "0123456789abcdef" },
    }, &path_buf);
    var w = try openTcp(f, "127.0.0.1", xauth, testing.allocator);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try settle(&w);
    try testing.expectEqual(Connection.Transport.tcp, w.conn.transport);
    try testing.expectEqualStrings("0123456789abcdef", f.cookie());
    try testing.expectEqual(null, w.shm);
    try testing.expectEqual(0, f.count(test_server.shm_major, null));
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    try testing.expect(f.count(72, null) > 0);
    try testing.expectEqual(0, f.fdsReceived());
}

test "x11: over TCP to 127.0.0.2 the FamilyInternet entry is the cookie, this host's passed over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fake.startTcp(.{}, .{ .ip4 = .{ 127, 0, 0, 2 } });
    defer f.stop();
    var uts: linux.utsname = undefined;
    var num: [8]u8 = undefined;
    const n = try std.fmt.bufPrint(&num, "{d}", .{f.port - Connection.tcp_port});
    var path_buf: [128]u8 = undefined;
    const xauth = try writeXauth(&tmp, &.{
        .{ .family = auth.family_local, .address = hostName(&uts), .number = n, .data = "local-decoy-0000" },
        .{ .family = auth.family_internet, .address = &.{ 127, 0, 0, 3 }, .number = n, .data = "another-address0" },
        .{ .family = auth.family_internet, .address = &.{ 127, 0, 0, 2 }, .number = n, .data = "fedcba9876543210" },
    }, &path_buf);
    var w = try openTcp(f, "127.0.0.2", xauth, testing.allocator);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try settle(&w);
    try testing.expectEqualStrings("fedcba9876543210", f.cookie());
}

test "x11: over TCP to [::1], and localhost to ::1 when 127.0.0.1 refuses" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var v6: [16]u8 = @splat(0);
    v6[15] = 1;
    var uts: linux.utsname = undefined;
    var path_buf: [128]u8 = undefined;
    for ([_][]const u8{ "[::1]", "localhost" }) |host| {
        const f = try Fake.startTcp(.{}, .{ .ip6 = v6 });
        defer f.stop();
        // The same port on 127.0.0.1 bound, not listening: refused.
        const v4 = try test_server.tcpListener(.{ .ip4 = .{ 127, 0, 0, 1 } }, f.port, false);
        defer _ = linux.close(v4);
        var num: [8]u8 = undefined;
        const n = try std.fmt.bufPrint(&num, "{d}", .{f.port - Connection.tcp_port});
        const xauth = try writeXauth(&tmp, &.{
            .{ .family = auth.family_local, .address = hostName(&uts), .number = n, .data = "0123456789abcdef" },
        }, &path_buf);
        var w = try openTcp(f, host, xauth, testing.allocator);
        defer w.close();
        f.flusher = w.conn;
        defer f.flusher = null;
        try settle(&w);
        try settle(&w);
        try testing.expectEqual(Connection.Transport.tcp, w.conn.transport);
        try testing.expectEqualStrings("0123456789abcdef", f.cookie());
    }
}

test "x11: out of memory opening a display over TCP fails cleanly at every allocation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const xauth = try writeXauth(&tmp, &.{.{ .family = auth.family_wild, .address = "", .number = "", .data = "0123456789abcdef" }}, &path_buf);
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        const f = try Fake.startTcp(.{}, .{ .ip4 = .{ 127, 0, 0, 1 } });
        defer f.stop();
        var w = openTcp(f, "127.0.0.1", xauth, failing.allocator()) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        w.close();
        if (!failing.has_induced_failure) break;
    } else return error.TestUnexpectedResult;
}

/// A core KeyPress or KeyRelease for `w` (test-only).
fn keyEvent_(w: *const Window, pressed: bool, keycode: u8, state: u16, time: u32) [32]u8 {
    var b = ev(if (pressed) 2 else 3, &.{ .{ 4, time }, .{ 12, w.window } });
    b[1] = keycode;
    std.mem.writeInt(u16, b[28..30], state, .little);
    return b;
}

/// Sends `bytes`, then waits until the window has taken `n` events
/// (test-only).
fn sendWait(f: *Fake, w: *Window, bytes: []const u8) !void {
    f.send(bytes);
    _ = try w.wait(1000);
}

/// The events the window has, in a list (test-only).
fn takeAll(w: *Window, buf: []Event) []Event {
    var n: usize = 0;
    while (w.nextEvent()) |e| {
        if (e == .resize) continue;
        if (n < buf.len) buf[n] = e;
        n += 1;
    }
    return buf[0..@min(n, buf.len)];
}

/// The text typed among `events`, joined (test-only).
fn typedText(events: []const Event, buf: []u8) []const u8 {
    var n: usize = 0;
    for (events) |e| if (e == .text) {
        @memcpy(buf[n..][0..e.text.len], e.text.bytes[0..e.text.len]);
        n += e.text.len;
    };
    return buf[0..n];
}

const tk = xkb.test_keys;

test "x11: open asks XKB, XI2 and RENDER, the keymap and devices after startup, never waiting" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try f.waitSeq(w.conn.sent);
    for ([_][2]u8{
        .{ test_server.xkb_major, xkb.op.use_extension },
        .{ test_server.xkb_major, xkb.op.per_client_flags },
        .{ test_server.xkb_major, xkb.op.select_events },
        .{ test_server.xkb_major, xkb.op.get_controls },
        .{ test_server.xkb_major, xkb.op.get_map },
        .{ test_server.xi_major, xinput.op.query_version },
        .{ test_server.xi_major, xinput.op.query_device },
        .{ test_server.render_major, cursor_.op.query_version },
        .{ test_server.render_major, cursor_.op.query_pict_formats },
    }) |r| try testing.expectEqual(1, f.count(r[0], r[1]));
    try testing.expectEqual(2, f.count(test_server.xi_major, xinput.op.select_events)); // the window and the root
    try testing.expect(w.keys.keymap != null);
    try testing.expect(w.detectable);
    try testing.expectEqual(0x31, w.render.?.format);
    try testing.expectEqual(7, w.devices.len);
    try testing.expectEqual(400, w.keys.delay);
    try testing.expectEqual(25, w.keys.rate);
}

test "x11: keys: named and typed by the server's keymap, Shift and the group from the state; synthetic and keycodes under 8 dropped" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var evs: [32]Event = undefined;
    var tb: [64]u8 = undefined;
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 10));
    try sendWait(f, &w, &keyEvent_(&w, false, tk.a, 0, 11));
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 1, 12)); // Shift
    try sendWait(f, &w, &keyEvent_(&w, false, tk.a, 1, 13));
    try sendWait(f, &w, &keyEvent_(&w, true, tk.q, 1 << 13, 14)); // the second group
    try sendWait(f, &w, &keyEvent_(&w, false, tk.q, 1 << 13, 15));
    var fake_key = keyEvent_(&w, true, tk.e, 0, 16);
    fake_key[0] |= 0x80; // another client's
    try sendWait(f, &w, &fake_key);
    try sendWait(f, &w, &keyEvent_(&w, true, 3, 0, 17));
    const got = takeAll(&w, &evs);
    try testing.expectEqualStrings("aAй", typedText(got, &tb));
    try testing.expectEqual(@import("../key.zig").Key.a, got[0].key.sym);
    try testing.expectEqual(tk.a - 8, got[0].key.code);
    try testing.expectEqual(14, w.input_time);
    var keys_seen: usize = 0;
    for (got) |e| keys_seen += @intFromBool(e == .key);
    try testing.expectEqual(6, keys_seen);
}

test "x11: a held key repeats at the server's rate; the server's own repeats dropped; without detectable autorepeat they pass" {
    {
        const f = try Fake.start(.{ .shm = false, .repeat_delay = 30, .repeat_interval = 10 });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 1));
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 2)); // the server's repeat
        const t0 = Connection.now();
        var repeats: usize = 0;
        var presses: usize = 0;
        while (repeats < 2 and Connection.now() - t0 < 2000) {
            _ = try w.wait(100);
            while (w.nextEvent()) |e| if (e == .key) {
                if (e.key.repeat) repeats += 1 else presses += 1;
            };
        }
        try testing.expectEqual(2, repeats);
        try testing.expectEqual(1, presses);
        try sendWait(f, &w, &keyEvent_(&w, false, tk.a, 0, 3));
        try testing.expectEqual(null, w.keys.timeout(Connection.now()));
    }
    {
        const f = try Fake.start(.{ .shm = false, .detectable = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 1));
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 2));
        var evs: [8]Event = undefined;
        var tb: [8]u8 = undefined;
        try testing.expectEqualStrings("aa", typedText(takeAll(&w, &evs), &tb));
        try testing.expectEqual(null, w.keys.timeout(Connection.now()));
    }
}

/// An XKB event of `kind` (test-only).
fn xkbEvent_(kind: u8, mods: u8, group: u8) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = test_server.xkb_first_event;
    b[1] = kind;
    b[9] = mods;
    b[13] = group;
    return b;
}

test "x11: XKB's StateNotify sets the modifiers and group; another client's is ignored" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var fake_state = xkbEvent_(2, 1, 1);
    fake_state[0] |= 0x80;
    try sendWait(f, &w, &fake_state);
    try testing.expect(!w.keys.currentMods().shift);
    try sendWait(f, &w, &xkbEvent_(2, 4, 1)); // Control, the second group
    try testing.expect(w.keys.currentMods().ctrl);
    try testing.expectEqual(1, w.keys.group);
}

/// A FocusIn or FocusOut (test-only).
fn focusEvent_(w: *const Window, in: bool, detail: u8) [32]u8 {
    var b = ev(if (in) 9 else 10, &.{.{ 4, w.window }});
    b[1] = detail;
    return b;
}

test "x11: focus: FocusIn and FocusOut once each; a child's, or another client's, changes nothing" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var evs: [8]Event = undefined;
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    try testing.expect(w.activated);
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 1));
    try sendWait(f, &w, &focusEvent_(&w, false, notify_inferior));
    try testing.expect(w.activated);
    var other = focusEvent_(&w, false, 3);
    other[0] |= 0x80;
    try sendWait(f, &w, &other);
    try testing.expect(w.activated);
    try sendWait(f, &w, &focusEvent_(&w, false, 3));
    try testing.expect(!w.activated);
    try testing.expect(!w.down.isSet(tk.a)); // pressed again after: a press, not a repeat
    const got = takeAll(&w, &evs);
    try testing.expectEqual(Event.keyboard_enter, got[0]);
    try testing.expectEqual(Event.keyboard_leave, got[got.len - 1]);
    var focus_events: usize = 0;
    for (got) |e| focus_events += @intFromBool(e == .keyboard_enter or e == .keyboard_leave);
    try testing.expectEqual(2, focus_events);
}

test "x11: the keymap asked again when it changes: one on its way, asked once more; one that doesn't read keeps the last" {
    const f = try Fake.start(.{ .shm = false, .maps_broken_from = 1 });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const km = w.keys.keymap.?.keys.ptr;
    // Three changes in one read: one GetMap on its way, one more after it.
    var three: [96]u8 = undefined;
    @memcpy(three[0..32], &xkbEvent_(1, 0, 0)); // MapNotify
    @memcpy(three[32..64], &xkbEvent_(0, 0, 0)); // NewKeyboardNotify
    @memcpy(three[64..96], &xkbEvent_(1, 0, 0));
    f.send(&three);
    _ = try w.wait(1000);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(3, f.count(test_server.xkb_major, xkb.op.get_map)); // startup's, two more
    try testing.expectEqual(0, w.again.count());
    try testing.expectEqual(km, w.keys.keymap.?.keys.ptr); // the broken ones didn't replace it
    try sendWait(f, &w, &xkbEvent_(3, 0, 0)); // ControlsNotify
    try settle(&w);
    try testing.expectEqual(3, f.count(test_server.xkb_major, xkb.op.get_controls)); // startup's, the new keyboard's, this one's
    var evs: [4]Event = undefined;
    var tb: [8]u8 = undefined;
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 1));
    try testing.expectEqualStrings("a", typedText(takeAll(&w, &evs), &tb));
}

test "x11: without XKEYBOARD the window opens, keys come by code alone" {
    const f = try Fake.start(.{ .shm = false, .xkb = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try testing.expectEqual(null, w.xkb_ext);
    try testing.expectEqual(0, f.count(test_server.xkb_major, null));
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 1, 1));
    var evs: [4]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(Event.Key{ .code = tk.a - 8, .mods = .{ .shift = true }, .pressed = true }, got[0].key);
    // Its events' number is no extension's then: never taken for XKB's.
    try sendWait(f, &w, &xkbEvent_(2, 4, 1));
    try testing.expect(!w.keys.currentMods().ctrl);
}

test "x11: Compose sequences from the Compose file, through zui.Window's setComposeEnv" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Compose", .data = "<Multi_key> <a> <e> : \"æ\"\n" });
    var pb: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}/Compose", .{tmp.sub_path});
    var sw: @import("../system_window.zig").Window = .{ .x11 = try openOn(f) };
    defer sw.close();
    const w = &sw.x11;
    f.flusher = w.conn;
    sw.setComposeEnv(.{ .xcomposefile = path });
    for ([_]u8{ tk.compose, tk.a, tk.e }) |c| {
        try sendWait(f, w, &keyEvent_(w, true, c, 0, 1));
        try sendWait(f, w, &keyEvent_(w, false, c, 0, 2));
    }
    var evs: [16]Event = undefined;
    var tb: [16]u8 = undefined;
    try testing.expectEqualStrings("æ", typedText(takeAll(w, &evs), &tb));
}

const TestPointer = xinput.TestPointer;

/// An XI2 event for `w` (test-only).
fn sendXi(f: *Fake, w: *Window, tp: TestPointer) !void {
    var q = tp;
    if (q.window == 0) q.window = w.window;
    var b: [512]u8 = undefined;
    try sendWait(f, w, xinput.testPointer(&b, test_server.xi_major, q));
}

test "x11: XI2's pointer: crossings, motion in fractions, buttons with the modifiers held; others' windows and emulated wheels passed over" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var b: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 1, 2, 0));
    try sendXi(f, &w, .{ .x = 10.5, .y = 20.25 });
    for ([_]u32{ 1, 3, 2, 8, 9 }, 0..) |b_, i| {
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = b_, .x = 10.5, .y = 20.25, .mods = 4, .time = @intCast(100 + i) });
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = b_, .x = 10.5, .y = 20.25, .time = 200 });
    }
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 4, .flags = xinput.pointer_emulated });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .window = w.window + 1 });
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.leave, w.window, 0, 0, notify_inferior));
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.leave, w.window, 0, 0, 0));
    var evs: [32]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqual(13, got.len);
    try testing.expectEqual(Event.Point{ .x = 1, .y = 2 }, got[0].pointer_enter);
    try testing.expectEqual(Event.Point{ .x = 10.5, .y = 20.25 }, got[1].pointer_motion);
    for ([_]Event.MouseButton{ .left, .right, .middle, .back, .forward }, 0..) |which, i| {
        const down = got[2 + 2 * i].pointer_button;
        try testing.expectEqual(which, down.button);
        try testing.expect(down.pressed and down.mods.ctrl);
        try testing.expectEqual(10.5, down.x);
        try testing.expect(!got[3 + 2 * i].pointer_button.pressed);
    }
    try testing.expectEqual(Event.pointer_leave, got[12]);
    try testing.expectEqual(104, w.input_time); // presses only
}

test "x11: XI2 smooth scrolling: a wheel's valuator in notches, a touchpad's in pixels; the first after entering sets the baseline" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var b: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 0, 0, 0));
    try sendXi(f, &w, .{ .source = 6, .valuators = &.{.{ 2, 10 }} });
    try sendXi(f, &w, .{ .source = 6, .valuators = &.{.{ 2, 12 }} });
    try sendXi(f, &w, .{ .source = 7, .valuators = &.{.{ 3, 100 }} });
    try sendXi(f, &w, .{ .source = 7, .valuators = &.{.{ 3, 75 }} });
    // A device change (another device's classes): a new baseline.
    var dc: [128]u8 = @splat(0);
    dc[0] = wire.generic_event;
    dc[1] = test_server.xi_major;
    std.mem.writeInt(u16, dc[8..10], xinput.ev.device_changed, .little);
    try sendWait(f, &w, &dc);
    try sendXi(f, &w, .{ .source = 7, .valuators = &.{.{ 3, 50 }} });
    var evs: [16]Event = undefined;
    var scrolls: [4]Event.Scroll = undefined;
    var n: usize = 0;
    for (takeAll(&w, &evs)) |e| if (e == .scroll) {
        scrolls[n] = e.scroll;
        n += 1;
    };
    try testing.expectEqual(2, n);
    try testing.expectEqual(Event.Scroll{ .x = 0, .y = 30, .steps_y = 2, .source = .wheel }, scrolls[0]);
    try testing.expectEqual(Event.Scroll{ .x = 0, .y = -7.5, .source = .finger }, scrolls[1]);
}

test "x11: XI2 events that lie about their lengths, or come from another extension, are nothing" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var b: [512]u8 = undefined;
    const good = xinput.testPointer(&b, test_server.xi_major, .{ .evtype = xinput.ev.button_press, .detail = 1, .window = w.window, .valuators = &.{.{ 2, 1 }} });
    var bad: [512]u8 = undefined;
    // Masks longer than the event, the wrong major, cut short (its
    // length field says so too).
    for ([_]struct { at: usize, v: u8 }{ .{ .at = 48, .v = 0xff }, .{ .at = 50, .v = 0xff }, .{ .at = 1, .v = 77 }, .{ .at = 84, .v = 0xff } }) |m| {
        @memcpy(bad[0..good.len], good);
        bad[m.at] = m.v;
        try sendWait(f, &w, bad[0..good.len]);
    }
    @memcpy(bad[0..good.len], good);
    std.mem.writeInt(u32, bad[4..8], 0, .little);
    try sendWait(f, &w, bad[0..32]);
    var evs: [8]Event = undefined;
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    try sendWait(f, &w, good);
    try testing.expectEqual(1, takeAll(&w, &evs).len);
}

test "x11: a new device hierarchy asks the devices again" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var h: [64]u8 = @splat(0);
    h[0] = wire.generic_event;
    h[1] = test_server.xi_major;
    std.mem.writeInt(u16, h[8..10], xinput.ev.hierarchy, .little);
    var other = h;
    other[0] |= 0x80;
    try sendWait(f, &w, &other);
    try sendWait(f, &w, &h);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, f.count(test_server.xi_major, xinput.op.query_device));
    try testing.expectEqual(7, w.devices.len);
}

/// A core pointer event (test-only).
fn coreButton(w: *const Window, code: u8, detail: u8, x: i16, y: i16, state: u16) [32]u8 {
    var b = ev(code, &.{ .{ 4, 50 }, .{ 12, w.window } });
    b[1] = detail;
    std.mem.writeInt(i16, b[24..26], x, .little);
    std.mem.writeInt(i16, b[26..28], y, .little);
    std.mem.writeInt(u16, b[28..30], state, .little);
    return b;
}

test "x11: without XI2 the core pointer events: buttons, the wheel's buttons as notches, motion, crossings" {
    const f = try Fake.start(.{ .shm = false, .xi_minor = 0, .xi = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const cw = f.nth(1, null, 0).?;
    try testing.expectEqual(core_pointer, cw.card32(40) & core_pointer);
    try sendWait(f, &w, &coreButton(&w, 7, 0, 3, 4, 0));
    try sendWait(f, &w, &coreButton(&w, 6, 0, 5, -6, 0));
    try sendWait(f, &w, &coreButton(&w, 4, 3, 5, 6, 1));
    try sendWait(f, &w, &coreButton(&w, 4, 5, 5, 6, 0));
    try sendWait(f, &w, &coreButton(&w, 5, 5, 5, 6, 0)); // a notch's release: nothing
    try sendWait(f, &w, &coreButton(&w, 8, 0, 0, 0, 0));
    var evs: [8]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqual(5, got.len);
    try testing.expectEqual(Event.Point{ .x = 3, .y = 4 }, got[0].pointer_enter);
    try testing.expectEqual(Event.Point{ .x = 5, .y = -6 }, got[1].pointer_motion);
    try testing.expectEqual(Event.MouseButton.right, got[2].pointer_button.button);
    try testing.expect(got[2].pointer_button.mods.shift);
    try testing.expectEqual(Event.Scroll{ .x = 0, .y = 15, .steps_y = 1, .source = .wheel }, got[3].scroll);
    try testing.expectEqual(Event.pointer_leave, got[4]);
}

test "x11: a key and a button in one read keep their order" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var b: [512]u8 = undefined;
    var both: [512]u8 = undefined;
    @memcpy(both[0..32], &keyEvent_(&w, true, tk.a, 0, 1));
    const xi = xinput.testPointer(&b, test_server.xi_major, .{ .evtype = xinput.ev.button_press, .detail = 1, .window = w.window });
    @memcpy(both[32..][0..xi.len], xi);
    @memcpy(both[32 + xi.len ..][0..32], &keyEvent_(&w, false, tk.a, 0, 2));
    try sendWait(f, &w, both[0 .. 64 + xi.len]);
    var evs: [8]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqual(4, got.len);
    try testing.expect(got[0] == .key and got[0].key.pressed);
    try testing.expect(got[1] == .text);
    try testing.expect(got[2] == .pointer_button);
    try testing.expect(got[3] == .key and !got[3].key.pressed);
}

test "x11: cursors from the theme through RENDER, made once a shape; none in the theme, or RENDER's refusal, the window manager's" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "icons/t/cursors");
    const file = try xcursor.testFile(&.{.{ .size = 24, .w = 4, .h = 3, .xhot = 3, .yhot = 1, .fill = 0xff102030 }});
    defer testing.allocator.free(file);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "icons/t/cursors/xterm", .data = file });
    var pb: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}/icons", .{tmp.sub_path});
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setCursorEnv(.{ .theme = "t", .path = path });
    try w.setCursor(.text);
    try w.setCursor(.default); // not in the theme: the parent's
    try w.setCursor(.text);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(test_server.render_major, cursor_.op.create_cursor));
    const cc = f.nth(test_server.render_major, cursor_.op.create_cursor, 0).?;
    try testing.expectEqual([2]u16{ 3, 1 }, [2]u16{ cc.card16(12), cc.card16(14) }); // the hotspot
    try testing.expectEqual(1, f.count(test_server.render_major, cursor_.op.free_picture));
    try testing.expectEqual(1, f.count(54, null)); // FreePixmap
    try testing.expectEqual(1, f.count(60, null)); // FreeGC
    const pm = f.nth(53, null, 0).?;
    try testing.expectEqual(32, pm.bytes[1]);
    // The default first (not in the theme), then text, default, text.
    var cursors: [4]u32 = undefined;
    // The first ChangeWindowAttributes is the root's (its property changes).
    for (&cursors, 0..) |*c, i| c.* = f.nth(2, null, @intCast(i + 1)).?.card32(12);
    try testing.expectEqual([4]u32{ 0, cc.card32(4), 0, cc.card32(4) }, cursors);
    try testing.expectEqual(5, f.count(2, null));
    // Another theme: the cursors made freed, the window's own again.
    try w.setCursorEnv(.{ .theme = "none", .path = "/nonexistent" });
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(95, null)); // FreeCursor
    try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
}

test "x11: RENDER refusing a cursor leaves the window manager's; without RENDER, or before 0.5, none is made" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "icons/t/cursors");
    const file = try xcursor.testFile(&.{.{ .size = 24, .w = 2, .h = 2 }});
    defer testing.allocator.free(file);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "icons/t/cursors/xterm", .data = file });
    var pb: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}/icons", .{tmp.sub_path});
    for ([_]test_server.Options{
        .{ .shm = false, .cursor_fails = true },
        .{ .shm = false, .render = false },
        .{ .shm = false, .render_minor = 4 },
        .{ .shm = false, .argb = false },
    }, 0..) |o, i| {
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.setCursorEnv(.{ .theme = "t", .path = path });
        try w.setCursor(.text);
        _ = try w.wait(100);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(@as(usize, @intFromBool(i == 0)), f.count(test_server.render_major, cursor_.op.create_cursor));
        if (i == 0) {
            try testing.expect(w.render.?.broken);
            try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
            try w.setCursor(.default);
            try w.setCursor(.text);
            try f.waitSeq(w.conn.sent);
            try testing.expectEqual(1, f.count(test_server.render_major, cursor_.op.create_cursor));
        } else try testing.expectEqual(1, f.count(2, null)); // the root's alone
    }
}

test "x11: out of memory at any allocation: open fails cleanly, or the keymap is left out until it changes" {
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
        var w = open(failing.allocator(), c, "t") catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        defer w.close();
        f.flusher = w.conn;
        try settle(&w);
        if (!failing.has_induced_failure) break;
        // What went missing comes back when the server says it changed.
        failing.fail_index = std.math.maxInt(usize);
        try sendWait(f, &w, &xkbEvent_(1, 0, 0));
        try settle(&w);
        try testing.expect(w.keys.keymap != null);
    } else return error.TestUnexpectedResult;
}

/// What an app sees of a key event (test-only): headless and X11 alike.
const Seen = struct { kind: std.meta.Tag(Event), pressed: bool = false, repeat: bool = false, sym: @import("../key.zig").Key = .unknown, text: u8 = 0 };

fn seen(e: Event) ?Seen {
    return switch (e) {
        .key => |x| .{ .kind = .key, .pressed = x.pressed, .repeat = x.repeat, .sym = x.sym },
        .text => |t| .{ .kind = .text, .text = t.bytes[0] },
        else => null,
    };
}

test "x11: a key pressed, held and let go reaches the app as on a headless window" {
    var want: [16]Seen = undefined;
    var n_want: usize = 0;
    {
        var h = try @import("../headless/Window.zig").open(testing.allocator, 4, 4, 1);
        defer h.close();
        h.repeat_delay = 30;
        h.repeat_rate = 100;
        h.pressKey(.{ .sym = .a, .code = tk.a - 8, .pressed = true }, "a");
        var repeats: usize = 0;
        while (repeats < 2) {
            h.advance(10);
            _ = try h.wait(null);
            while (h.nextEvent()) |e| if (seen(e)) |s| {
                want[n_want] = s;
                n_want += 1;
                repeats += @intFromBool(s.repeat and s.kind == .key);
            };
        }
        h.releaseKey();
        while (h.nextEvent()) |e| if (seen(e)) |s| {
            want[n_want] = s;
            n_want += 1;
        };
    }
    var got: [16]Seen = undefined;
    var n_got: usize = 0;
    {
        const f = try Fake.start(.{ .shm = false, .repeat_delay = 30, .repeat_interval = 10 });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 1));
        var repeats: usize = 0;
        const t0 = Connection.now();
        while (repeats < 2 and Connection.now() - t0 < 2000) {
            _ = try w.wait(100);
            while (w.nextEvent()) |e| if (seen(e)) |s| {
                got[n_got] = s;
                n_got += 1;
                repeats += @intFromBool(s.repeat and s.kind == .key);
            };
        }
        try sendWait(f, &w, &keyEvent_(&w, false, tk.a, 0, 2));
        while (w.nextEvent()) |e| if (seen(e)) |s| {
            got[n_got] = s;
            n_got += 1;
        };
    }
    try testing.expectEqualSlices(Seen, want[0..n_want], got[0..n_got]);
}

test "x11: a keymap the server refuses: keys come by code, then the next change asks again" {
    const f = try Fake.start(.{ .shm = false, .maps_refused = 1 });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try testing.expectEqual(null, w.keys.keymap);
    try sendWait(f, &w, &xkbEvent_(1, 0, 0));
    try settle(&w);
    try testing.expectEqual(2, f.count(test_server.xkb_major, xkb.op.get_map));
    try testing.expect(w.keys.keymap != null);
}

test "x11: a touchscreen's emulated button presses click; only emulated wheel buttons are passed over" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .flags = xinput.pointer_emulated, .x = 3, .y = 4 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .flags = xinput.pointer_emulated, .x = 3, .y = 4 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 5, .flags = xinput.pointer_emulated });
    var evs: [8]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqual(2, got.len);
    try testing.expect(got[0].pointer_button.pressed and got[0].pointer_button.button == .left);
    try testing.expect(!got[1].pointer_button.pressed);
}

test "x11: NotifyPointer focus is the window's without an EWMH window manager, not with one" {
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try sendWait(f, &w, &focusEvent_(&w, true, notify_pointer));
        try testing.expect(w.activated);
        try sendWait(f, &w, &focusEvent_(&w, false, notify_pointer));
        try testing.expect(!w.activated);
    }
    {
        const f = try Fake.start(.{ .shm = false, .wm = true });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try sendWait(f, &w, &focusEvent_(&w, true, notify_pointer));
        try testing.expect(!w.activated);
        try sendWait(f, &w, &focusEvent_(&w, true, 3));
        try sendWait(f, &w, &focusEvent_(&w, false, notify_pointer));
        try testing.expect(w.activated);
    }
}

test "x11: a click-to-focus grab: crossings of a grab or ungrab, XI2's and the core's, are no leave; focus while grabbed changes nothing" {
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        var b: [128]u8 = undefined;
        try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 1, 2, 0));
        const out = xinput.testCrossing(&b, test_server.xi_major, xinput.ev.leave, w.window, 1, 2, 0);
        b[18] = 1; // NotifyGrab
        try sendWait(f, &w, out);
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 1, .y = 2 });
        const back = xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 1, 2, 0);
        b[18] = 2; // NotifyUngrab
        try sendWait(f, &w, back);
        var evs: [8]Event = undefined;
        const got = takeAll(&w, &evs);
        try testing.expectEqual(2, got.len);
        try testing.expect(got[0] == .pointer_enter);
        try testing.expect(got[1] == .pointer_button);
    }
    {
        const f = try Fake.start(.{ .shm = false, .xi = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try sendWait(f, &w, &coreButton(&w, 7, 0, 3, 4, 0));
        var out = coreButton(&w, 8, 0, 3, 4, 0);
        out[30] = 1;
        try sendWait(f, &w, &out);
        try sendWait(f, &w, &coreButton(&w, 4, 1, 3, 4, 0));
        var back = coreButton(&w, 7, 0, 3, 4, 0);
        back[30] = 2;
        try sendWait(f, &w, &back);
        var evs: [8]Event = undefined;
        const got = takeAll(&w, &evs);
        try testing.expectEqual(2, got.len);
        try testing.expect(got[0] == .pointer_enter);
        try testing.expect(got[1] == .pointer_button);
    }
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        var grabbed = focusEvent_(&w, true, 3);
        grabbed[8] = 3; // NotifyWhileGrabbed
        try sendWait(f, &w, &grabbed);
        try testing.expect(!w.activated);
        try sendWait(f, &w, &focusEvent_(&w, true, 3));
        grabbed[0] = 10;
        try sendWait(f, &w, &grabbed);
        try testing.expect(w.activated);
    }
}

test "x11: a new keyboard asks the repeat controls again too" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try sendWait(f, &w, &xkbEvent_(0, 0, 0)); // NewKeyboardNotify
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, f.count(test_server.xkb_major, xkb.op.get_controls));
    try testing.expectEqual(2, f.count(test_server.xkb_major, xkb.op.get_map));
}

/// Fails allocation `at` alone (test-only; `FailingAllocator` fails every
/// one from its index on, so a keymap asked again in the same turn would
/// fail too).
const OnceFailing = struct {
    child: std.mem.Allocator,
    at: usize = std.math.maxInt(usize),
    n: usize = 0,
    failed: bool = false,

    fn allocator(o: *OnceFailing) std.mem.Allocator {
        return .{ .ptr = o, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        defer o.n += 1;
        if (o.n == o.at) {
            o.failed = true;
            return null;
        }
        return o.child.rawAlloc(len, alignment, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        return o.child.rawResize(mem, alignment, new_len, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        return o.child.rawRemap(mem, alignment, new_len, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        o.child.rawFree(mem, alignment, ra);
    }
};

test "x11: a keymap out of memory is asked again on the next turns, a few times at most" {
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var failing: OnceFailing = .{ .child = testing.allocator };
        const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
        var w = try open(failing.allocator(), c, "t");
        defer w.close();
        f.flusher = w.conn;
        failing.at = failing.n; // the keymap's first allocation, alone
        for (0..200) |_| {
            _ = try w.wait(10);
            if (failing.failed) break;
        }
        try testing.expect(failing.failed);
        for (0..20) |_| _ = try w.wait(10);
        try settle(&w);
        try testing.expect(w.keys.keymap != null);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(2, f.count(test_server.xkb_major, xkb.op.get_map));
    }
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
        const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
        var w = try open(failing.allocator(), c, "t");
        defer w.close();
        f.flusher = w.conn;
        failing.fail_index = failing.alloc_index; // every allocation from here fails
        for (0..40) |_| _ = try w.wait(10);
        try f.waitSeq(w.conn.sent);
        try testing.expect(w.keys.keymap == null);
        try testing.expectEqual(1 + max_map_retries, f.count(test_server.xkb_major, xkb.op.get_map));
    }
}

/// A theme folder with an `xterm` cursor of `side` pixels a side
/// (test-only); its path in `buf`.
fn testTheme(tmp: *std.testing.TmpDir, side: u32, buf: []u8) ![]const u8 {
    try tmp.dir.createDirPath(testing.io, "icons/t/cursors");
    const file = try xcursor.testFile(&.{.{ .size = 24, .w = side, .h = side }});
    defer testing.allocator.free(file);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "icons/t/cursors/xterm", .data = file });
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/icons", .{tmp.sub_path});
}

test "x11: a depth-32 pixmap the screen refuses is the cursor failing: the window manager's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [256]u8 = undefined;
    const path = try testTheme(&tmp, 2, &pb);
    const f = try Fake.start(.{ .shm = false, .pixmap_fails = true });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setCursorEnv(.{ .theme = "t", .path = path });
    try w.setCursor(.text);
    for (0..5) |_| _ = try w.wait(10);
    try f.waitSeq(w.conn.sent);
    try testing.expect(w.render.?.broken);
    try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
}

test "x11: a cursor larger than a request is the window manager's; one the out buffer can't take now waits for the next setCursor" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [256]u8 = undefined;
    const path = try testTheme(&tmp, 40, &pb);
    {
        const f = try Fake.start(.{ .shm = false, .test_setup = .{ .max_request = 1024 } });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.setCursorEnv(.{ .theme = "t", .path = path });
        try w.setCursor(.text);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(0, f.count(test_server.render_major, cursor_.op.create_cursor));
        try testing.expectEqual(0, f.nth(2, null, -1).?.card32(12));
    }
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.setCursorEnv(.{ .theme = "t", .path = path });
        const limit = w.conn.out_limit;
        w.conn.out_limit = w.conn.queued() + 64;
        try w.setCursor(.text);
        w.conn.out_limit = limit;
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(0, f.count(test_server.render_major, cursor_.op.create_cursor));
        try w.setCursor(.text);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(1, f.count(test_server.render_major, cursor_.op.create_cursor));
    }
}

test "x11: replies that never come: open returns, keys by code, the pointer works, wait keeps its timeout" {
    const f = try Fake.start(.{ .shm = false, .unanswered = true });
    defer f.stop();
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w = try open(testing.allocator, c, "t");
    f.flusher = w.conn;
    defer w.close();
    for (0..5) |_| _ = try w.wait(10);
    while (w.nextEvent()) |_| {}
    const t0 = Connection.now();
    try testing.expect(!try w.wait(50));
    try testing.expect(Connection.now() - t0 >= 40);
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 1));
    try sendXi(f, &w, .{ .x = 5, .y = 6 });
    var evs: [4]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(Event.Key{ .code = tk.a - 8, .pressed = true }, got[0].key);
    try testing.expectEqual(Event.Point{ .x = 5, .y = 6 }, got[1].pointer_motion);
}

test "x11: extensions that won't do: XKB unsupported or numbered oddly, XI2 refused or before 2.0, RENDER refused" {
    for ([_]test_server.Options{
        .{ .shm = false, .xkb_supported = false },
        .{ .shm = false, .xkb_event = 50 },
        .{ .shm = false, .xkb_event = 130 },
        .{ .shm = false, .xi_refused = true },
        .{ .shm = false, .xi_version = 1 },
        .{ .shm = false, .render_refused = true },
    }, 0..) |o, i| {
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try testing.expectEqual(i < 3, w.xkb_ext == null);
        try testing.expectEqual(i == 3 or i == 4, w.xi == null);
        try testing.expectEqual(i == 5, w.render == null);
        const cw = f.nth(1, null, 0).?;
        try testing.expectEqual(w.xi == null, cw.card32(40) & core_pointer != 0);
    }
}

test "x11: core keys, buttons and crossings for another window are passed over" {
    const f = try Fake.start(.{ .shm = false, .xi = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var key = keyEvent_(&w, true, tk.a, 0, 1);
    std.mem.writeInt(u32, key[12..16], w.window + 1, .little);
    try sendWait(f, &w, &key);
    for ([_]u8{ 4, 5, 6, 7, 8 }) |code| {
        var b = coreButton(&w, code, 1, 1, 1, 0);
        std.mem.writeInt(u32, b[12..16], w.window + 1, .little);
        try sendWait(f, &w, &b);
    }
    var evs: [4]Event = undefined;
    try testing.expectEqual(0, takeAll(&w, &evs).len);
}

/// The EWMH hints a window manager supports in the tests (#791).
const all_supported: []const []const u8 = &.{ "_NET_WM_STATE", "_NET_WM_STATE_MAXIMIZED_VERT", "_NET_WM_STATE_MAXIMIZED_HORZ", "_NET_WM_STATE_FULLSCREEN", "_NET_WM_MOVERESIZE", "_NET_ACTIVE_WINDOW", "_GTK_SHOW_WINDOW_MENU" };

/// A ClientMessage SendEvent's type and data (test-only).
const Sent = struct { dest: u32, mask: u32, window: u32, type: u32, data: [5]u32 };

fn sentOf(r: test_server.Request) Sent {
    var d: [5]u32 = undefined;
    for (&d, 0..) |*x, i| x.* = r.card32(24 + 4 * i);
    return .{ .dest = r.card32(4), .mask = r.card32(8), .window = r.card32(16), .type = r.card32(20), .data = d };
}

/// The ClientMessages of `type` the window sent (test-only).
fn sentOfType(f: *Fake, @"type": u32, out: []Sent) []Sent {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| if (r.opcode == 25 and r.bytes[12] == 33 and r.card32(20) == @"type" and n < out.len) {
        out[n] = sentOf(r);
        n += 1;
    };
    return out[0..n];
}

/// GetProperty requests for `atom` (test-only).
fn getPropertyCount(f: *Fake, atom: u32) usize {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| n += @intFromBool(r.opcode == 20 and r.card32(8) == atom);
    return n;
}

fn atomList(comptime n: usize, atoms: [n]u32) [n * 4]u8 {
    return @bitCast(atoms);
}

/// The 4-byte words of a ChangeProperty's data (test-only).
fn words(data: []const u8, out: []u32) []u32 {
    const n = @min(data.len / 4, out.len);
    for (out[0..n], 0..) |*x, i| x.* = std.mem.readInt(u32, data[4 * i ..][0..4], .little);
    return out[0..n];
}

test "x11: Xft.dpi 192 opens at scale 2: the window, its hints and frames in pixels, sizes asked in logical ones" {
    const f = try Fake.start(.{ .shm = false, .resources = "Xft.antialias: 1\nXft.dpi:\t192\n" });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try testing.expectEqual(240, w.scale120);
    const cw = f.nth(1, null, 0).?;
    try testing.expectEqual([2]u16{ 1600, 1200 }, [2]u16{ cw.card16(16), cw.card16(18) });
    try testing.expectEqual(Event{ .resize = .{ .width = 1600, .height = 1200, .scale = 2 } }, w.nextEvent().?);
    try testing.expectEqual([2]i32{ default_width, default_height }, [2]i32{ w.restore_width, w.restore_height });
    const px = try w.frame();
    try testing.expectEqual([3]f32{ 1600, 1200, 2 }, [3]f32{ @floatFromInt(px.width), @floatFromInt(px.height), px.scale });
    try w.setLimits(.{ .min_width = 200, .min_height = 100 });
    try w.setSize(640, 480);
    try testing.expectEqual(Event{ .resize = .{ .width = 1280, .height = 960, .scale = 2 } }, w.nextEvent().?);
    try testing.expectEqual([2]i32{ 640, 480 }, [2]i32{ w.restore_width, w.restore_height });
    try f.waitCount(12, null, 1);
    const cfg = f.nth(12, null, -1).?;
    try testing.expectEqual([2]u32{ 1280, 960 }, [2]u32{ cfg.card32(12), cfg.card32(16) });
    var pb: [test_server.Request.kept]u8 = undefined;
    var hw: [18]u32 = undefined;
    const hints = words(propertyData(f, p.wm_normal_hints, &pb), &hw);
    try testing.expectEqual([4]u32{ 1280, 960, 400, 200 }, [4]u32{ hints[3], hints[4], hints[5], hints[6] });
    // Configures are pixels; the size come back to is logical.
    try sendWait(f, &w, &configure(w.window, 1000, 701));
    try testing.expectEqual([2]i32{ 500, 351 }, [2]i32{ w.restore_width, w.restore_height });
}

test "x11: Xft.dpi changed at run time: the scale follows, the window keeps its pixels, the pointer is where it was" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setLimits(.{ .min_width = 100, .min_height = 100 });
    var b: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 10, 20, 0));
    while (w.nextEvent()) |_| {}
    // Another client's PropertyNotify: nothing asked.
    const asked = getPropertyCount(f, p.resource_manager);
    var fake_notify = test_server.propertyNotify(w.root, p.resource_manager, false);
    fake_notify[0] |= 0x80;
    try sendWait(f, &w, &fake_notify);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(asked, getPropertyCount(f, p.resource_manager));
    // One on another window isn't the root's.
    try sendWait(f, &w, &test_server.propertyNotify(w.window, p.resource_manager, false));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(asked, getPropertyCount(f, p.resource_manager));
    f.setProperty(w.root, p.resource_manager, p.string, 8, "Xft.dpi: 144\n", true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(180, w.scale120);
    try testing.expectEqual(Event{ .resize = .{ .width = 800, .height = 600, .scale = 1.5 } }, w.nextEvent().?);
    try testing.expectEqual(Event{ .pointer_motion = .{ .x = 10, .y = 20 } }, w.nextEvent().?);
    try testing.expectEqual([2]i32{ 533, 400 }, [2]i32{ w.restore_width, w.restore_height });
    try f.waitSeq(w.conn.sent);
    var pb: [test_server.Request.kept]u8 = undefined;
    var hw: [18]u32 = undefined;
    const hints = words(propertyData(f, p.wm_normal_hints, &pb), &hw);
    try testing.expectEqual([2]u32{ 150, 150 }, [2]u32{ hints[5], hints[6] });
    // A property of another type: no dpi, scale 1.
    f.setProperty(w.root, p.resource_manager, p.cardinal, 8, "Xft.dpi: 192\n", true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(120, w.scale120);
}

test "x11: a RESOURCE_MANAGER that isn't STRING is no resources, even from a server sending it whatever was asked" {
    const f = try Fake.start(.{ .shm = false, .ignore_type = true });
    defer f.stop();
    f.setProperty(0x100, p.resource_manager, p.cardinal, 8, "Xft.dpi: 192\n", false);
    var w = try openOn(f);
    defer w.close();
    try testing.expectEqual(120, w.scale120);
}

test "x11: the cursor's size and theme: the environment's, else Xcursor's resources, else 24 at the scale" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "icons/t/cursors");
    const file = try xcursor.testFile(&.{ .{ .size = 24, .w = 4, .h = 4 }, .{ .size = 48, .w = 8, .h = 8 } });
    defer testing.allocator.free(file);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "icons/t/cursors/xterm", .data = file });
    var pb: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}/icons", .{tmp.sub_path});
    for ([_]struct { []const u8, xcursor.Env, u16 }{
        .{ "Xcursor.size: 48\nXcursor.theme: t\n", .{ .path = path }, 8 },
        .{ "Xft.dpi: 192\n", .{ .theme = "t", .path = path }, 8 },
        .{ "Xcursor.size: 48\nXcursor.theme: none\n", .{ .theme = "t", .size = "24", .path = path }, 4 },
        .{ "", .{ .theme = "t", .path = path }, 4 },
    }) |c| {
        const f = try Fake.start(.{ .shm = false, .resources = c[0] });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.setCursorEnv(c[1]);
        try w.setCursor(.text);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(c[2], f.nth(53, null, -1).?.card16(12));
    }
}

test "x11: setDecorations: the client's takes the window manager's frame away (Motif hints), the server's puts it back" {
    const f = try Fake.start(.{ .shm = false, .wm = true });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try testing.expectEqual(.server, w.decorations);
    try w.setDecorations(.server); // nothing set: nothing to delete
    try w.setDecorations(.client);
    try testing.expectEqual(.client, w.decorations);
    try f.waitSeq(w.conn.sent);
    const motif = f.atom("_MOTIF_WM_HINTS");
    const r = findProperty(f, motif).?;
    try testing.expectEqual(motif, r.card32(12)); // its type
    try testing.expectEqual(32, r.bytes[16]);
    var pb: [test_server.Request.kept]u8 = undefined;
    var hw: [5]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 2, 0, 0, 0, 0 }, words(propertyData(f, motif, &pb), &hw));
    try testing.expectEqual(0, f.count(19, null));
    try w.setDecorations(.server);
    try w.setDecorations(.server);
    try testing.expectEqual(.server, w.decorations);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(19, null)); // DeleteProperty, once
    try testing.expectEqual(motif, f.nth(19, null, 0).?.card32(8));
}

test "x11: requests: before mapping the state it maps with, after it messages to the window manager; none without one" {
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        const st = f.atom("_NET_WM_STATE");
        const vert = f.atom("_NET_WM_STATE_MAXIMIZED_VERT");
        const horz = f.atom("_NET_WM_STATE_MAXIMIZED_HORZ");
        const full = f.atom("_NET_WM_STATE_FULLSCREEN");
        var pb: [test_server.Request.kept]u8 = undefined;
        var aw: [4]u32 = undefined;
        try w.request(.maximize);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqualSlices(u32, &.{ vert, horz }, words(propertyData(f, st, &pb), &aw));
        try testing.expectEqual(p.atom, findProperty(f, st).?.card32(12));
        try w.request(.fullscreen);
        try w.request(.unmaximize);
        try w.request(.minimize); // not before mapping
        try f.waitSeq(w.conn.sent);
        try testing.expectEqualSlices(u32, &.{full}, words(propertyData(f, st, &pb), &aw));
        try testing.expectEqual(0, f.count(25, null));
        try w.present(try w.frame(), null);
        try w.request(.maximize);
        try w.request(.unfullscreen);
        try w.request(.minimize);
        try w.request(.close);
        try f.waitSeq(w.conn.sent);
        var out: [4]Sent = undefined;
        const states = sentOfType(f, st, &out);
        try testing.expectEqual(2, states.len);
        try testing.expectEqual(Sent{ .dest = w.root, .mask = SubstructureNotifyMask | SubstructureRedirectMask, .window = w.window, .type = st, .data = .{ 1, vert, horz, 1, 0 } }, states[0]);
        try testing.expectEqual([5]u32{ 0, full, 0, 1, 0 }, states[1].data);
        const change = sentOfType(f, f.atom("WM_CHANGE_STATE"), &out);
        try testing.expectEqual(1, change.len);
        try testing.expectEqual(3, change[0].data[0]); // IconicState
        var evs: [4]Event = undefined;
        try testing.expectEqualSlices(Event, &.{.close}, takeAll(&w, &evs));
    }
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.request(.maximize);
        try w.present(try w.frame(), null);
        try w.request(.fullscreen);
        try w.request(.minimize);
        try w.request(.move);
        try w.request(.close);
        try f.waitSeq(w.conn.sent);
        try testing.expect(findProperty(f, f.atom("_NET_WM_STATE")) == null);
        try testing.expectEqual(0, f.count(25, null));
        var evs: [4]Event = undefined;
        try testing.expectEqualSlices(Event, &.{.close}, takeAll(&w, &evs));
    }
}

test "x11: a _NET_SUPPORTED longer than asked for is cut to max_supported atoms, never past the buffer" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported, .supported_overlong = max_supported + 600 });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    try testing.expectEqual(max_supported * 4, w.supported_len);
    // The first ones kept: what the window manager supports still reads.
    try testing.expect(w.moveresize and w.capabilities.maximize);
    try testing.expectEqual(0xf00000 + max_supported - 1, std.mem.readInt(u32, w.supported[w.supported.len - 4 ..][0..4], .little));
}

test "x11: the state the window manager sets: maximized both ways, fullscreen; another type, a cut atom or another client's notify is no state" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const st = f.atom("_NET_WM_STATE");
    const vert = f.atom("_NET_WM_STATE_MAXIMIZED_VERT");
    const horz = f.atom("_NET_WM_STATE_MAXIMIZED_HORZ");
    const full = f.atom("_NET_WM_STATE_FULLSCREEN");
    // Before it maps, our own property is no state.
    try w.request(.maximize);
    f.setProperty(w.window, st, p.atom, 32, &atomList(2, .{ vert, horz }), false);
    try sendWait(f, &w, &test_server.propertyNotify(w.window, st, false));
    try settle(&w);
    try testing.expect(!w.state.maximized);
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &mapNotify(w.window));
    try settle(&w);
    // Mapped: the state read once, the window manager's now.
    try testing.expectEqual(WindowFrame.State{ .maximized = true }, w.state);
    f.setProperty(w.window, st, p.atom, 32, &atomList(2, .{ vert, horz }), true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(WindowFrame.State{ .maximized = true }, w.state);
    f.setProperty(w.window, st, p.atom, 32, &atomList(2, .{ vert, full }), true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(WindowFrame.State{ .fullscreen = true }, w.state);
    // Hostile: another type, a format of 8, a cut atom.
    f.setProperty(w.window, st, p.string, 32, &atomList(1, .{full}), true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(WindowFrame.State{}, w.state);
    f.setProperty(w.window, st, p.atom, 32, &atomList(1, .{full}), true);
    _ = try w.wait(1000);
    try settle(&w);
    f.setProperty(w.window, st, p.atom, 8, &atomList(1, .{full}), true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(WindowFrame.State{}, w.state);
    // Another client's PropertyNotify asks nothing.
    f.setProperty(w.window, st, p.atom, 32, &atomList(1, .{full}), false);
    const before = getPropertyCount(f, st);
    var fake_notify = test_server.propertyNotify(w.window, st, false);
    fake_notify[0] |= 0x80;
    try sendWait(f, &w, &fake_notify);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(before, getPropertyCount(f, st));
    try testing.expectEqual(WindowFrame.State{}, w.state);
}

test "x11: a state change and a configure in one read: the maximized size isn't the size come back to; two changes ask twice" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &mapNotify(w.window));
    try settle(&w);
    const st = f.atom("_NET_WM_STATE");
    const vert = f.atom("_NET_WM_STATE_MAXIMIZED_VERT");
    const horz = f.atom("_NET_WM_STATE_MAXIMIZED_HORZ");
    f.setProperty(w.window, st, p.atom, 32, &atomList(2, .{ vert, horz }), false);
    try sendWait(f, &w, &(test_server.propertyNotify(w.window, st, false) ++ configure(w.window, 1000, 700)));
    try settle(&w);
    try testing.expect(w.state.maximized);
    try testing.expectEqual([2]i32{ 1000, 700 }, [2]i32{ w.width, w.height });
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
    // A configure while maximized isn't one either.
    try sendWait(f, &w, &configure(w.window, 1000, 690));
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
    // Back to floating; then the user's own size is.
    f.setProperty(w.window, st, p.atom, 32, "", false);
    const before = getPropertyCount(f, st);
    try sendWait(f, &w, &(test_server.propertyNotify(w.window, st, false) ++ test_server.propertyNotify(w.window, st, false)));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(before + 2, getPropertyCount(f, st)); // one, then one more
    try testing.expect(!w.state.maximized);
    try sendWait(f, &w, &configure(w.window, 700, 500));
    try testing.expectEqual([2]i32{ 700, 500 }, [2]i32{ w.restore_width, w.restore_height });
}

test "x11: capabilities: none without a window manager; what it supports, narrowed by what it allows" {
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        try testing.expectEqual(WindowFrame.Capabilities{ .window_menu = false, .maximize = false, .fullscreen = false, .minimize = false }, w.capabilities);
    }
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = &.{ "_NET_WM_STATE", "_NET_WM_STATE_FULLSCREEN", "_GTK_SHOW_WINDOW_MENU" } });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try testing.expectEqual(WindowFrame.Capabilities{ .maximize = false }, w.capabilities);
    try w.present(try w.frame(), null);
    const allowed = f.atom("_NET_WM_ALLOWED_ACTIONS");
    f.setProperty(w.window, allowed, p.atom, 32, &atomList(1, .{f.atom("_NET_WM_ACTION_FULLSCREEN")}), true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(WindowFrame.Capabilities{ .maximize = false, .minimize = false }, w.capabilities);
    f.setProperty(w.window, allowed, p.string, 8, "garbage", true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(WindowFrame.Capabilities{ .maximize = false }, w.capabilities);
}

/// A core button event with its root position (test-only).
fn coreButtonAt(w: *const Window, code: u8, detail: u8, x: i16, y: i16, rx: i16, ry: i16, time: u32) [32]u8 {
    var b = coreButton(w, code, detail, x, y, 0);
    std.mem.writeInt(u32, b[4..8], time, .little);
    std.mem.writeInt(i16, b[20..22], rx, .little);
    std.mem.writeInt(i16, b[22..24], ry, .little);
    return b;
}

test "x11: move and resize from a held press: the grab let go (XI2's or the core's), _NET_WM_MOVERESIZE at the press, the pointer gone" {
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.present(try w.frame(), null);
        try w.request(.move); // no press: nothing
        // A press let go: none held, nothing either.
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 1, .y = 1, .time = 40, .device = 3 });
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .x = 1, .y = 1, .time = 41, .device = 3 });
        try w.request(.move);
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 10, .y = 20, .root = .{ 110, 220 }, .time = 50, .device = 3 });
        while (w.nextEvent()) |_| {}
        try w.request(.move);
        try f.waitSeq(w.conn.sent);
        const ug = f.nth(test_server.xi_major, 52, 0).?;
        try testing.expectEqual([2]u32{ 50, 3 }, [2]u32{ ug.card32(4), ug.card16(8) });
        var out: [4]Sent = undefined;
        const moves = sentOfType(f, f.atom("_NET_WM_MOVERESIZE"), &out);
        try testing.expectEqual(1, moves.len);
        try testing.expectEqual([5]u32{ 110, 220, 8, 1, 1 }, moves[0].data);
        try testing.expect(ug.seq < f.nth(25, null, -1).?.seq);
        try testing.expectEqual(Event.pointer_leave, w.nextEvent().?);
        // Released: no more.
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .x = 10, .y = 20 });
        try w.request(.{ .resize = .{ .right = true } });
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(1, sentOfType(f, f.atom("_NET_WM_MOVERESIZE"), &out).len);
    }
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported, .xi = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.present(try w.frame(), null);
        try sendWait(f, &w, &coreButtonAt(&w, 4, 1, 5, 6, 305, 406, 60));
        try w.request(.{ .resize = .{ .bottom = true, .right = true } });
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(60, f.nth(27, null, 0).?.card32(4)); // UngrabPointer
        var out: [4]Sent = undefined;
        try testing.expectEqual([5]u32{ 305, 406, 4, 1, 1 }, sentOfType(f, f.atom("_NET_WM_MOVERESIZE"), &out)[0].data);
    }
    {
        // A window manager without _NET_WM_MOVERESIZE: nothing.
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = &.{"_NET_WM_STATE"} });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.present(try w.frame(), null);
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1 });
        try w.request(.move);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(0, f.count(25, null));
        try testing.expectEqual(0, f.count(test_server.xi_major, 52));
    }
}

test "x11: the window menu: _GTK_SHOW_WINDOW_MENU at the point on the root, from a held press; not without one or without support" {
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.present(try w.frame(), null);
        try w.request(.{ .window_menu = .{ .x = 7, .y = 8 } });
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 3, .x = 5, .y = 6, .root = .{ 105, 206 }, .device = 2 });
        try w.request(.{ .window_menu = .{ .x = 7, .y = 8 } });
        try f.waitSeq(w.conn.sent);
        var out: [4]Sent = undefined;
        const menus = sentOfType(f, f.atom("_GTK_SHOW_WINDOW_MENU"), &out);
        try testing.expectEqual(1, menus.len);
        try testing.expectEqual([5]u32{ 2, 107, 208, 0, 0 }, menus[0].data);
        try testing.expectEqual(1, f.count(test_server.xi_major, 52));
    }
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = &.{"_NET_WM_STATE"} });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.present(try w.frame(), null);
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 3 });
        try w.request(.{ .window_menu = .{ .x = 7, .y = 8 } });
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(0, f.count(25, null));
    }
}

test "x11: raise and activate: _NET_ACTIVE_WINDOW at the token's time, else the last input's; a raise before mapping nothing; none without a window manager" {
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.activate("x_TIME5");
        try w.raise();
        try w.present(try w.frame(), null);
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 77));
        try w.raise();
        try w.activate("gnome-shell-1-box-app-0_TIME123");
        try w.activate("no time");
        try f.waitSeq(w.conn.sent);
        var out: [4]Sent = undefined;
        const got = sentOfType(f, f.atom("_NET_ACTIVE_WINDOW"), &out);
        try testing.expectEqual(4, got.len);
        try testing.expectEqual(5, got[0].data[1]); // the activate before mapping, as it maps
        try testing.expectEqual(Sent{ .dest = w.root, .mask = SubstructureNotifyMask | SubstructureRedirectMask, .window = w.window, .type = f.atom("_NET_ACTIVE_WINDOW"), .data = .{ 1, 77, 0, 0, 0 } }, got[1]);
        try testing.expectEqual(123, got[2].data[1]);
        try testing.expectEqual(77, got[3].data[1]);
    }
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.present(try w.frame(), null);
        try w.raise();
        try w.activate("no time");
        try f.waitSeq(w.conn.sent);
        var out: [1]Sent = undefined;
        try testing.expectEqual(0, sentOfType(f, f.atom("_NET_ACTIVE_WINDOW"), &out).len);
    }
}

test "x11: exportHandle: the window's XID in hex, for a portal's x11: parent" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{x}", .{w.window}), (try w.exportHandle()).?);
    try testing.expectEqualStrings("x11", handle_kind);
}

test "x11: frames paced to the fastest monitor RandR lists; without RandR 1.3, or its CRTCs refused, 16 ms; a change asks again" {
    const modes: []const [5]u32 = &.{ .{ 0x50, 148_500_000, 2200, 1125, 0 }, .{ 0x51, 356_400_000, 2200, 1125, 0 } };
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        try testing.expectEqual(16, w.frame_ms);
        try testing.expectEqual(1, f.count(test_server.randr_major, randr.op.select_input));
    }
    {
        const f = try Fake.start(.{ .shm = false, .crtcs = &.{ 0x41, 0x42, 0x43 }, .crtc_modes = &.{ 0x51, 0x50, 0 }, .modes = modes });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try testing.expectEqual(6, w.frame_ms);
        try testing.expectEqual(3, f.count(test_server.randr_major, randr.op.get_crtc_info));
        // The fast monitor off: asked again on RandR's notify (not on
        // another client's), back to 60 Hz.
        f.acquire();
        f.opts.crtc_modes = &.{ 0x50, 0, 0 };
        f.release();
        var fake_change: [32]u8 = @splat(0);
        fake_change[0] = test_server.randr_first_event | 0x80;
        try sendWait(f, &w, &fake_change);
        fake_change[0] = (test_server.randr_first_event + 1) | 0x80; // RRNotify
        try sendWait(f, &w, &fake_change);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(1, f.count(test_server.randr_major, randr.op.get_screen_resources_current));
        var change: [32]u8 = @splat(0);
        change[0] = test_server.randr_first_event + 1; // RRNotify
        try sendWait(f, &w, &change);
        try settle(&w);
        try testing.expectEqual(16, w.frame_ms);
        // Two in one read: one asked, one more after it.
        f.acquire();
        f.opts.crtc_modes = &.{ 0x51, 0, 0 };
        f.release();
        try sendWait(f, &w, &(change ++ change));
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(4, f.count(test_server.randr_major, randr.op.get_screen_resources_current));
        try testing.expectEqual(6, w.frame_ms);
    }
    for ([_]test_server.Options{
        .{ .shm = false, .randr = false },
        .{ .shm = false, .randr_minor = 2, .modes = modes, .crtc_modes = &.{0x51} },
        .{ .shm = false, .crtc_fails = true, .modes = modes, .crtc_modes = &.{0x51} },
        .{ .shm = false, .crtcs = &.{}, .crtc_modes = &.{} },
    }, 0..) |o, i| {
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        try testing.expectEqual(default_frame_ms, w.frame_ms);
        if (i < 2) try testing.expectEqual(0, f.count(test_server.randr_major, randr.op.get_screen_resources_current));
    }
}

test "x11: out of memory anywhere while opening at a scale, with a window manager and RandR, leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const f = try Fake.start(.{ .wm = true, .supported = all_supported, .resources = "Xft.dpi: 192\nXcursor.size: 30\n" });
            defer f.stop();
            const c = try Connection.open(gpa, f.takeClient(), null, 0, 1000);
            var w = try open(gpa, c, "t");
            defer w.close();
            try w.setDecorations(.client);
            _ = try w.frame();
        }
    }.run, .{});
}

/// The server's MapNotify for `window` (test-only): the window manager
/// mapped it.
fn mapNotify(window: u32) [32]u8 {
    return ev(19, &.{ .{ 4, window }, .{ 8, window } });
}

test "x11: mapped maximized, the window manager's configure before its state: not the size come back to" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.request(.maximize);
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &configure(w.window, 1000, 700));
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
}

test "x11: our own _NET_WM_STATE's notify read after the window maps is no state; none written for what the window manager can't do" {
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        const st = f.atom("_NET_WM_STATE");
        try w.request(.maximize);
        f.setProperty(w.window, st, p.atom, 32, &atomList(2, .{ f.atom("_NET_WM_STATE_MAXIMIZED_VERT"), f.atom("_NET_WM_STATE_MAXIMIZED_HORZ") }), true);
        try f.waitSeq(w.conn.sent);
        try w.present(try w.frame(), null);
        _ = try w.wait(200);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try testing.expect(!w.state.maximized);
        try testing.expectEqual(0, getPropertyCount(f, st));
    }
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = &.{"_GTK_SHOW_WINDOW_MENU"} });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try w.request(.maximize);
        try w.request(.fullscreen);
        try f.waitSeq(w.conn.sent);
        try testing.expect(findProperty(f, f.atom("_NET_WM_STATE")) == null);
    }
}

test "x11: after a move the window manager's ungrab crossing brings the pointer back" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.present(try w.frame(), null);
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 10, .y = 20, .device = 3 });
    try w.request(.move);
    while (w.nextEvent()) |_| {}
    var b: [128]u8 = undefined;
    // The ungrab's Leave isn't it.
    var lb: [128]u8 = undefined;
    const away = xinput.testCrossing(&lb, test_server.xi_major, xinput.ev.leave, w.window, 5, 6, 0);
    lb[18] = 2; // NotifyUngrab
    try sendWait(f, &w, away);
    try testing.expectEqual(null, w.nextEvent());
    const back = xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 0);
    b[18] = 2; // NotifyUngrab
    try sendWait(f, &w, back);
    try testing.expectEqual(Event{ .pointer_enter = .{ .x = 5, .y = 6 } }, w.nextEvent().?);
    // Taken: the next one is a click-to-focus's again.
    try sendWait(f, &w, back);
    try testing.expectEqual(null, w.nextEvent());
    // A move then a press (no move after all): the flag is gone.
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 10, .y = 20, .device = 3 });
    try w.request(.move);
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 10, .y = 20, .device = 3 });
    while (w.nextEvent()) |_| {}
    try sendWait(f, &w, back);
    try testing.expectEqual(null, w.nextEvent());
}

test "x11: without XI2, after a move the core ungrab Enter brings the pointer back, a grab's doesn't" {
    const f = try Fake.start(.{ .shm = false, .xi = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &coreButtonAt(&w, 4, 1, 5, 6, 305, 406, 60));
    try w.request(.move);
    while (w.nextEvent()) |_| {}
    var grab = coreButton(&w, 7, 0, 3, 4, 0);
    grab[30] = 1; // NotifyGrab
    try sendWait(f, &w, &grab);
    try testing.expectEqual(null, w.nextEvent());
    var back = coreButton(&w, 7, 0, 3, 4, 0);
    back[30] = 2; // NotifyUngrab
    try sendWait(f, &w, &back);
    try testing.expectEqual(Event{ .pointer_enter = .{ .x = 3, .y = 4 } }, w.nextEvent().?);
}

test "x11: a resize landing while a state read is on its way is the size come back to once it says floating" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const st = f.atom("_NET_WM_STATE");
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &mapNotify(w.window));
    try settle(&w);
    // A focus change's state, then the user's resize, in one read.
    f.setProperty(w.window, st, p.atom, 32, &atomList(1, .{f.atom("_NET_WM_STATE_FULLSCREEN") +% 0x1000}), false);
    try sendWait(f, &w, &(test_server.propertyNotify(w.window, st, false) ++ configure(w.window, 700, 500)));
    try settle(&w);
    try testing.expectEqual([2]i32{ 700, 500 }, [2]i32{ w.restore_width, w.restore_height });
}

test "x11: review of #938: a maximize's configure landing before its state isn't the size come back to after a restore" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const st = f.atom("_NET_WM_STATE");
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &mapNotify(w.window));
    try settle(&w);
    // Maximized: its configure before its state's read comes back.
    f.setProperty(w.window, st, p.atom, 32, &atomList(2, .{ f.atom("_NET_WM_STATE_MAXIMIZED_VERT"), f.atom("_NET_WM_STATE_MAXIMIZED_HORZ") }), false);
    try sendWait(f, &w, &(test_server.propertyNotify(w.window, st, false) ++ configure(w.window, 1000, 700)));
    try settle(&w);
    try settle(&w);
    try testing.expect(w.state.maximized);
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
    // Floating with no configure in the read: the size as it was.
    const unmaximized = atomList(1, .{f.atom("_NET_WM_STATE_FULLSCREEN") +% 0x1000});
    f.setProperty(w.window, st, p.atom, 32, &unmaximized, true);
    _ = try w.wait(1000);
    try settle(&w);
    try settle(&w);
    try testing.expect(!w.state.maximized);
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
    f.setProperty(w.window, st, p.atom, 32, &atomList(2, .{ f.atom("_NET_WM_STATE_MAXIMIZED_VERT"), f.atom("_NET_WM_STATE_MAXIMIZED_HORZ") }), true);
    _ = try w.wait(1000);
    try settle(&w);
    try settle(&w);
    try testing.expect(w.state.maximized);
    // Restored the same way: the restore's configure is the size.
    f.setProperty(w.window, st, p.atom, 32, &unmaximized, false);
    try sendWait(f, &w, &(test_server.propertyNotify(w.window, st, false) ++ configure(w.window, 810, 610)));
    try settle(&w);
    try settle(&w);
    try testing.expect(!w.state.maximized);
    try testing.expectEqual([2]i32{ 810, 610 }, [2]i32{ w.restore_width, w.restore_height });
}

test "x11: activate before mapping: _NET_ACTIVE_WINDOW at the token's time once mapped" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.activate("launcher_TIME42");
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    var out: [4]Sent = undefined;
    const got = sentOfType(f, f.atom("_NET_ACTIVE_WINDOW"), &out);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(42, got[0].data[1]);
    try testing.expect(f.nth(8, null, 0).?.seq < f.nth(25, null, -1).?.seq);
    try w.present(try w.frame(), null); // once
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, sentOfType(f, f.atom("_NET_ACTIVE_WINDOW"), &out).len);
}

test "x11: a rescale while maximized keeps the floating size come back to; RESOURCE_MANAGER deleted is scale 1" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const st = f.atom("_NET_WM_STATE");
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &mapNotify(w.window));
    try settle(&w);
    f.setProperty(w.window, st, p.atom, 32, &atomList(2, .{ f.atom("_NET_WM_STATE_MAXIMIZED_VERT"), f.atom("_NET_WM_STATE_MAXIMIZED_HORZ") }), true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expect(w.state.maximized);
    try sendWait(f, &w, &configure(w.window, 1900, 1000));
    f.setProperty(w.root, p.resource_manager, p.string, 8, "Xft.dpi: 192\n", true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
    // Deleted (xrdb -remove): no resources, scale 1.
    f.setProperty(w.root, p.resource_manager, 0, 0, "", false);
    try sendWait(f, &w, &test_server.propertyNotify(w.root, p.resource_manager, true));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(120, w.scale120);
}

// #793: popups on windows of their own.

/// A fake server with a compositing manager and an ARGB visual.
const with_compositor: test_server.Options = .{ .shm = false, .compositor = true, .test_setup = .{ .argb = true } };

/// A window on `f`, mapped (its first frame shown).
/// A mapped window with a frame shown (its caller points `f.flusher` at
/// its own copy).
fn popupWindow(f: *Fake) !Window {
    var w = try openOn(f);
    errdefer w.close();
    f.flusher = w.conn;
    try w.present(try w.frame(), null);
    return w;
}

fn menuAsk(key: u64, x: f32, y: f32) WindowFrame.Popup {
    return .{ .key = key, .anchor = .{ .x = x, .y = y, .w = 30, .h = 10 }, .width = 200, .height = 100, .grab = true, .margin = 25 };
}

fn tipAsk(key: u64, x: f32, y: f32) WindowFrame.Popup {
    return .{ .key = key, .anchor = .{ .x = x, .y = y, .w = 30, .h = 10 }, .width = 80, .height = 20 };
}

/// Syncs `asks`, waits for the window's place on the root (a change
/// heard), syncs again: the popups made.
fn openPopups(f: *Fake, w: *Window, asks: []const WindowFrame.Popup) !void {
    const changes = w.popup_changes;
    try w.syncPopups(asks);
    for (0..200) |_| {
        if (w.popup_changes != changes) break;
        _ = try w.wait(5);
    }
    try w.syncPopups(asks);
    try f.waitSeq(w.conn.sent);
}

/// The XIDs of the popup windows made so far (CreateWindow after the
/// window's own), in order.
fn popupXids(f: *Fake, out: []u32) []u32 {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| if (r.opcode == 1 and r.data == 32 and n < out.len) {
        out[n] = r.card32(4);
        n += 1;
    };
    return out[0..n];
}

/// The last ChangeProperty of `atom` on `window`.
fn propertyOn(f: *Fake, window: u32, atom: u32) ?test_server.Request {
    var reqs: [1024]test_server.Request = undefined;
    var found: ?test_server.Request = null;
    for (f.requests(&reqs)) |r| if (r.opcode == 18 and r.card32(4) == window and r.card32(8) == atom) {
        found = r;
    };
    return found;
}

/// Requests with `opcode` (and extension `minor`) whose first CARD32 is
/// `window`.
fn countOn(f: *Fake, opcode: u8, minor: ?u8, window: u32) usize {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| n += @intFromBool(r.opcode == opcode and (minor == null or r.data == minor.?) and r.card32(4) == window);
    return n;
}

fn i16At(r: test_server.Request, at: usize) i16 {
    return @bitCast(r.card16(at));
}

/// An UnmapNotify or DestroyNotify of `window` (test-only).
fn structureEvent(code: u8, window: u32) [32]u8 {
    return ev(code, &.{ .{ 4, window }, .{ 8, window } });
}

test "#793: popups of their own only with a compositing manager, an ARGB visual and the window mapped" {
    for ([_]struct { test_server.Options, bool }{
        .{ .{ .shm = false, .test_setup = .{ .argb = true } }, false },
        .{ .{ .shm = false, .compositor = true }, false },
        .{ with_compositor, true },
    }) |c| {
        const f = try Fake.start(c[0]);
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try testing.expect(!w.canPopup()); // not mapped yet
        try w.present(try w.frame(), null);
        try testing.expectEqual(c[1], w.canPopup());
        if (c[1]) continue;
        // Asked all the same: nothing made, nothing asked.
        try w.syncPopups(&.{menuAsk(1, 10, 20)});
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(0, f.count(40, null));
        try testing.expectEqual(1, f.count(1, null));
    }
}

test "#793: two popups: one TranslateCoordinates for both, depth-32 override-redirect windows typed POPUP_MENU and TOOLTIP, transient for the window, the pointer selected; destroyed newest first" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    const gpa = testing.allocator;
    const asks = [_]WindowFrame.Popup{ menuAsk(1, 10, 20), tipAsk(2, 300, 40) };
    const changes = w.popup_changes;
    try w.syncPopups(&asks);
    try w.syncPopups(&asks); // the place on its way: asked once
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(40, null));
    const tc = f.nth(40, null, 0).?;
    try testing.expectEqual([2]u32{ w.window, w.root }, [2]u32{ tc.card32(4), tc.card32(8) });
    try testing.expectEqual([2]u16{ 0, 0 }, [2]u16{ tc.card16(12), tc.card16(14) });
    try testing.expectEqual(1, f.count(1, null)); // nothing made yet
    const none = try w.popupPlaces(gpa);
    gpa.free(none);
    try testing.expectEqual(0, none.len);
    // Its answer is a change: the app builds again, and they're made.
    for (0..200) |_| {
        if (w.popup_changes != changes) break;
        _ = try w.wait(5);
    }
    try testing.expect(w.popup_changes != changes);
    const heard = w.popup_changes;
    try w.syncPopups(&asks);
    try f.waitSeq(w.conn.sent);
    try testing.expect(w.popup_changes != heard);
    try testing.expectEqual(1, f.count(40, null));
    try testing.expectEqual(3, f.count(1, null));
    const menu = f.nth(1, null, 1).?;
    const tip = f.nth(1, null, 2).?;
    for ([_]test_server.Request{ menu, tip }) |r| {
        try testing.expectEqual(32, r.data);
        try testing.expectEqual(w.root, r.card32(8));
        try testing.expectEqual(0x60, r.card32(24)); // the ARGB visual
        try testing.expectEqual(0x2e19, r.card32(28));
        try testing.expectEqual(1, r.card32(44)); // override-redirect
    }
    // On the root: the window at 100, 50; the menu below its anchor,
    // the margin round it; the tooltip with none.
    try testing.expectEqual([4]i32{ 85, 55, 250, 150 }, [4]i32{ i16At(menu, 12), i16At(menu, 14), menu.card16(16), menu.card16(18) });
    try testing.expectEqual([4]i32{ 400, 100, 80, 20 }, [4]i32{ i16At(tip, 12), i16At(tip, 14), tip.card16(16), tip.card16(18) });
    // A colormap on the ARGB visual and a GC, once, before they're used.
    try testing.expectEqual(1, f.count(78, null));
    const cm = f.nth(78, null, 0).?;
    try testing.expectEqual([3]u32{ menu.card32(56), w.root, 0x60 }, [3]u32{ cm.card32(4), cm.card32(8), cm.card32(12) });
    try testing.expect(cm.seq < menu.seq);
    try testing.expectEqual(2, f.count(55, null));
    try testing.expectEqual(menu.card32(4), f.nth(55, null, 1).?.card32(8));
    // Typed for the compositor, transient for the window, the pointer's
    // events selected.
    const mx = menu.card32(4);
    const tx = tip.card32(4);
    try testing.expectEqual(f.atom("_NET_WM_WINDOW_TYPE_POPUP_MENU"), propertyOn(f, mx, f.atom("_NET_WM_WINDOW_TYPE")).?.card32(24));
    try testing.expectEqual(f.atom("_NET_WM_WINDOW_TYPE_TOOLTIP"), propertyOn(f, tx, f.atom("_NET_WM_WINDOW_TYPE")).?.card32(24));
    for ([_]u32{ mx, tx }) |x| {
        const t = propertyOn(f, x, atom_names.predefined.wm_transient_for).?;
        try testing.expectEqual([2]u32{ p.window, w.window }, [2]u32{ t.card32(12), t.card32(24) });
        try testing.expectEqual(1, countOn(f, test_server.xi_major, xinput.op.select_events, x));
    }
    // Where they are, in the window's pixels.
    const places = try w.popupPlaces(gpa);
    defer gpa.free(places);
    try testing.expectEqual(2, places.len);
    try testing.expectEqual(WindowFrame.Place{ .key = 1, .box = .{ .x = 10, .y = 30, .w = 200, .h = 100 } }, places[0]);
    try testing.expectEqual(WindowFrame.Place{ .key = 2, .box = .{ .x = 300, .y = 50, .w = 80, .h = 20 } }, places[1]);
    // Gone: the tooltip first; opened again, the place asked again.
    try w.syncPopups(&.{});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, f.count(4, null));
    try testing.expectEqual(tx, f.nth(4, null, 0).?.card32(4));
    try testing.expectEqual(mx, f.nth(4, null, 1).?.card32(4));
    try w.syncPopups(&asks);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, f.count(40, null));
}

test "#793: placed on the anchor's monitor (RandR's CRTCs): flipped above at its bottom, slid back from its edge; without RandR the screen's" {
    {
        var o = with_compositor;
        o.crtcs = &.{ 0x41, 0x42 };
        o.crtc_modes = &.{ 0x50, 0x50 };
        o.crtc_rects = &.{ .{ 0, 0, 1920, 1080 }, .{ 1920, 0, 1280, 1024 } };
        o.origin = .{ 1800, 900 };
        const f = try Fake.start(o);
        defer f.stop();
        var w = try popupWindow(f);
        f.flusher = w.conn; // moved: the copy's
        defer w.close();
        try openPopups(f, &w, &.{ menuAsk(1, 100, 150), menuAsk(2, 300, 0) });
        const places = try w.popupPlaces(testing.allocator);
        defer testing.allocator.free(places);
        try testing.expectEqual(WindowFrame.Rect{ .x = -80, .y = 50, .w = 200, .h = 100 }, places[0].box.?);
        try testing.expectEqual(WindowFrame.Rect{ .x = 300, .y = 10, .w = 200, .h = 100 }, places[1].box.?);
        const first = f.nth(1, null, 1).?;
        try testing.expectEqual([2]i32{ 1695, 925 }, [2]i32{ i16At(first, 12), i16At(first, 14) });
    }
    {
        var o = with_compositor;
        o.randr = false;
        const f = try Fake.start(o);
        defer f.stop();
        var w = try popupWindow(f);
        f.flusher = w.conn; // moved: the copy's
        defer w.close();
        try openPopups(f, &w, &.{menuAsk(1, 900, 600)});
        const places = try w.popupPlaces(testing.allocator);
        defer testing.allocator.free(places);
        try testing.expectEqual(WindowFrame.Rect{ .x = 700, .y = 500, .w = 200, .h = 100 }, places[0].box.?);
    }
}

test "#793: a popup's frame: none before a frame knew its place; then its pixels, whole at first, mapped once, its damage after; Expose puts it back" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    var xb: [4]u32 = undefined;
    const x = popupXids(f, &xb)[0];
    try testing.expectEqual(null, try w.popupFrame(1));
    testing.allocator.free(try w.popupPlaces(testing.allocator));
    const pf = (try w.popupFrame(1)).?;
    try testing.expectEqual([4]i32{ -15, 5, 250, 150 }, [4]i32{ pf.x, pf.y, pf.frame.width, pf.frame.height });
    try testing.expect(pf.fresh);
    try testing.expectEqual(1, pf.frame.scale);
    @memset(pf.frame.pixels, 0x80112233);
    try w.presentPopup(1, pf.frame, &.{.{ .x = 1, .y = 1, .width = 2, .height = 2 }});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 8, null, x));
    const whole = f.nth(72, null, -1).?;
    try testing.expectEqual(x, whole.card32(4));
    try testing.expect(whole.card32(8) != w.gc);
    try testing.expectEqual([5]u32{ 250, 150, 0, 0, 32 }, [5]u32{ whole.card16(12), whole.card16(14), whole.card16(16), whole.card16(18), whole.bytes[21] });
    try testing.expectEqual(0x80112233, whole.card32(24));
    const pf2 = (try w.popupFrame(1)).?;
    try testing.expect(!pf2.fresh);
    try w.presentPopup(1, pf2.frame, &.{.{ .x = 10, .y = 20, .width = 5, .height = 6 }});
    try f.waitSeq(w.conn.sent);
    const part = f.nth(72, null, -1).?;
    try testing.expectEqual([4]u32{ 5, 6, 10, 20 }, [4]u32{ part.card16(12), part.card16(14), part.card16(16), part.card16(18) });
    try sendWait(f, &w, &expose(x, 1, 2, 3, 4));
    try f.waitSeq(w.conn.sent);
    const back = f.nth(72, null, -1).?;
    try testing.expectEqual([5]u32{ x, 3, 4, 1, 2 }, [5]u32{ back.card32(4), back.card16(12), back.card16(14), back.card16(16), back.card16(18) });
    try testing.expectEqual(1, countOn(f, 8, null, x));
    // Keys it doesn't have: nothing.
    try testing.expectEqual(null, try w.popupFrame(9));
    try w.presentPopup(9, pf2.frame, null);
}

test "#793: a menu grabs the pointer (XI2's device at the press's time) and the keyboard, owner events on; a tooltip doesn't; the last menu gone lets go, the pointer outside leaving" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    var cb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&cb, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 3));
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 5, .y = 6, .time = 77 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .x = 5, .y = 6, .time = 78 });
    try openPopups(f, &w, &.{tipAsk(2, 300, 40)});
    try testing.expectEqual(0, f.count(test_server.xi_major, xinput.op.grab_device) + f.count(31, null) + f.count(26, null));
    try openPopups(f, &w, &.{ tipAsk(2, 300, 40), menuAsk(1, 10, 20) });
    try testing.expectEqual(1, f.count(test_server.xi_major, xinput.op.grab_device));
    const g = f.nth(test_server.xi_major, xinput.op.grab_device, 0).?;
    try testing.expectEqual([3]u32{ w.window, 77, 2 }, [3]u32{ g.card32(4), g.card32(8), g.card16(16) });
    try testing.expectEqual(1, g.bytes[20]); // owner events
    const k = f.nth(31, null, 0).?;
    try testing.expectEqual([5]u32{ 1, w.window, 77, 1, 1 }, [5]u32{ k.data, k.card32(4), k.card32(8), k.bytes[12], k.bytes[13] });
    try settle(&w);
    try w.syncPopups(&.{ tipAsk(2, 300, 40), menuAsk(1, 10, 20) });
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(31, null)); // held: not again
    // The pointer goes outside while grabbed: the window's, outside it.
    try sendXi(f, &w, .{ .x = -40, .y = 10 });
    var evs: [8]Event = undefined;
    _ = takeAll(&w, &evs);
    try w.syncPopups(&.{tipAsk(2, 300, 40)});
    try f.waitSeq(w.conn.sent);
    const u = f.nth(test_server.xi_major, xinput.op.ungrab_device, -1).?;
    try testing.expectEqual(2, u.card16(8));
    try testing.expectEqual(1, f.count(32, null));
    try testing.expectEqual(Event.pointer_leave, takeAll(&w, &evs)[0]);
    // Without XI2: the core pointer's grab, let go at close.
    var o = with_compositor;
    o.xi = false;
    const f2 = try Fake.start(o);
    defer f2.stop();
    var w2 = try popupWindow(f2);
    f2.flusher = w2.conn; // moved: the copy's
    try openPopups(f2, &w2, &.{menuAsk(1, 10, 20)});
    const cg = f2.nth(26, null, 0).?;
    try testing.expectEqual([6]u32{ 1, w2.window, core_pointer >> 2 << 2, 1, 1, 0 }, [6]u32{ cg.data, cg.card32(4), cg.card16(8), cg.bytes[10], cg.bytes[11], cg.card32(12) });
    try settle(&w2);
    try f2.waitSeq(w2.conn.sent);
    f2.flusher = null; // closed, the connection is gone
    w2.close();
    try f2.waitCount(27, null, 1);
    try f2.waitCount(32, null, 1);
    // XI2 without a device seen yet: #936's test.
}

test "#793: a grab the server refuses keeps the menu open, ungrabbed: not asked again, nothing let go" {
    var o = with_compositor;
    o.grab_status = 1; // AlreadyGrabbed
    const f = try Fake.start(o);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .time = 9 });
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    for (0..3) |_| try w.syncPopups(&.{menuAsk(1, 10, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(test_server.xi_major, xinput.op.grab_device));
    try testing.expectEqual(1, f.count(31, null));
    const places = try w.popupPlaces(testing.allocator);
    defer testing.allocator.free(places);
    try testing.expect(places.len == 1 and !places[0].done);
    try w.syncPopups(&.{});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, f.count(test_server.xi_major, xinput.op.ungrab_device) + f.count(32, null) + f.count(27, null));
}

test "#793: input on a popup is the window's at the popup's place there, keys on it too; a key and a press in one read keep their order" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)}); // its window at -15, 5
    var xb: [4]u32 = undefined;
    const x = popupXids(f, &xb)[0];
    var evs: [8]Event = undefined;
    // In the popup (grabbed, #936: the pointer's events outside the
    // window's surfaces aren't the widgets').
    var eb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&eb, test_server.xi_major, xinput.ev.enter, x, 30, 40, 0));
    _ = takeAll(&w, &evs);
    var b: [512]u8 = undefined;
    const rel = xinput.testPointer(&b, test_server.xi_major, .{ .evtype = xinput.ev.button_press, .detail = 1, .window = x, .x = 30, .y = 40, .time = 5 });
    var both: [600]u8 = undefined;
    const key = keyEvent_(&w, true, tk.a, 0, 4);
    @memcpy(both[0..32], &key);
    @memcpy(both[32..][0..rel.len], rel);
    try sendWait(f, &w, both[0 .. 32 + rel.len]);
    try sendXi(f, &w, .{ .window = x, .x = 5, .y = 6 });
    var k2 = keyEvent_(&w, false, tk.a, 0, 6);
    std.mem.writeInt(u32, k2[12..16], x, .little);
    try sendWait(f, &w, &k2);
    const got = takeAll(&w, &evs);
    try testing.expectEqual(5, got.len);
    try testing.expect(got[0].key.pressed);
    try testing.expect(got[1] == .text);
    try testing.expectEqual([2]f32{ 15, 45 }, [2]f32{ got[2].pointer_button.x, got[2].pointer_button.y });
    try testing.expectEqual(Event.Point{ .x = -10, .y = 11 }, got[3].pointer_motion);
    try testing.expect(!got[4].key.pressed);
    // Another client's window: nothing.
    try sendXi(f, &w, .{ .window = x + 0x1000, .x = 5, .y = 6 });
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    // Without XI2: the core events, the same way.
    var o = with_compositor;
    o.xi = false;
    const f2 = try Fake.start(o);
    defer f2.stop();
    var w2 = try popupWindow(f2);
    f2.flusher = w2.conn; // moved: the copy's
    defer w2.close();
    try openPopups(f2, &w2, &.{menuAsk(1, 10, 20)});
    const x2 = popupXids(f2, &xb)[0];
    try testing.expectEqual(ExposureMask | StructureNotifyMask | core_pointer, f2.nth(1, null, 1).?.card32(52));
    try sendWait(f2, &w2, &ev(7, &.{.{ 12, w2.window }})); // EnterNotify
    _ = takeAll(&w2, &evs);
    var cb = coreButton(&w2, 4, 1, 30, 40, 0);
    std.mem.writeInt(u32, cb[12..16], x2, .little);
    try sendWait(f2, &w2, &cb);
    try testing.expectEqual([2]f32{ 15, 45 }, [2]f32{ takeAll(&w2, &evs)[0].pointer_button.x, evs[0].pointer_button.y });
}

test "#793: crossing from the window to a popup and back is a motion, not a leave and an enter; leaving for elsewhere still leaves, in order" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    var xb: [4]u32 = undefined;
    const x = popupXids(f, &xb)[0];
    var evs: [8]Event = undefined;
    _ = takeAll(&w, &evs);
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var both: [256]u8 = undefined;
    const pair = struct {
        fn of(out: []u8, a: []const u8, c: []const u8) []const u8 {
            @memcpy(out[0..a.len], a);
            @memcpy(out[a.len..][0..c.len], c);
            return out[0 .. a.len + c.len];
        }
    };
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, w.window, 1, 2, 0));
    try sendWait(f, &w, pair.of(&both, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.leave, w.window, 40, 50, 3), xinput.testCrossing(&b2, test_server.xi_major, xinput.ev.enter, x, 30, 40, 3)));
    var got = takeAll(&w, &evs);
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(Event.Point{ .x = 1, .y = 2 }, got[0].pointer_enter);
    try testing.expectEqual(Event.Point{ .x = 15, .y = 45 }, got[1].pointer_motion);
    try sendWait(f, &w, pair.of(&both, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.leave, x, 0, 0, 3), xinput.testCrossing(&b2, test_server.xi_major, xinput.ev.enter, w.window, 3, 4, 3)));
    got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(Event.Point{ .x = 3, .y = 4 }, got[0].pointer_motion);
    const key = keyEvent_(&w, true, tk.a, 0, 4);
    try sendWait(f, &w, pair.of(&both, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.leave, w.window, 0, 0, 3), &key));
    got = takeAll(&w, &evs);
    try testing.expectEqual(3, got.len); // the key's text too
    try testing.expectEqual(Event.pointer_leave, got[0]);
    try testing.expect(got[1].key.pressed);
    // A leave alone, the last in its read: a leave.
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, x, 1, 1, 3));
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.leave, x, 1, 1, 3));
    const last = takeAll(&w, &evs);
    try testing.expectEqual(Event.pointer_leave, last[last.len - 1]);
}

test "#793: repositioning: the same ask sends nothing, a moved one a ConfigureWindow; a submenu once its menu shows, an orphan never; past max_popups left out; done: a tooltip made again, a menu stays closed" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    const gpa = testing.allocator;
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    var xb: [32]u32 = undefined;
    const mx = popupXids(f, &xb)[0];
    gpa.free(try w.popupPlaces(gpa));
    const sent = w.conn.sent;
    try w.syncPopups(&.{menuAsk(1, 10, 20)});
    try testing.expectEqual(sent, w.conn.sent);
    const changes = w.popup_changes;
    try w.syncPopups(&.{menuAsk(1, 50, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expect(w.popup_changes != changes);
    const cw = f.nth(12, null, -1).?;
    try testing.expectEqual([5]u32{ mx, 0xf, 125, 55, 250 }, [5]u32{ cw.card32(4), cw.card16(8), cw.card32(12), cw.card32(16), cw.card32(20) });
    try testing.expectEqual(2, f.count(1, null));
    try testing.expectEqual(null, try w.popupFrame(1)); // its new place not built yet
    gpa.free(try w.popupPlaces(gpa));
    // A submenu: not before its menu shows; an orphan: never.
    var sub = menuAsk(2, 60, 40);
    sub.parent = 1;
    sub.side = .right;
    var orphan = tipAsk(3, 0, 0);
    orphan.parent = 99;
    const asks = [_]WindowFrame.Popup{ menuAsk(1, 50, 20), sub, orphan };
    try w.syncPopups(&asks);
    try testing.expectEqual(1, popupXids(f, &xb).len);
    const pf = (try w.popupFrame(1)).?;
    try w.presentPopup(1, pf.frame, null);
    try w.syncPopups(&asks);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, popupXids(f, &xb).len);
    // More than max_popups: the rest left out.
    var many: [max_popups + 3]WindowFrame.Popup = undefined;
    for (&many, 0..) |*a, i| a.* = tipAsk(10 + i, 0, 0);
    try w.syncPopups(&.{});
    try w.syncPopups(&many);
    for (0..200) |_| {
        if (w.popups_len > 0) break;
        _ = try w.wait(5);
        try w.syncPopups(&many);
    }
    try testing.expectEqual(max_popups, w.popups_len);
    // Unmapped by someone else: done. A tooltip asked again is made
    // again; a menu stays closed.
    try w.syncPopups(&.{});
    try openPopups(f, &w, &.{ menuAsk(1, 10, 20), tipAsk(2, 300, 40) });
    const made = popupXids(f, &xb).len;
    const menu = xb[made - 2];
    const tip = xb[made - 1];
    const ungrabs = f.count(32, null);
    try sendWait(f, &w, &structureEvent(18, menu));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(ungrabs + 1, f.count(32, null)); // a done menu wants no grab
    try sendWait(f, &w, &structureEvent(18, tip));
    const places = try w.popupPlaces(gpa);
    defer gpa.free(places);
    try testing.expect(places[0].done and places[1].done);
    try w.syncPopups(&.{ menuAsk(1, 10, 20), tipAsk(2, 300, 40) });
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(made + 1, popupXids(f, &xb).len);
    try testing.expectEqual(1, countOn(f, 4, null, tip));
    try testing.expectEqual(0, countOn(f, 4, null, menu));
    const again = try w.popupPlaces(gpa);
    defer gpa.free(again);
    try testing.expect(again[0].done and !again[1].done);
}

test "#793: a hostile server and other clients: sent events ignored, a popup destroyed or unmapped by another done, its configure clamped, the window unmapped destroys them all; no place for the window ends popups of their own" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    const gpa = testing.allocator;
    try openPopups(f, &w, &.{ menuAsk(1, 10, 20), tipAsk(2, 300, 40) });
    var xb: [8]u32 = undefined;
    const menu = popupXids(f, &xb)[0];
    const tip = xb[1];
    var evs: [8]Event = undefined;
    _ = takeAll(&w, &evs);
    // Sent by another client: nothing.
    var sent_destroy = structureEvent(17, menu);
    sent_destroy[0] |= 0x80;
    var sent_conf = configure(menu, 5, 5);
    sent_conf[0] |= 0x80;
    var close_msg = ev(33, &.{ .{ 4, tip }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    close_msg[1] = 32;
    try sendWait(f, &w, &(sent_destroy ++ sent_conf ++ close_msg));
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    var places = try w.popupPlaces(gpa);
    try testing.expect(!places[0].done and !places[1].done);
    try testing.expectEqual(@as(f32, 200), places[0].box.?.w);
    gpa.free(places);
    // The server's configure of a popup (another client moved it): its
    // place; its size, 0 here, stays ours.
    var conf = configure(menu, 0, 0);
    std.mem.writeInt(i16, conf[16..18], -500, .little);
    std.mem.writeInt(i16, conf[18..20], -9, .little);
    const changes = w.popup_changes;
    try sendWait(f, &w, &conf);
    try testing.expect(w.popup_changes != changes);
    places = try w.popupPlaces(gpa);
    try testing.expectEqual(WindowFrame.Rect{ .x = -500 + 25 - 100, .y = -9 + 25 - 50, .w = 200, .h = 100 }, places[0].box.?);
    gpa.free(places);
    // Any size it says: still ours, so are the pixels.
    std.mem.writeInt(u16, conf[20..22], 65535, .little);
    std.mem.writeInt(u16, conf[22..24], 65535, .little);
    try sendWait(f, &w, &conf);
    places = try w.popupPlaces(gpa);
    try testing.expectEqual(@as(f32, 200), places[0].box.?.w);
    gpa.free(places);
    try testing.expectEqual(250 * 150, (try w.popupFrame(1)).?.frame.pixels.len);
    // Destroyed by another: done, never destroyed again by us.
    try sendWait(f, &w, &structureEvent(17, tip));
    places = try w.popupPlaces(gpa);
    try testing.expect(places[1].done);
    gpa.free(places);
    try w.syncPopups(&.{menuAsk(1, 10, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, countOn(f, 4, null, tip));
    // The window unmapped (minimized): every popup destroyed.
    try sendWait(f, &w, &structureEvent(18, w.window));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, w.popups_len);
    try testing.expectEqual(1, countOn(f, 4, null, menu));
    // A server that never says where the window is: nothing made, nothing
    // waited for.
    {
        var o = with_compositor;
        o.origin_reply = .silent;
        const f2 = try Fake.start(o);
        defer f2.stop();
        var w2 = try popupWindow(f2);
        f2.flusher = w2.conn;
        defer w2.close();
        for (0..3) |_| {
            try w2.syncPopups(&.{menuAsk(1, 10, 20)});
            _ = try w2.wait(5);
        }
        try f2.waitSeq(w2.conn.sent);
        try testing.expectEqual(1, f2.count(40, null));
        try testing.expectEqual(1, f2.count(1, null));
        try testing.expectEqual(0, w2.popups_len);
    }
    // A server that can't say where the window is: popups stay in it.
    for ([_]@TypeOf(with_compositor.origin_reply){ .err, .other_screen }) |r| {
        var o = with_compositor;
        o.origin_reply = r;
        const f2 = try Fake.start(o);
        defer f2.stop();
        var w2 = try popupWindow(f2);
        f2.flusher = w2.conn; // moved: the copy's
        defer w2.close();
        try openPopups(f2, &w2, &.{menuAsk(1, 10, 20)});
        try testing.expect(!w2.canPopup());
        try w2.syncPopups(&.{menuAsk(1, 10, 20)});
        try f2.waitSeq(w2.conn.sent);
        try testing.expectEqual(1, f2.count(1, null));
        try testing.expectEqual(1, f2.count(40, null));
    }
}

test "#793: close destroys the popups and lets go of the grabs, the popups' GC and colormap" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .time = 9 });
    try openPopups(f, &w, &.{ menuAsk(1, 10, 20), tipAsk(2, 300, 40) });
    try settle(&w);
    var xb: [8]u32 = undefined;
    const xs = popupXids(f, &xb);
    const gc = f.nth(55, null, 1).?.card32(4);
    const cm = f.nth(78, null, 0).?.card32(4);
    const window = w.window;
    try f.waitSeq(w.conn.sent);
    f.flusher = null; // closed, the connection is gone
    w.close();
    try f.waitCount(79, null, 1);
    try testing.expectEqual(cm, f.nth(79, null, 0).?.card32(4));
    try testing.expectEqual(1, countOn(f, 60, null, gc));
    for (xs) |x| try testing.expectEqual(1, countOn(f, 4, null, x));
    try testing.expectEqual(1, f.count(test_server.xi_major, xinput.op.ungrab_device));
    try testing.expectEqual(1, f.count(32, null));
    // The popups before the window.
    try testing.expect(f.nth(4, null, -1).?.card32(4) == window);
}

test "#793: no memory for a popup's pixels: an error, nothing half made; the next frame has them" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    testing.allocator.free(try w.popupPlaces(testing.allocator));
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    const real = w.gpa;
    w.gpa = failing.allocator();
    try testing.expectError(error.OutOfMemory, w.popupFrame(1));
    w.gpa = real;
    const pf = (try w.popupFrame(1)).?;
    try testing.expect(pf.fresh);
    try testing.expectEqual(250 * 150, pf.frame.pixels.len);
    var many: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, w.popupPlaces(many.allocator()));
}

test "#793: Ui.run: a menu on a popup window of its own, drawn there; a press outside the app closes it; without a compositing manager it stays in the window" {
    const Ui = @import("../../core/Ui.zig");
    const widgets = @import("../../widgets/widgets.zig");
    for ([_]bool{ true, false }) |native| {
        var o = with_compositor;
        o.compositor = native;
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        ui.reduced_motion = true;
        const App = struct {
            fake: *Fake,
            window: *Window,
            native: bool,
            open: bool = true,
            frames: usize = 0,
            pressed: bool = false,
            after: usize = 0,
            fn build(app: *@This(), fr: *Ui.Frame) !void {
                app.frames += 1;
                try fr.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = fr.width, .h = fr.height }, .color = .hex(0x336699) } });
                if (app.frames > 1) try testing.expectEqual(app.native, fr.popup_native);
                if (try widgets.beginPopup(fr, @src(), &app.open, .{ .x = 10, .y = 5, .w = 20, .h = 8 }, 40, 30, .{})) |pop| try pop.end();
                const shown = for (fr.popup_places) |pl| {
                    if (pl.box != null) break true;
                } else !app.native and app.frames > 3;
                if (shown and !app.pressed and app.window.popups_len == @intFromBool(app.native)) {
                    app.pressed = true;
                    var b: [512]u8 = undefined;
                    app.fake.send(xinput.testPointer(&b, test_server.xi_major, .{ .evtype = xinput.ev.button_press, .detail = 1, .window = app.window.window, .x = -50, .y = -60, .time = 3 }));
                }
                // Closed: shown so, then the window goes.
                if (!app.open) app.after += 1;
                if (app.after > 2 or app.frames > 400) fr.closeWindow();
                fr.redrawIn(10); // frames go on: a test that fails ends

            }
        };
        var app: App = .{ .fake = f, .window = &w, .native = native };
        try ui.run(testing.io, &w, &app, App.build);
        try testing.expect(!app.open);
        try testing.expectEqual(0, w.popups_len);
        var xb: [4]u32 = undefined;
        const xs = popupXids(f, &xb);
        try testing.expectEqual(@as(usize, @intFromBool(native)), xs.len);
        if (native) {
            try f.waitSeq(w.conn.sent);
            try testing.expectEqual(1, countOn(f, 8, null, xs[0]));
            try testing.expect(countOn(f, 72, null, xs[0]) > 0);
            try testing.expectEqual(1, countOn(f, 4, null, xs[0]));
        }
    }
}

test "#793: the window's cursor shows on its popups, as they open and when it changes" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    w.cursor_xid = 0x55;
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    var xb: [4]u32 = undefined;
    const x = popupXids(f, &xb)[0];
    try w.defineCursor(0x66);
    try f.waitSeq(w.conn.sent);
    var shown: [2]u32 = .{ 0, 0 };
    var n: usize = 0;
    var reqs: [1024]test_server.Request = undefined;
    for (f.requests(&reqs)) |r| if (r.opcode == 2 and r.card32(4) == x and n < 2) {
        shown[n] = r.card32(12);
        n += 1;
    };
    try testing.expectEqual([2]u32{ 0x55, 0x66 }, shown);
}

// #793's review.

test "#793: a grab answered after its menu closed, another opened and closed meanwhile, isn't asked again: no grab outlives the last ungrab" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 5, .y = 6, .time = 77 });
    try openPopups(f, &w, &.{ tipAsk(2, 300, 40), menuAsk(1, 10, 20) });
    // Within one round trip: closed, another opened, closed.
    try w.syncPopups(&.{tipAsk(2, 300, 40)});
    try w.syncPopups(&.{ tipAsk(2, 300, 40), menuAsk(3, 10, 20) });
    try w.syncPopups(&.{tipAsk(2, 300, 40)});
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expect(f.nth(31, null, -1).?.seq < f.nth(32, null, -1).?.seq);
    try testing.expect(f.nth(test_server.xi_major, xinput.op.grab_device, -1).?.seq < f.nth(test_server.xi_major, xinput.op.ungrab_device, -1).?.seq);
    try testing.expectEqual(Grab.none, w.grab_keyboard);
    try testing.expectEqual(Grab.none, w.grab_pointer);
}

test "review of #939: a grab owed for room when its menu closes is never sent; a grab answered once nothing wants it is let go" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    defer f.flusher = null;
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 5, .y = 6, .time = 77 });
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    try testing.expectEqual(Grab.held, w.grab_keyboard);
    // Both grabs asked again with no room: owed.
    const limit = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued();
    try w.ask(.grab_keyboard);
    try w.ask(.grab_pointer);
    w.conn.out_limit = limit;
    try testing.expect(w.asks_owed.contains(.grab_keyboard) and w.asks_owed.contains(.grab_pointer));
    try w.syncPopups(&.{});
    _ = try w.wait(0);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expect(f.nth(31, null, -1).?.seq < f.nth(32, null, -1).?.seq);
    try testing.expect(f.nth(test_server.xi_major, xinput.op.grab_device, -1).?.seq < f.nth(test_server.xi_major, xinput.op.ungrab_device, -1).?.seq);
    try testing.expectEqual(Grab.none, w.grab_keyboard);
    // A grab of the keyboard granted while no menu wants one: let go.
    try w.ask(.grab_keyboard);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expect(f.nth(31, null, -1).?.seq < f.nth(32, null, -1).?.seq);
    try testing.expectEqual(Grab.none, w.grab_keyboard);
}

test "#793: grabbed, the pointer over another client's window: no motion or press reaches the window's widgets; a press there ends the menus" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    var b: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 3));
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 5, .y = 6, .time = 77 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .x = 5, .y = 6, .time = 78 });
    try openPopups(f, &w, &.{ menuAsk(1, 10, 20), tipAsk(2, 300, 40) });
    try settle(&w);
    var evs: [8]Event = undefined;
    _ = takeAll(&w, &evs);
    // Out of the window, over another client's window that lies over
    // it: the events come to the window, inside its rect.
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.leave, w.window, 40, 50, 3));
    try testing.expectEqual(Event.pointer_leave, takeAll(&w, &evs)[0]);
    try sendXi(f, &w, .{ .x = 10, .y = 10 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .x = 10, .y = 10, .time = 79 });
    const moved = try w.popupPlaces(testing.allocator);
    try testing.expect(!moved[0].done); // a motion or a release doesn't end them
    testing.allocator.free(moved);
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 10, .y = 10, .time = 80 });
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    const places = try w.popupPlaces(testing.allocator);
    defer testing.allocator.free(places);
    try testing.expect(places[0].done and !places[1].done);
    try testing.expectEqual(Grab.none, w.grab_pointer);
    // Back in: heard again.
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 7, 8, 3));
    try sendXi(f, &w, .{ .x = 9, .y = 9 });
    try testing.expectEqual(2, takeAll(&w, &evs).len);
}

test "#793: a popup's strips that didn't fit go whole once the server read the rest; an opening put off for room asks for another sync" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    var xb: [4]u32 = undefined;
    const x = popupXids(f, &xb)[0];
    testing.allocator.free(try w.popupPlaces(testing.allocator));
    const pf = (try w.popupFrame(1)).?;
    @memset(pf.frame.pixels, 0x80112233);
    const limit = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued() + 64;
    try w.presentPopup(1, pf.frame, null);
    w.conn.out_limit = limit;
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, countOn(f, 72, null, x));
    for (0..200) |_| {
        if (countOn(f, 72, null, x) > 0 and !w.popups[0].stale) break;
        _ = try w.wait(5);
        try f.waitSeq(w.conn.sent);
    }
    try testing.expect(!w.popups[0].stale);
    try testing.expect(countOn(f, 72, null, x) > 0);
    // An opening put off: a change once there's room, then made.
    try w.syncPopups(&.{});
    const asks = [_]WindowFrame.Popup{menuAsk(4, 10, 20)};
    try openPopups(f, &w, &asks); // made: the place known
    const changes = w.popup_changes;
    w.conn.out_limit = w.conn.queued();
    try w.syncPopups(&.{ asks[0], tipAsk(5, 300, 40) });
    w.conn.out_limit = limit;
    try testing.expectEqual(1, w.popups_len);
    for (0..200) |_| {
        if (w.popup_changes != changes) break;
        _ = try w.wait(5);
    }
    try testing.expect(w.popup_changes != changes);
    try w.syncPopups(&.{ asks[0], tipAsk(5, 300, 40) });
    try testing.expectEqual(2, w.popups_len);
}

test "#793: a full out buffer never ends the loop: a drop, a move, a map, a cursor and a grab wait for room, kept, and go at the next sync" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    const gpa = testing.allocator;
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try openPopups(f, &w, &.{ menuAsk(1, 10, 20), tipAsk(2, 300, 40) });
    try settle(&w);
    var xb: [8]u32 = undefined;
    const menu = popupXids(f, &xb)[0];
    const tip = xb[1];
    const limit = w.conn.out_limit;
    // A drop: the tip kept until its DestroyWindow goes.
    w.conn.out_limit = w.conn.queued();
    try w.syncPopups(&.{menuAsk(1, 10, 20)});
    w.conn.out_limit = limit;
    try testing.expectEqual(2, w.popups_len);
    try w.syncPopups(&.{menuAsk(1, 10, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, w.popups_len);
    try testing.expectEqual(1, countOn(f, 4, null, tip));
    // A move: where it was until its ConfigureWindow goes.
    gpa.free(try w.popupPlaces(gpa));
    w.conn.out_limit = w.conn.queued();
    try w.syncPopups(&.{menuAsk(1, 50, 20)});
    w.conn.out_limit = limit;
    try testing.expectEqual(0, countOn(f, 12, null, menu));
    try testing.expect(w.popups[0].reported);
    try w.syncPopups(&.{menuAsk(1, 50, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 12, null, menu));
    // A map: not mapped, a sync asked for once there's room.
    gpa.free(try w.popupPlaces(gpa));
    const pf = (try w.popupFrame(1)).?;
    const changes = w.popup_changes;
    w.conn.out_limit = w.conn.queued();
    try w.presentPopup(1, pf.frame, null);
    w.conn.out_limit = limit;
    try testing.expect(!w.popups[0].mapped);
    for (0..200) |_| {
        if (w.popup_changes != changes) break;
        _ = try w.wait(5);
    }
    try testing.expect(w.popup_changes != changes);
    try w.presentPopup(1, (try w.popupFrame(1)).?.frame, null);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 8, null, menu));
    // A cursor: the window's now, its popups' at the next sync (a
    // server not reading, so the queue stays).
    const cursors = countOn(f, 2, null, menu);
    f.pause(true);
    try w.present(try w.frame(), null);
    try testing.expect(w.conn.wantsWrite());
    const big = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued() + 16;
    try w.defineCursor(0x66);
    w.conn.out_limit = big;
    try testing.expectEqual(0, w.popups[0].cursor);
    f.pause(false);
    for (0..400) |_| {
        if (!w.conn.wantsWrite()) break;
        _ = try w.wait(5);
    }
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(cursors, countOn(f, 2, null, menu));
    try w.syncPopups(&.{menuAsk(1, 50, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(cursors + 1, countOn(f, 2, null, menu));
    // A grab: asked at the next sync.
    var o = with_compositor;
    o.grab_status = 0;
    o.no_master_pointer = true;
    const f2 = try Fake.start(o);
    defer f2.stop();
    var w2 = try popupWindow(f2);
    f2.flusher = w2.conn; // moved: the copy's
    defer w2.close();
    try openPopups(f2, &w2, &.{menuAsk(1, 10, 20)}); // no device seen: the keyboard's alone
    try sendXi(f2, &w2, .{ .x = 5, .y = 6, .device = 2 });
    w2.conn.out_limit = w2.conn.queued();
    try w2.syncPopups(&.{menuAsk(1, 10, 20)});
    w2.conn.out_limit = limit;
    try f2.waitSeq(w2.conn.sent);
    try testing.expectEqual(0, f2.count(test_server.xi_major, xinput.op.grab_device));
    try w2.syncPopups(&.{menuAsk(1, 10, 20)});
    try f2.waitSeq(w2.conn.sent);
    try testing.expectEqual(1, f2.count(test_server.xi_major, xinput.op.grab_device));
    try settle(&w2);
    // Letting go: the menu unmapped by another client, no room: at the
    // next sync.
    var xb2: [4]u32 = undefined;
    const menu2 = popupXids(f2, &xb2)[0];
    w2.conn.out_limit = w2.conn.queued();
    try sendWait(f2, &w2, &structureEvent(18, menu2));
    w2.conn.out_limit = limit;
    try f2.waitSeq(w2.conn.sent);
    try testing.expectEqual(0, f2.count(32, null));
    try w2.syncPopups(&.{menuAsk(1, 10, 20)});
    try f2.waitSeq(w2.conn.sent);
    try testing.expectEqual(1, f2.count(32, null));
    try testing.expectEqual(1, f2.count(test_server.xi_major, xinput.op.ungrab_device));
}

test "#793: a refused grab answered after its menu closed and another opened isn't taken: the grab asked again is, and is let go" {
    var o = with_compositor;
    o.grab_refusals = 1;
    const f = try Fake.start(o);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try openPopups(f, &w, &.{ tipAsk(2, 300, 40), menuAsk(1, 10, 20) });
    try w.syncPopups(&.{tipAsk(2, 300, 40)});
    try w.syncPopups(&.{ tipAsk(2, 300, 40), menuAsk(3, 10, 20) });
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(Grab.held, w.grab_keyboard);
    try w.syncPopups(&.{tipAsk(2, 300, 40)});
    try f.waitSeq(w.conn.sent);
    try testing.expect(f.nth(31, null, -1).?.seq < f.nth(32, null, -1).?.seq);
}

test "#793: the window unmapped (minimized) destroys its popups' windows; none made until it maps again" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try openPopups(f, &w, &.{tipAsk(2, 300, 40)});
    var xb: [8]u32 = undefined;
    const tip = popupXids(f, &xb)[0];
    try sendWait(f, &w, &structureEvent(18, w.window));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 4, null, tip));
    try testing.expectEqual(0, w.popups_len);
    try testing.expect(!w.canPopup());
    for (0..3) |_| {
        try w.syncPopups(&.{tipAsk(2, 300, 40)});
        _ = try w.wait(5);
    }
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, popupXids(f, &xb).len);
    try sendWait(f, &w, &ev(19, &.{ .{ 4, w.window }, .{ 8, w.window } }));
    try testing.expect(w.canPopup());
    try openPopups(f, &w, &.{tipAsk(2, 300, 40)});
    try testing.expectEqual(2, popupXids(f, &xb).len);
}

test "#793: a popup's configure answering an older move is passed over; a fresh opening asks the window's place afresh" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    const gpa = testing.allocator;
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)}); // at 85, 55 on the root
    var xb: [4]u32 = undefined;
    const menu = popupXids(f, &xb)[0];
    try w.syncPopups(&.{menuAsk(1, 50, 20)}); // to 125, 55
    try f.waitSeq(w.conn.sent);
    const moved = f.nth(12, null, -1).?.seq;
    var old = configure(menu, 250, 150);
    std.mem.writeInt(i16, old[16..18], 85, .little);
    std.mem.writeInt(i16, old[18..20], 55, .little);
    std.mem.writeInt(u16, old[2..4], @truncate(moved - 1), .little);
    const changes = w.popup_changes;
    try sendWait(f, &w, &old);
    try testing.expectEqual(changes, w.popup_changes);
    var places = try w.popupPlaces(gpa);
    try testing.expectEqual(@as(f32, 50), places[0].box.?.x);
    gpa.free(places);
    // One after it: another client moved it.
    std.mem.writeInt(i16, old[16..18], 300, .little);
    std.mem.writeInt(u16, old[2..4], @truncate(moved), .little);
    try sendWait(f, &w, &old);
    places = try w.popupPlaces(gpa);
    try testing.expectEqual(@as(f32, 300 + 25 - 100), places[0].box.?.x);
    gpa.free(places);
    // The last popup gone with the place on its way, the window moved:
    // the next opening asks again and goes where it is now.
    try w.syncPopups(&.{});
    try w.syncPopups(&.{menuAsk(2, 10, 20)});
    try w.syncPopups(&.{});
    try f.waitSeq(w.conn.sent);
    f.acquire();
    f.opts.origin = .{ 300, 200 };
    f.release();
    try openPopups(f, &w, &.{menuAsk(3, 10, 20)});
    const made = f.nth(1, null, -1).?;
    try testing.expectEqual([2]i32{ 285, 205 }, [2]i32{ i16At(made, 12), i16At(made, 14) });
    // The last one replaced by another in one sync: a new opening too.
    const asked = f.count(40, null);
    try w.syncPopups(&.{menuAsk(6, 10, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(asked + 1, f.count(40, null));
}

test "#793: the compositing manager of the window's screen: _NET_WM_CM_S1 on screen 1" {
    for ([_]struct { u8, bool }{ .{ 1, true }, .{ 0, false } }) |c| {
        var o = with_compositor;
        o.test_setup.screens = 2;
        o.compositor_screen = c[0];
        const f = try Fake.start(o);
        defer f.stop();
        const conn = try Connection.open(testing.allocator, f.takeClient(), null, 1, 1000);
        var w = try open(testing.allocator, conn, "Hello");
        f.flusher = w.conn;
        defer w.close();
        try testing.expectEqual(c[1], w.composited);
    }
}

test "#793: no XID left for the popups' GC: nothing sent, no popup kept" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn; // moved: the copy's
    defer w.close();
    try w.syncPopups(&.{menuAsk(1, 10, 20)});
    for (0..200) |_| {
        if (w.origin != null) break;
        _ = try w.wait(5);
    }
    const sent = w.conn.sent;
    w.conn.ids = w.conn.setup.resource_id_mask - 2; // a colormap's and a window's
    try testing.expectError(error.OutOfIds, w.syncPopups(&.{menuAsk(1, 10, 20)}));
    try testing.expectEqual(sent, w.conn.sent);
    try testing.expectEqual(0, w.popups_len);
}

test "x11: review of #938: a key the input method gives back late keeps the latest input's time, not its own" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    w.input_time = 20; // a press after the key
    var k = ev(2, &.{ .{ 4, 10 }, .{ 12, w.window } });
    k[1] = 38;
    imLocal(&w, &k);
    try testing.expectEqual(20, w.input_time);
}

test "x11: review of #938: a wheel's emulated valuator motion scrolls nothing (its button did) but moves the baseline; the first notch after entering counts" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var b: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 0, 0, 0));
    // The first notch: its motion sets the baseline, its emulated
    // button is the notch.
    try sendXi(f, &w, .{ .source = 6, .valuators = &.{.{ 2, 10 }} });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 5, .source = 6, .flags = xinput.pointer_emulated });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 5, .source = 6, .flags = xinput.pointer_emulated });
    // The next: its valuators, its emulated button passed over.
    try sendXi(f, &w, .{ .source = 6, .valuators = &.{.{ 2, 11 }} });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 5, .source = 6, .flags = xinput.pointer_emulated });
    // Motion the server emulated from a wheel's button: no scroll.
    try sendXi(f, &w, .{ .source = 6, .flags = xinput.pointer_emulated, .valuators = &.{.{ 2, 13 }} });
    try sendXi(f, &w, .{ .source = 6, .valuators = &.{.{ 2, 14 }} });
    var evs: [32]Event = undefined;
    var scrolls: [8]Event.Scroll = undefined;
    var n: usize = 0;
    for (takeAll(&w, &evs)) |e| if (e == .scroll) {
        if (n < scrolls.len) scrolls[n] = e.scroll;
        n += 1;
    };
    try testing.expectEqual(3, n);
    for (scrolls[0..3]) |s| try testing.expectEqual(1, s.steps_y);
}

test "x11: review of #938: close frees popups' pixels though the out buffer can't take their DestroyWindow" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    f.flusher = w.conn;
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    testing.allocator.free(try w.popupPlaces(testing.allocator));
    _ = (try w.popupFrame(1)).?;
    w.conn.out_limit = w.conn.queued();
    w.close();
}

test "x11: review of #938: a popup bigger than the out buffer's limit raises it: its last rows go too" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setSize(4, 4);
    try w.present(try w.frame(), null);
    var big = menuAsk(1, 10, 20);
    big.width = 700;
    big.height = 500;
    try openPopups(f, &w, &.{big});
    testing.allocator.free(try w.popupPlaces(testing.allocator));
    const pf = (try w.popupFrame(1)).?;
    try testing.expect(w.conn.out_limit >= pf.frame.pixels.len * 4);
    // A frame of the window made again keeps it.
    try w.setSize(5, 5);
    _ = try w.frame();
    try testing.expect(w.conn.out_limit >= pf.frame.pixels.len * 4);
}

// #929: several windows on one connection.

/// A ChangeProperty's data (test-only), copied into `buf`.
fn dataOf(r: test_server.Request, buf: *[test_server.Request.kept]u8) []const u8 {
    const n = @min(r.card32(20) * (r.bytes[16] / 8), test_server.Request.kept - 24);
    @memcpy(buf[0..n], r.bytes[24..][0..n]);
    return buf[0..n];
}

/// The CreateGC requests made on `window`.
fn gcsOn(f: *Fake, window: u32) usize {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| n += @intFromBool(r.opcode == 55 and r.card32(8) == window);
    return n;
}

fn deleteWindow(f: *Fake, window: u32) [32]u8 {
    var del = ev(33, &.{ .{ 4, window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("WM_DELETE_WINDOW") } });
    del[1] = 32;
    return del;
}

test "x11: #929: openWindow makes another window on the connection: its own XID, GC and segment, the first's app id, mapped at its first frame" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setAppId("org.example.Two");
    try f.waitSeq(w.conn.sent);
    const interns = f.count(16, null);
    const queries = f.count(98, null);
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, f.count(1, null));
    const cw = f.nth(1, null, 1).?;
    try testing.expectEqual(o.window, cw.card32(4));
    try testing.expect(o.window != w.window and o.window != 0);
    try testing.expectEqual(0x100, cw.card32(8)); // the root
    try testing.expectEqual([2]u16{ 300, 200 }, [2]u16{ cw.card16(16), cw.card16(18) });
    try testing.expectEqual(1, gcsOn(f, o.window));
    var pb: [test_server.Request.kept]u8 = undefined;
    try testing.expectEqualStrings("Two", dataOf(propertyOn(f, o.window, p.wm_name).?, &pb));
    try testing.expectEqualStrings("org.example.Two\x00org.example.Two\x00", dataOf(propertyOn(f, o.window, p.wm_class).?, &pb));
    try testing.expect(propertyOn(f, o.window, f.atom("WM_PROTOCOLS")) != null);
    try testing.expect(propertyOn(f, o.window, f.atom("_NET_WM_PID")) != null);
    try testing.expect(propertyOn(f, o.window, p.wm_normal_hints) != null);
    try testing.expectEqual(1, countOn(f, test_server.xi_major, xinput.op.select_events, o.window));
    // Nothing asked of the server again.
    try testing.expectEqual(interns, f.count(16, null));
    try testing.expectEqual(queries, f.count(98, null));
    try testing.expectEqual(Event{ .resize = .{ .width = 300, .height = 200, .scale = 1 } }, o.nextEvent().?);
    try testing.expectEqual(null, o.nextEvent());
    // Mapped at its first frame alone, through a segment of its own.
    try testing.expectEqual(0, f.count(8, null));
    try o.present(try o.frame(), null);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 8, null, o.window));
    try testing.expectEqual(0, countOn(f, 8, null, w.window));
    try testing.expectEqual(1, f.count(test_server.shm_major, present_.shm_attach_fd));
    try testing.expectEqual(o.window, f.nth(test_server.shm_major, present_.shm_put_image, 0).?.card32(4));
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, f.count(test_server.shm_major, present_.shm_attach_fd));
    try testing.expect(f.nth(test_server.shm_major, present_.shm_attach_fd, 0).?.card32(4) != f.nth(test_server.shm_major, present_.shm_attach_fd, 1).?.card32(4));
}

test "x11: #929: one read, two windows: each its own sizes, Expose, close and ping; a DestroyNotify ends one alone" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    _ = w.nextEvent();
    _ = o.nextEvent();
    try sendWait(f, &w, &(configure(w.window, 310, 210) ++ configure(o.window, 320, 220)));
    try testing.expectEqual(Event{ .resize = .{ .width = 310, .height = 210, .scale = 1 } }, w.nextEvent().?);
    try testing.expectEqual(Event{ .resize = .{ .width = 320, .height = 220, .scale = 1 } }, o.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expectEqual(null, o.nextEvent());
    // Expose on the second: its frame back, on it.
    try w.present(try w.frame(), null);
    try o.present(try o.frame(), null);
    try f.waitSeq(w.conn.sent);
    const on_w = countOn(f, 72, null, w.window);
    const on_o = countOn(f, 72, null, o.window);
    try sendWait(f, &w, &expose(o.window, 1, 2, 3, 4));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(on_o + 1, countOn(f, 72, null, o.window));
    try testing.expectEqual(on_w, countOn(f, 72, null, w.window));
    // WM_DELETE_WINDOW and _NET_WM_PING to the second.
    var ping = ev(33, &.{ .{ 4, o.window }, .{ 8, f.atom("WM_PROTOCOLS") }, .{ 12, f.atom("_NET_WM_PING") }, .{ 16, 99 }, .{ 20, o.window } });
    ping[1] = 32;
    ping[0] |= 0x80;
    try sendWait(f, &w, &(deleteWindow(f, o.window) ++ ping));
    try testing.expectEqual(Event.close, o.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    try f.waitCount(25, null, 1);
    try testing.expectEqual(99, f.nth(25, null, 0).?.card32(28));
    // Destroyed: the second gone, the first not.
    try sendWait(f, &w, &structureEvent(17, o.window));
    try testing.expect(o.gone and !o.canDraw());
    try testing.expectEqual(Event.close, o.nextEvent().?);
    try testing.expect(!w.gone);
    try testing.expectEqual(null, w.nextEvent());
}

test "x11: #929: keys follow the focus from window to window; a held key stops repeating as it moves" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    var evs: [16]Event = undefined;
    var tb: [16]u8 = undefined;
    try sendWait(f, &w, &focusEvent_(o, true, 3));
    try testing.expect(o.activated and !w.activated);
    try sendWait(f, &w, &(keyEvent_(o, true, tk.a, 0, 1) ++ keyEvent_(o, false, tk.a, 0, 2)));
    try testing.expectEqualStrings("a", typedText(takeAll(o, &evs), &tb));
    try testing.expectEqualStrings("", typedText(takeAll(&w, &evs), &tb));
    // From the second to the first in one read.
    try sendWait(f, &w, &(focusEvent_(o, false, 3) ++ focusEvent_(&w, true, 3)));
    try testing.expect(w.activated and !o.activated);
    try sendWait(f, &w, &(keyEvent_(&w, true, tk.e, 0, 3) ++ keyEvent_(&w, false, tk.e, 0, 4)));
    try testing.expectEqualStrings("e", typedText(takeAll(&w, &evs), &tb));
    try testing.expectEqualStrings("", typedText(takeAll(o, &evs), &tb));
    // A FocusIn on the second with no FocusOut of the first: one has it.
    try sendWait(f, &w, &focusEvent_(o, true, 3));
    try testing.expect(o.activated and !w.activated);
    try testing.expectEqualSlices(Event, &.{.keyboard_leave}, takeAll(&w, &evs));
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    try testing.expect(w.activated and !o.activated);
    _ = takeAll(&w, &evs);
    _ = takeAll(o, &evs);
    // A key held in the first: the focus moving to the second ends it.
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 5));
    try testing.expect(w.keys.timeout(Connection.now()) != null);
    try sendWait(f, &w, &(focusEvent_(&w, false, 3) ++ focusEvent_(o, true, 3)));
    try testing.expectEqual(null, w.keys.timeout(Connection.now()));
    _ = takeAll(&w, &evs);
    _ = takeAll(o, &evs);
    // Its release, late, types nothing anywhere.
    try sendWait(f, &w, &keyEvent_(&w, false, tk.a, 0, 6));
    try testing.expectEqualStrings("", typedText(takeAll(o, &evs), &tb));
}

test "x11: #929: the pointer through XI2 to the window it's on: leaving one for the other is a leave and an enter" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    var evs: [16]Event = undefined;
    var b: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 3));
    _ = takeAll(&w, &evs);
    // Out of the first, into the second, in one read.
    var two: [256]u8 = undefined;
    const out_ev = xinput.testCrossing(&b, test_server.xi_major, xinput.ev.leave, w.window, 400, 6, 3);
    @memcpy(two[0..out_ev.len], out_ev);
    var b2: [128]u8 = undefined;
    const in_ev = xinput.testCrossing(&b2, test_server.xi_major, xinput.ev.enter, o.window, 7, 8, 3);
    @memcpy(two[out_ev.len..][0..in_ev.len], in_ev);
    try sendWait(f, &w, two[0 .. out_ev.len + in_ev.len]);
    try testing.expectEqualSlices(Event, &.{.pointer_leave}, takeAll(&w, &evs));
    try testing.expectEqualSlices(Event, &.{.{ .pointer_enter = .{ .x = 7, .y = 8 } }}, takeAll(o, &evs));
    // A press and a motion on the second, at its own place.
    try sendXi(f, &w, .{ .window = o.window, .evtype = xinput.ev.button_press, .detail = 1, .x = 10, .y = 11, .time = 9 });
    try sendXi(f, &w, .{ .window = o.window, .x = 12, .y = 13 });
    const got = takeAll(o, &evs);
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(10, got[0].pointer_button.x);
    try testing.expectEqual(Event{ .pointer_motion = .{ .x = 12, .y = 13 } }, got[1]);
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    // A key on the first and a press on the second in one read: each its own.
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    _ = takeAll(&w, &evs);
    var both: [512]u8 = undefined;
    const key = keyEvent_(&w, true, tk.a, 0, 10);
    @memcpy(both[0..32], &key);
    var pb: [512]u8 = undefined;
    const rel = xinput.testPointer(&pb, test_server.xi_major, .{ .window = o.window, .evtype = xinput.ev.button_release, .detail = 1, .x = 10, .y = 11, .time = 11 });
    @memcpy(both[32..][0..rel.len], rel);
    try sendWait(f, &w, both[0 .. 32 + rel.len]);
    try testing.expect(takeAll(&w, &evs)[0] == .key);
    try testing.expect(takeAll(o, &evs)[0] == .pointer_button);
}

test "x11: #929: core pointer events without XI2 go to the window they name" {
    const f = try Fake.start(.{ .shm = false, .xi = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    var evs: [8]Event = undefined;
    try sendWait(f, &w, &coreButton(o, 4, 1, 3, 4, 0));
    const got = takeAll(o, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(3, got[0].pointer_button.x);
    try testing.expectEqual(0, takeAll(&w, &evs).len);
}

test "x11: #929: what the connection has once is asked once and applied to every window: the scale, the frame time, the cursor" {
    const f = try Fake.start(.{ .shm = false, .randr = true });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    const o = try w.openWindow("Two", 300, 200);
    try testing.expectEqual(w.frame_ms, o.frame_ms);
    // Xft.dpi doubled: both at scale 2, their pixels kept.
    f.setProperty(w.root, p.resource_manager, p.string, 8, "Xft.dpi: 192\n", false);
    try sendWait(f, &w, &test_server.propertyNotify(w.root, p.resource_manager, true));
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual(240, o.scale120);
    try testing.expectEqual(2, o.scale());
    try testing.expectEqual([2]i32{ 150, 100 }, [2]i32{ o.restore_width, o.restore_height });
    // A cursor: made once, set on both.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var tb: [256]u8 = undefined;
    try w.setCursorEnv(.{ .theme = "t", .path = try testTheme(&tmp, 2, &tb) });
    try w.setCursor(.text);
    try o.setCursor(.text);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(test_server.render_major, cursor_.op.create_cursor));
    try testing.expect(o.cursor_xid != 0 and o.cursor_xid == w.cursor_xid);
    // The second closed: the cursors stay; the first's close frees them.
    o.close();
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, f.count(95, null));
    w.close();
    f.flusher = null;
    try f.waitCount(95, null, 1); // FreeCursor
}

test "x11: #929: each window's ShmCompletion is its own; one MIT-SHM error sends both in strips" {
    const f = try Fake.start(.{ .no_completion = true });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try w.present(try w.frame(), null);
    try o.present(try o.frame(), null);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, w.shm.?.pending);
    try testing.expectEqual(1, o.shm.?.pending);
    // The second's completion alone.
    var done = ev(test_server.shm_first_event, &.{ .{ 4, o.window }, .{ 12, o.shm.?.seg } });
    try sendWait(f, &w, &done);
    try testing.expectEqual(1, w.shm.?.pending);
    try testing.expectEqual(0, o.shm.?.pending);
    done = ev(test_server.shm_first_event, &.{ .{ 4, w.window }, .{ 12, w.shm.?.seg } });
    try sendWait(f, &w, &done);
    try testing.expectEqual(0, w.shm.?.pending);
    // An MIT-SHM error: both broken, both whole in strips.
    var err: [32]u8 = @splat(0);
    err[1] = 10; // BadAccess
    err[10] = test_server.shm_major;
    std.mem.writeInt(u16, err[8..10], present_.shm_attach_fd, .little);
    try sendWait(f, &w, &err);
    try f.waitSeq(w.conn.sent);
    try testing.expect(w.shm.?.broken and o.shm.?.broken);
    try testing.expect(countOn(f, 72, null, w.window) > 0);
    try testing.expect(countOn(f, 72, null, o.window) > 0);
}

test "x11: #929: a copy in the second window owns CLIPBOARD as the first's XID; a paste asked there is heard there" {
    const f = try Fake.start(.{ .shm = false, .offer = "theirs" });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try sendWait(f, &w, &focusEvent_(o, true, 3));
    try sendWait(f, &w, &keyEvent_(o, true, tk.a, 0, 500));
    try testing.expect(try o.setClipboard("ours"));
    try f.waitSeq(w.conn.sent);
    const own = f.nth(22, null, -1).?; // SetSelectionOwner
    try testing.expectEqual(w.window, own.card32(4));
    try testing.expectEqual(500, own.card32(12));
    const mine = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(mine);
    try testing.expectEqualStrings("ours", mine);
    // Another client copies; the second window pastes.
    f.send(&test_server.selectionClear(700, w.window, w.atoms.clipboard));
    f.setOwner(w.atoms.clipboard, 0x888);
    try sendWait(f, &w, &keyEvent_(o, true, tk.e, 0, 800));
    try testing.expectEqual(null, try o.readClipboard(testing.allocator));
    var evs: [16]Event = undefined;
    var pasted = false;
    for (0..200) |_| {
        _ = try w.wait(10);
        for (takeAll(o, &evs)) |e| pasted = pasted or e == .paste;
        if (pasted) break;
    }
    try testing.expect(pasted);
    const got = (try o.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("theirs", got);
}

test "x11: #929: setDialog: WM_TRANSIENT_FOR, a dialog's type and modal before mapping, client messages after, none again" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = &.{"_NET_WM_STATE"} });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try o.setDialog(&w, true);
    try f.waitSeq(w.conn.sent);
    var pb: [test_server.Request.kept]u8 = undefined;
    try testing.expectEqual(w.window, std.mem.readInt(u32, dataOf(propertyOn(f, o.window, p.wm_transient_for).?, &pb)[0..4], .little));
    try testing.expectEqual(f.atom("_NET_WM_WINDOW_TYPE_DIALOG"), std.mem.readInt(u32, dataOf(propertyOn(f, o.window, f.atom("_NET_WM_WINDOW_TYPE")).?, &pb)[0..4], .little));
    try testing.expectEqual(f.atom("_NET_WM_STATE_MODAL"), std.mem.readInt(u32, dataOf(propertyOn(f, o.window, f.atom("_NET_WM_STATE")).?, &pb)[0..4], .little));
    // Mapped: modal off and on by client messages.
    try o.present(try o.frame(), null);
    try o.setDialog(&w, false);
    try o.setDialog(&w, true);
    try f.waitSeq(w.conn.sent);
    var sent: [8]Sent = undefined;
    const msgs = sentOfType(f, f.atom("_NET_WM_STATE"), &sent);
    try testing.expectEqual(2, msgs.len);
    try testing.expectEqual([2]u32{ ewmh.remove, f.atom("_NET_WM_STATE_MODAL") }, [2]u32{ msgs[0].data[0], msgs[0].data[1] });
    try testing.expectEqual([2]u32{ ewmh.add, f.atom("_NET_WM_STATE_MODAL") }, [2]u32{ msgs[1].data[0], msgs[1].data[1] });
    try testing.expectEqual(o.window, msgs[0].window);
    // No parent: WM_TRANSIENT_FOR deleted, the type normal again.
    try o.setDialog(null, false);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 19, null, o.window)); // DeleteProperty
    try testing.expectEqual(f.atom("_NET_WM_WINDOW_TYPE_NORMAL"), std.mem.readInt(u32, dataOf(propertyOn(f, o.window, f.atom("_NET_WM_WINDOW_TYPE")).?, &pb)[0..4], .little));
}

test "x11: #929: the second window closed: its GC, window and segment go, the cursors stay; events naming it later dropped" {
    const f = try Fake.start(.{});
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    try o.present(try o.frame(), null);
    const xid = o.window;
    const gc = o.gc;
    o.close();
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 4, null, xid)); // DestroyWindow
    try testing.expectEqual(1, countOn(f, 60, null, gc)); // FreeGC
    try testing.expectEqual(1, f.count(test_server.shm_major, 2)); // ShmDetach
    try testing.expectEqual(0, f.count(95, null)); // no FreeCursor
    try testing.expectEqual(0, w.others.items.len);
    // Late events naming it: nobody's.
    try sendWait(f, &w, &(configure(xid, 9, 9) ++ deleteWindow(f, xid)));
    var evs: [8]Event = undefined;
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    // The first draws on.
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 8, null, w.window));
    // A synthetic structure event to the first is still refused.
    var fake_destroy = structureEvent(17, w.window);
    fake_destroy[0] |= 0x80;
    try sendWait(f, &w, &fake_destroy);
    try testing.expect(!w.gone);
}

test "x11: #929: one grab at a time: a menu in the second closes the first's; a press on the first ends the second's, used up" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try o.present(try o.frame(), null);
    var b: [128]u8 = undefined;
    // The master pointer named, on each.
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 3));
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    try testing.expectEqual(Grab.held, w.grab_pointer);
    try sendWait(f, &w, &(mapNotify(o.window)));
    try openPopups(f, o, &.{menuAsk(1, 10, 20)});
    try settle(o);
    try testing.expectEqual(Grab.held, o.grab_pointer);
    try testing.expectEqual(Grab.none, w.grab_pointer);
    const first_places = try w.popupPlaces(testing.allocator);
    defer testing.allocator.free(first_places);
    try testing.expect(first_places[0].done);
    var evs: [8]Event = undefined;
    _ = takeAll(&w, &evs);
    // A press on the first while the second's menu grabs: the menu ends,
    // the press is nobody's click.
    try sendXi(f, &w, .{ .window = w.window, .evtype = xinput.ev.button_press, .detail = 1, .x = 5, .y = 6, .time = 90 });
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    const places = try o.popupPlaces(testing.allocator);
    defer testing.allocator.free(places);
    try testing.expect(places[0].done);
    try testing.expectEqual(Grab.none, o.grab_pointer);
}

test "x11: #929: the first window retired: unmapped, withdrawn, its XID kept; the second draws and types; the clipboard still answered" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    const o = try w.openWindow("Two", 300, 200);
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 500));
    try testing.expect(try w.setClipboard("kept"));
    w.retire();
    try testing.expect(w.retired and !w.canDraw());
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 10, null, w.window)); // UnmapWindow
    try testing.expectEqual(0, countOn(f, 4, null, w.window)); // not destroyed
    // The synthetic UnmapNotify to the root (ICCCM § 4.1.4).
    var sends: [1024]test_server.Request = undefined;
    var withdrawn = false;
    for (f.requests(&sends)) |r| withdrawn = withdrawn or (r.opcode == 25 and r.card32(4) == w.root and r.bytes[12] == 18 and r.card32(20) == w.window);
    try testing.expect(withdrawn);
    // Events naming it: dropped.
    try sendWait(f, &w, &(configure(w.window, 9, 9) ++ deleteWindow(f, w.window)));
    var evs: [8]Event = undefined;
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    // The second draws and types.
    try o.present(try o.frame(), null);
    try sendWait(f, &w, &focusEvent_(o, true, 3));
    var tb: [8]u8 = undefined;
    try sendWait(f, &w, &(keyEvent_(o, true, tk.e, 0, 600) ++ keyEvent_(o, false, tk.e, 0, 601)));
    try testing.expectEqualStrings("e", typedText(takeAll(o, &evs), &tb));
    // A paster asks the first's copy: answered.
    try sendWait(f, &w, &test_server.selectionRequest(650, w.window, 0x777, w.atoms.clipboard, f.atom("UTF8_STRING"), 0x500));
    try f.waitSeq(w.conn.sent);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("kept", f.property(0x777, 0x500, &buf).?.data);
    // Its time come, nothing queued: still nothing to draw.
    std.Io.sleep(testing.io, .fromMilliseconds(40), .awake) catch {};
    _ = try w.wait(0);
    try testing.expect(!w.conn.wantsWrite() and !w.canDraw());
    // The first closed with the second open: the second's window too;
    // the second gone, its own close after sends nothing.
    const second = o.window;
    const first = w.window;
    // Its connection is freed by the close: the fake flushes it no more.
    f.flusher = null;
    w.close();
    try testing.expect(o.orphaned and o.gone and !o.canDraw());
    try testing.expect(!try o.launchToken(1)); // review of #1040: its connection is gone
    try testing.expectError(error.Disconnected, o.frame());
    try o.present(undefined, null);
    try o.request(.minimize);
    o.close();
    try f.waitCount(4, null, 2); // DestroyWindow, both
    try testing.expectEqual(1, countOn(f, 4, null, second));
    try testing.expectEqual(1, countOn(f, 4, null, first));
}

test "x11: #929: out of memory opening a second window: nothing sent, the first as it was" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try f.waitSeq(w.conn.sent);
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const gpa = w.gpa;
    var i: usize = 0;
    while (true) : (i += 1) {
        fa = .init(gpa, .{ .fail_index = i });
        w.gpa = fa.allocator();
        const sent = w.conn.sent;
        const got = w.openWindow("Two", 30, 20);
        w.gpa = gpa;
        if (got) |o| {
            o.close();
            break;
        } else |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            try testing.expectEqual(sent, w.conn.sent);
            try testing.expectEqual(0, w.others.items.len);
        }
    }
    try testing.expect(i > 0);
}

test "x11: #929: a held key repeats into the window with the focus; RandR's pace is every window's" {
    const modes: []const [5]u32 = &.{ .{ 0x50, 148_500_000, 2200, 1125, 0 }, .{ 0x51, 356_400_000, 2200, 1125, 0 } };
    const f = try Fake.start(.{ .shm = false, .repeat_delay = 30, .repeat_interval = 10, .crtcs = &.{ 0x41, 0x42 }, .crtc_modes = &.{ 0x50, 0 }, .modes = modes });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try testing.expectEqual(16, o.frame_ms);
    try sendWait(f, &w, &focusEvent_(o, true, 3));
    try sendWait(f, &w, &keyEvent_(o, true, tk.a, 0, 1));
    const t0 = Connection.now();
    var repeats: usize = 0;
    while (repeats < 2 and Connection.now() - t0 < 2000) {
        _ = try w.wait(100);
        while (o.nextEvent()) |e| if (e == .key and e.key.repeat) {
            repeats += 1;
        };
        while (w.nextEvent()) |e| try testing.expect(e != .key);
    }
    try testing.expectEqual(2, repeats);
    try sendWait(f, &w, &keyEvent_(o, false, tk.a, 0, 2));
    // A faster monitor lit: both windows paced to it.
    f.acquire();
    f.opts.crtc_modes = &.{ 0x50, 0x51 };
    f.release();
    var change: [32]u8 = @splat(0);
    change[0] = test_server.randr_first_event + 1; // RRNotify
    try sendWait(f, &w, &change);
    try settle(&w);
    try testing.expectEqual(6, w.frame_ms);
    try testing.expectEqual(6, o.frame_ms);
}

test "x11: #929: an out buffer without room for a second window: Stalled, nothing sent" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const sent = w.conn.sent;
    const limit = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued() + 64;
    try testing.expectError(error.Stalled, w.openWindow("Two", 30, 20));
    w.conn.out_limit = limit;
    try testing.expectEqual(sent, w.conn.sent);
    try testing.expectEqual(0, w.others.items.len);
    const o = try w.openWindow("Two", 30, 20);
    o.close();
}

test "x11: #929: wait paces the other windows too: one due wakes it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try w.present(try w.frame(), null);
    try o.present(try o.frame(), null);
    w.next_frame_ms = Connection.now() + 60_000;
    o.next_frame_ms = Connection.now() + 30;
    // Review: the server's startup messages answered first, so the wait
    // below meets a quiet connection; then the other window's frame,
    // well ahead, is what ends it.
    for (0..64) |_| if (!try w.wait(0)) break;
    o.next_frame_ms = Connection.now() + 30;
    const t = Connection.now();
    // Waits until the second window may draw: at least once, at most 16
    // times (a late message, or the socket taking queued strips, ends one
    // early: wait's false is no timeout then), within 5 s. A wait timing
    // out before it is due would spend the 16 in under 30 ms; one paced
    // by the first's 60 s alone would pass the 5 s.
    var waits: usize = 0;
    while (true) {
        _ = try w.wait(null);
        waits += 1;
        if (o.canDraw() or waits == 16 or Connection.now() - t >= 5_000) break;
    }
    try testing.expect(o.canDraw());
    try testing.expect(Connection.now() - t < 5_000);
    try testing.expect(Connection.now() - t >= 30);
}

test "x11: #929 review: the out buffer's limit holds every window's frame: a small window's frame doesn't cut the main one's strips; a big one closed gives it back" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    const main = try w.frame();
    _ = try o.frame();
    // The server reads nothing: every strip of the main window's whole
    // frame waits in the out buffer, none owed.
    f.pause(true);
    try w.present(main, null);
    try testing.expect(!w.needsCommit());
    f.pause(false);
    try f.waitSeq(w.conn.sent);
    const limit = w.conn.out_limit;
    const big = try w.openWindow("Big", 1600, 1200);
    _ = try big.frame();
    try testing.expect(w.conn.out_limit > limit);
    big.close();
    try testing.expectEqual(limit, w.conn.out_limit);
}

test "x11: #929 review: retired with the out buffer full: withdrawn once there's room" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    const limit = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued();
    w.retire();
    w.conn.out_limit = limit;
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, countOn(f, 10, null, w.window));
    for (0..3) |_| _ = try o.wait(0);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 10, null, w.window)); // UnmapWindow
    var sends: [1024]test_server.Request = undefined;
    var withdrawn: usize = 0;
    for (f.requests(&sends)) |r| withdrawn += @intFromBool(r.opcode == 25 and r.card32(4) == w.root and r.bytes[12] == 18 and r.card32(20) == w.window);
    try testing.expectEqual(1, withdrawn);
}

test "x11: #929 review: setDialog with no room: Stalled, nothing sent; all of it before the window maps once there's room" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = &.{"_NET_WM_STATE"} });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try f.waitSeq(w.conn.sent);
    const sent = w.conn.sent;
    const limit = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued() + 40; // one ChangeProperty's room, not all
    try testing.expectError(error.Stalled, o.setDialog(&w, true));
    try testing.expectEqual(sent, w.conn.sent);
    w.conn.out_limit = limit;
    try o.present(try o.frame(), null);
    try f.waitSeq(w.conn.sent);
    const map = f.nth(8, null, 0).?;
    var pb: [test_server.Request.kept]u8 = undefined;
    const tf = propertyOn(f, o.window, p.wm_transient_for).?;
    try testing.expect(tf.seq < map.seq);
    try testing.expectEqual(w.window, std.mem.readInt(u32, dataOf(tf, &pb)[0..4], .little));
    const st = propertyOn(f, o.window, f.atom("_NET_WM_STATE")).?;
    try testing.expect(st.seq < map.seq);
    try testing.expectEqual(f.atom("_NET_WM_STATE_MODAL"), std.mem.readInt(u32, dataOf(st, &pb)[0..4], .little));
}

test "x11: #929 review: a closed window's questions the server refuses after its close are dropped quietly" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    f.goneWindow(o.window);
    try o.ask(.allowed); // GetProperty: BadWindow
    o.close();
    try f.waitSeq(w.conn.sent);
    for (0..5) |_| _ = try w.wait(10);
    try testing.expect(!w.logged.isSet(3));
}

test "x11: #929 review: retired, the first's dialogs are transient for the root; the window manager dropping modal lets setDialog send it again" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = &.{"_NET_WM_STATE"} });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try o.setDialog(&w, true);
    try o.present(try o.frame(), null);
    // Mapped by the window manager without MODAL: modal no more.
    f.setProperty(o.window, f.atom("_NET_WM_STATE"), p.atom, 32, "", false);
    try sendWait(f, &w, &mapNotify(o.window));
    for (0..200) |_| {
        if (o.pending_len == 0) break;
        _ = try w.wait(10);
    }
    try testing.expect(!o.modal);
    try o.setDialog(&w, true);
    try f.waitSeq(w.conn.sent);
    var sent: [8]Sent = undefined;
    const msgs = sentOfType(f, f.atom("_NET_WM_STATE"), &sent);
    try testing.expectEqual(1, msgs.len);
    try testing.expectEqual([2]u32{ ewmh.add, f.atom("_NET_WM_STATE_MODAL") }, [2]u32{ msgs[0].data[0], msgs[0].data[1] });
    // The first retired: its dialog transient for the root (EWMH: for
    // its group).
    w.retire();
    try f.waitSeq(w.conn.sent);
    var pb: [test_server.Request.kept]u8 = undefined;
    try testing.expectEqual(w.root, std.mem.readInt(u32, dataOf(propertyOn(f, o.window, p.wm_transient_for).?, &pb)[0..4], .little));
}

test "x11: #929 review: a paste asked from the first, which retires before it's in, is heard by a window still open" {
    const f = try Fake.start(.{ .shm = false, .offer = "theirs" });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try sendWait(f, &w, &keyEvent_(&w, true, tk.e, 0, 800));
    f.setOwner(w.atoms.clipboard, 0x888);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    w.retire();
    var evs: [16]Event = undefined;
    var pasted = false;
    for (0..200) |_| {
        _ = try o.wait(10);
        for (takeAll(o, &evs)) |e| pasted = pasted or e == .paste;
        if (pasted) break;
    }
    try testing.expect(pasted);
    try testing.expectEqual(0, w.events.len);
}

test "x11: #929 review: a second window's popup: its ConfigureNotify is its place, the first's untouched" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try o.present(try o.frame(), null);
    try sendWait(f, &w, &mapNotify(o.window));
    try openPopups(f, o, &.{tipAsk(1, 10, 20)});
    try testing.expectEqual(1, o.popups_len);
    const pp = &o.popups[0];
    const changes = o.popup_changes;
    const first = w.popup_changes;
    var c = ev(22, &.{ .{ 4, pp.xid }, .{ 8, pp.xid } });
    std.mem.writeInt(i16, c[16..18], 300, .little);
    std.mem.writeInt(i16, c[18..20], 400, .little);
    try sendWait(f, &w, &c);
    try testing.expectEqual(300 + pp.placed.margin, pp.placed.box[0]);
    try testing.expectEqual(400 + pp.placed.margin, pp.placed.box[1]);
    try testing.expect(o.popup_changes != changes);
    try testing.expectEqual(first, w.popup_changes);
}

// #936: popups follow the compositor and the window's moves.

/// `with_compositor` with XFIXES.
const with_xfixes: test_server.Options = .{ .shm = false, .compositor = true, .xfixes = true, .test_setup = .{ .argb = true } };

test "#936: with XFIXES the compositing manager's selection is watched: its version asked, then SelectSelectionInput of the screen's _NET_WM_CM_S<n> on the root before its owner is asked; without XFIXES nothing" {
    for ([_]struct { u8, bool }{ .{ 0, true }, .{ 1, true }, .{ 0, false } }) |c| {
        var o = with_xfixes;
        o.test_setup.screens = 2;
        o.compositor_screen = c[0];
        o.xfixes = c[1];
        const f = try Fake.start(o);
        defer f.stop();
        const conn = try Connection.open(testing.allocator, f.takeClient(), null, c[0], 1000);
        var w = try open(testing.allocator, conn, "Hello");
        f.flusher = w.conn;
        defer w.close();
        try testing.expect(w.composited);
        try f.waitSeq(w.conn.sent);
        if (!c[1]) {
            try testing.expectEqual(0, f.count(test_server.xfixes_major, null));
            try testing.expectEqual(null, w.xfixes);
            continue;
        }
        const qv = f.nth(test_server.xfixes_major, 0, 0).?;
        try testing.expectEqual([2]u32{ 5, 0 }, [2]u32{ qv.card32(4), qv.card32(8) });
        const sel = f.nth(test_server.xfixes_major, 2, 0).?;
        try testing.expect(qv.seq < sel.seq);
        var name: [16]u8 = undefined;
        const cm = f.atom(try std.fmt.bufPrint(&name, "_NET_WM_CM_S{d}", .{c[0]}));
        try testing.expectEqual([3]u32{ w.root, cm, 7 }, [3]u32{ sel.card32(4), sel.card32(8), sel.card32(12) });
        var reqs: [256]test_server.Request = undefined;
        const owner_seq = for (f.requests(&reqs)) |r| {
            if (r.opcode == 23 and r.card32(4) == cm) break r.seq;
        } else 0;
        try testing.expect(sel.seq < owner_seq);
    }
}

test "#936: the compositing manager quitting with a menu open: every window's popups back in the window, the popup destroyed, the grabs let go; one starting: popups of their own again; another's notify or another selection's changes nothing" {
    const f = try Fake.start(with_xfixes);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try o.present(try o.frame(), null);
    try sendWait(f, &w, &mapNotify(o.window));
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    var xb: [4]u32 = undefined;
    const menu = popupXids(f, &xb)[0];
    try testing.expect(w.canPopup() and o.canPopup());
    const changes = .{ w.popup_changes, o.popup_changes };
    // Sent by another client, or of another selection: nothing.
    f.xfixesNotify(1, 0, true, 0);
    _ = try w.wait(100);
    f.xfixesNotify(1, 0, false, f.atom("CLIPBOARD"));
    _ = try w.wait(100);
    try testing.expect(w.canPopup() and o.canPopup());
    try testing.expectEqual(changes, .{ w.popup_changes, o.popup_changes });
    // The compositor's window destroyed (an owner named all the same):
    // none from now on.
    f.setCompositor(false);
    f.xfixesNotify(1, 0x55, false, 0);
    _ = try w.wait(1000);
    try testing.expect(!w.canPopup() and !o.canPopup());
    try testing.expect(w.popup_changes != changes[0] and o.popup_changes != changes[1]);
    try w.syncPopups(&.{menuAsk(1, 10, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, w.popups_len);
    try testing.expectEqual(1, countOn(f, 4, null, menu));
    try testing.expectEqual(1, f.count(32, null)); // UngrabKeyboard
    try testing.expectEqual(1, f.count(test_server.xi_major, xinput.op.ungrab_device));
    // One starts: popups of their own again.
    f.setCompositor(true);
    const off = w.popup_changes;
    f.xfixesNotify(0, 0x778, false, 0);
    _ = try w.wait(1000);
    try testing.expect(w.canPopup() and o.canPopup());
    try testing.expect(w.popup_changes != off);
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try testing.expectEqual(2, popupXids(f, &xb).len);
}

test "#936: Ui.run: the compositing manager quits with a menu open on a window of its own: the next frames draw it in the window, nothing waits" {
    const Ui = @import("../../core/Ui.zig");
    const widgets = @import("../../widgets/widgets.zig");
    const f = try Fake.start(with_xfixes);
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.reduced_motion = true;
    const App = struct {
        fake: *Fake,
        window: *Window,
        open: bool = true,
        frames: usize = 0,
        quit: bool = false,
        in_window: usize = 0,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            app.frames += 1;
            try fr.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = fr.width, .h = fr.height }, .color = .hex(0x336699) } });
            if (try widgets.beginPopup(fr, @src(), &app.open, .{ .x = 10, .y = 5, .w = 20, .h = 8 }, 40, 30, .{})) |pop| try pop.end();
            const shown = for (fr.popup_places) |pl| {
                if (pl.box != null) break true;
            } else false;
            if (shown and !app.quit and app.window.popups_len == 1) {
                app.quit = true;
                app.fake.setCompositor(false);
                app.fake.xfixesNotify(2, 0, false, 0);
            }
            if (app.quit and !fr.popup_native and app.open) app.in_window += 1;
            if (app.in_window > 2 or app.frames > 400) fr.closeWindow();
            fr.redrawIn(10);
        }
    };
    var app: App = .{ .fake = f, .window = &w };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.quit and app.open);
    try testing.expect(app.in_window > 2);
    try testing.expectEqual(0, w.popups_len);
    var xb: [4]u32 = undefined;
    const xs = popupXids(f, &xb);
    try testing.expectEqual(1, xs.len);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 4, null, xs[0]));
}

/// A ConfigureNotify of `window` (test-only), as the window manager
/// sends one (`sent`) or the server.
fn configureAt(window: u32, x: i16, y: i16, width: u16, height: u16, sent: bool) [32]u8 {
    var b = configure(window, width, height);
    std.mem.writeInt(i16, b[16..18], x, .little);
    std.mem.writeInt(i16, b[18..20], y, .little);
    if (sent) b[0] |= 0x80;
    return b;
}

test "#936: the window moved with a popup open: its place asked again on any ConfigureNotify (the window manager's too, which changes no size), the popup moved by as much, where it is in the window unchanged; none asked without popups" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    // No popup: nothing asked.
    try sendWait(f, &w, &configureAt(w.window, 400, 300, 777, 555, true));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, f.count(40, null));
    try testing.expectEqual(800, w.width);
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    var xb: [4]u32 = undefined;
    const menu = popupXids(f, &xb)[0];
    const gpa = testing.allocator;
    const before = try w.popupPlaces(gpa);
    defer gpa.free(before);
    const at = w.popups[0].placed.window();
    try testing.expectEqual(1, f.count(40, null));
    // A popup's synthetic configure is still nobody's.
    const place = w.popups[0].placed;
    try sendWait(f, &w, &configureAt(menu, 5, 5, 10, 10, true));
    try testing.expectEqual(place, w.popups[0].placed);
    // The window manager's synthetic configure: the window's place on
    // the root asked again; the size its x, y and size say not taken.
    f.setOrigin(160, 90);
    const changes = w.popup_changes;
    try sendWait(f, &w, &configureAt(w.window, 160, 90, 777, 555, true));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, f.count(40, null));
    try testing.expectEqual(800, w.width);
    try testing.expectEqual(600, w.height);
    for (0..200) |_| {
        if (w.popup_changes != changes) break;
        _ = try w.wait(5);
    }
    try testing.expect(w.popup_changes != changes); // a frame syncs them
    try testing.expectEqual([2]i32{ 160, 90 }, w.origin.?);
    try w.syncPopups(&.{menuAsk(1, 10, 20)});
    try f.waitSeq(w.conn.sent);
    const cw = f.nth(12, null, -1).?;
    try testing.expectEqual(menu, cw.card32(4));
    try testing.expectEqual([2]i16{ @intCast(at[0] + 60), @intCast(at[1] + 40) }, [2]i16{ i16At(cw, 12), i16At(cw, 16) });
    const after = try w.popupPlaces(gpa);
    defer gpa.free(after);
    try testing.expectEqual(before[0].box.?, after[0].box.?);
    // The server's own configure asks it too.
    try sendWait(f, &w, &configureAt(w.window, 0, 0, 800, 600, false));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(3, f.count(40, null));
}

test "#936: two moves in one read with the place on its way: asked once more after it; no room for the question: owed, asked at the next sync; an answer after the popups closed isn't used" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    try testing.expectEqual(1, f.count(40, null));
    const two = configureAt(w.window, 1, 1, 800, 600, true) ++ configureAt(w.window, 2, 2, 800, 600, true);
    try sendWait(f, &w, &two);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(3, f.count(40, null));
    // No room: nothing sent, never Stalled; the next sync asks.
    const limit = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued();
    try sendWait(f, &w, &configureAt(w.window, 3, 3, 800, 600, true));
    w.conn.out_limit = limit;
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(3, f.count(40, null));
    try w.syncPopups(&.{menuAsk(1, 10, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(4, f.count(40, null));
    try settle(&w);
    // Asked, then the popups close before the answer: not used.
    f.pause(true);
    try sendWait(f, &w, &configureAt(w.window, 4, 4, 800, 600, true));
    try w.syncPopups(&.{});
    f.pause(false);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(null, w.origin);
}

test "#936: popups carry the app id's WM_CLASS once it is set; before, none" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    try openPopups(f, &w, &.{tipAsk(1, 10, 20)});
    var xb: [4]u32 = undefined;
    try testing.expectEqual(null, propertyOn(f, popupXids(f, &xb)[0], p.wm_class));
    try w.syncPopups(&.{});
    try w.setAppId("org.example.Hello");
    try openPopups(f, &w, &.{tipAsk(2, 10, 20)});
    const r = propertyOn(f, popupXids(f, &xb)[1], p.wm_class).?;
    var db: [test_server.Request.kept]u8 = undefined;
    try testing.expectEqualStrings("org.example.Hello\x00org.example.Hello\x00", dataOf(r, &db));
}

test "#936: a grabbing popup's kind types its window: DROPDOWN_MENU, COMBO, POPUP_MENU; a tooltip TOOLTIP whatever its kind" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    var a = menuAsk(1, 10, 20);
    a.kind = .dropdown_menu;
    var b = menuAsk(2, 100, 20);
    b.kind = .combo;
    var c = tipAsk(3, 300, 40);
    c.kind = .combo;
    try openPopups(f, &w, &.{ a, b, c, menuAsk(4, 200, 20) });
    var xb: [4]u32 = undefined;
    const xs = popupXids(f, &xb);
    try testing.expectEqual(4, xs.len);
    const type_atom = f.atom("_NET_WM_WINDOW_TYPE");
    for (xs, [_][]const u8{ "_NET_WM_WINDOW_TYPE_DROPDOWN_MENU", "_NET_WM_WINDOW_TYPE_COMBO", "_NET_WM_WINDOW_TYPE_TOOLTIP", "_NET_WM_WINDOW_TYPE_POPUP_MENU" }) |x, name| {
        try testing.expectEqual(f.atom(name), propertyOn(f, x, type_atom).?.card32(24));
    }
}

test "#936: a menu opened by keys before any XI2 event: the pointer grabbed on the master pointer XIQueryDevice lists; none listed: the keyboard alone" {
    for ([_]bool{ false, true }) |none| {
        var o = with_compositor;
        o.no_master_pointer = none;
        const f = try Fake.start(o);
        defer f.stop();
        var w = try popupWindow(f);
        defer w.close();
        try testing.expectEqual(if (none) null else @as(?u16, 2), w.pointer_device);
        // Opened before the devices' answer: the keyboard first, the
        // pointer as soon as they come (a new hierarchy asks them).
        w.pointer_device = null;
        try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
        try settle(&w);
        try testing.expectEqual(1, f.count(31, null));
        try testing.expectEqual(0, f.count(test_server.xi_major, xinput.op.grab_device));
        var h: [32]u8 = @splat(0);
        h[0] = wire.generic_event;
        h[1] = test_server.xi_major;
        std.mem.writeInt(u16, h[8..10], xinput.ev.hierarchy, .little);
        try sendWait(f, &w, &h);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(@intFromBool(!none), f.count(test_server.xi_major, xinput.op.grab_device));
        if (!none) try testing.expectEqual(2, f.nth(test_server.xi_major, xinput.op.grab_device, 0).?.card16(16));
        try testing.expectEqual(0, f.count(26, null));
    }
}

test "#936: a refused grab asked again at the next key or button, then held; three times at most an opening, then left; a new opening tries again" {
    {
        var o = with_compositor;
        o.grab_refusals = 1;
        const f = try Fake.start(o);
        defer f.stop();
        var w = try popupWindow(f);
        defer w.close();
        try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
        try settle(&w);
        try testing.expectEqual(Grab.refused, w.grab_keyboard);
        try testing.expectEqual(Grab.held, w.grab_pointer);
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .time = 5 });
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(Grab.held, w.grab_keyboard);
        try testing.expectEqual(2, f.count(31, null));
        try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .time = 6 });
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(2, f.count(31, null));
        try testing.expectEqual(1, f.count(test_server.xi_major, xinput.op.grab_device));
    }
    var o = with_compositor;
    o.grab_refusals = 100;
    const f = try Fake.start(o);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    for (0..4) |k| {
        const key = keyEvent_(&w, k % 2 == 0, tk.a, 0, @intCast(10 + k));
        try sendWait(f, &w, &key);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
    }
    try testing.expectEqual(3, f.count(31, null));
    try testing.expectEqual(3, f.count(test_server.xi_major, xinput.op.grab_device));
    try w.syncPopups(&.{});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, f.count(32, null) + f.count(test_server.xi_major, xinput.op.ungrab_device));
    try openPopups(f, &w, &.{menuAsk(2, 10, 20)});
    try settle(&w);
    try testing.expectEqual(4, f.count(31, null));
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 20));
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(5, f.count(31, null));
}

test "#936: a popup destroyed under the pointer: no enter after it, a leave; an enter into the window after it, a motion; so too another client's DestroyNotify" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var evs: [8]Event = undefined;
    // Closed by the app over another client's window: its
    // DestroyNotify, no enter before it, a leave; nothing else flushes
    // it before.
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    var xb: [4]u32 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, popupXids(f, &xb)[0], 1, 1, 3));
    _ = takeAll(&w, &evs);
    try w.syncPopups(&.{});
    try sendWait(f, &w, &expose(w.window, 0, 0, 1, 1));
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    try sendWait(f, &w, &structureEvent(17, popupXids(f, &xb)[0]));
    var got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(Event.pointer_leave, got[0]);
    // Closed, the server's enter into the window after: a motion.
    try openPopups(f, &w, &.{menuAsk(2, 10, 20)});
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, popupXids(f, &xb)[1], 1, 1, 3));
    _ = takeAll(&w, &evs);
    try w.syncPopups(&.{});
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, w.window, 3, 4, 3));
    try sendWait(f, &w, &structureEvent(17, popupXids(f, &xb)[1]));
    got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(Event.Point{ .x = 3, .y = 4 }, got[0].pointer_motion);
    // Left before it closed: no leave again.
    try openPopups(f, &w, &.{menuAsk(4, 10, 20)});
    const x4 = popupXids(f, &xb)[2];
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, x4, 1, 1, 3));
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.leave, x4, 1, 1, 3));
    _ = takeAll(&w, &evs);
    try w.syncPopups(&.{});
    try sendWait(f, &w, &expose(w.window, 0, 0, 1, 1));
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    // Another client destroys it, an enter into the window in the same read.
    try openPopups(f, &w, &.{menuAsk(3, 10, 20)});
    const x3 = popupXids(f, &xb)[3];
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, x3, 1, 1, 3));
    _ = takeAll(&w, &evs);
    const destroyed = structureEvent(17, x3);
    const enter_ = xinput.testCrossing(&b2, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 3);
    var both: [256]u8 = undefined;
    @memcpy(both[0..32], &destroyed);
    @memcpy(both[32..][0..enter_.len], enter_);
    try sendWait(f, &w, both[0 .. 32 + enter_.len]);
    got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(Event.Point{ .x = 5, .y = 6 }, got[0].pointer_motion);
}

test "#936 review: a popup the app destroys under the pointer, as the server answers it (UnmapNotify, the Leave from it, an Enter into the window, DestroyNotify): one motion; over another client's window, one leave; XI2's and the core's" {
    for ([_]bool{ true, false }) |xi| {
        for ([_]bool{ true, false }) |into_window| {
            var o = with_compositor;
            o.xi = xi;
            const f = try Fake.start(o);
            defer f.stop();
            var w = try popupWindow(f);
            defer w.close();
            var evs: [8]Event = undefined;
            try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
            var xb: [4]u32 = undefined;
            const menu = popupXids(f, &xb)[0];
            if (xi) {
                var b1: [128]u8 = undefined;
                try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, menu, 1, 1, 3));
            } else {
                var e = ev(7, &.{.{ 12, menu }});
                e[1] = 3;
                e[31] = 1;
                try sendWait(f, &w, &e);
            }
            _ = takeAll(&w, &evs);
            f.pointerIn(menu, if (into_window) w.window else 0);
            try w.syncPopups(&.{});
            try f.waitSeq(w.conn.sent);
            for (0..4) |_| _ = try w.wait(20);
            const got = takeAll(&w, &evs);
            try testing.expectEqual(1, got.len);
            if (into_window) {
                try testing.expectEqual(Event.Point{ .x = 5, .y = 6 }, got[0].pointer_motion);
            } else try testing.expectEqual(Event.pointer_leave, got[0]);
        }
    }
}

test "#936 review: a refused grab asked again by an XI2 press is asked at that press's time" {
    var o = with_compositor;
    o.grab_refusals = 1;
    const f = try Fake.start(o);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    try testing.expectEqual(Grab.refused, w.grab_keyboard);
    var b1: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b1, test_server.xi_major, xinput.ev.enter, w.window, 1, 1, 3));
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .time = 50 });
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(2, f.count(31, null));
    try testing.expectEqual(50, f.nth(31, null, -1).?.card32(8));
}

test "#936 review: the pointer's first grab, asked once the devices answer, isn't a retry: both grabs asked three times an opening" {
    var o = with_compositor;
    o.grab_refusals = 100;
    const f = try Fake.start(o);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    w.pointer_device = null;
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    var h: [32]u8 = @splat(0);
    h[0] = wire.generic_event;
    h[1] = test_server.xi_major;
    std.mem.writeInt(u16, h[8..10], xinput.ev.hierarchy, .little);
    try sendWait(f, &w, &h);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(test_server.xi_major, xinput.op.grab_device));
    for (0..4) |k| {
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, @intCast(10 + k)));
        try f.waitSeq(w.conn.sent);
        try settle(&w);
    }
    try testing.expectEqual(3, f.count(31, null));
    try testing.expectEqual(3, f.count(test_server.xi_major, xinput.op.grab_device));
}

test "#936 review: XFIXES refusing its version, or before 1.0: none (the compositing manager read once), nothing selected" {
    for ([_]struct { bool, u32 }{ .{ true, 5 }, .{ false, 0 } }) |c| {
        var o = with_xfixes;
        o.xfixes_refused = c[0];
        o.xfixes_version = c[1];
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(null, w.xfixes);
        try testing.expect(w.composited);
        try testing.expectEqual(1, f.count(test_server.xfixes_major, 0));
        try testing.expectEqual(0, f.count(test_server.xfixes_major, 2));
    }
}

test "#936 review: a second window's menu when the compositing manager quits: its popup destroyed, its grabs let go; one starting again: its own again" {
    const f = try Fake.start(with_xfixes);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try o.present(try o.frame(), null);
    try sendWait(f, &w, &mapNotify(o.window));
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try openPopups(f, o, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    try settle(o);
    try testing.expectEqual(o, w.grabber.?);
    try testing.expectEqual(Grab.held, o.grab_pointer);
    var xb: [4]u32 = undefined;
    const menu = popupXids(f, &xb)[0];
    f.setCompositor(false);
    f.xfixesNotify(2, 0, false, 0);
    _ = try w.wait(1000);
    try testing.expect(!o.canPopup());
    try o.syncPopups(&.{menuAsk(1, 10, 20)});
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, o.popups_len);
    try testing.expectEqual(1, countOn(f, 4, null, menu));
    try testing.expectEqual(1, f.count(32, null));
    try testing.expectEqual(1, f.count(test_server.xi_major, xinput.op.ungrab_device));
    try testing.expectEqual(null, w.grabber);
    f.setCompositor(true);
    f.xfixesNotify(0, 0x778, false, 0);
    _ = try w.wait(1000);
    try testing.expect(o.canPopup());
    try openPopups(f, o, &.{menuAsk(1, 10, 20)});
    try testing.expectEqual(2, popupXids(f, &xb).len);
}

test "#936 review: a popup's opening with WM_CLASS waits whole for room in the out buffer: nothing sent, a sync owed, never Stalled" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    try w.setAppId("org.example.Hello");
    const asks = [_]WindowFrame.Popup{menuAsk(1, 10, 20)};
    const changes = w.popup_changes;
    try w.syncPopups(&asks);
    for (0..200) |_| {
        if (w.popup_changes != changes) break;
        _ = try w.wait(5);
    }
    try f.waitSeq(w.conn.sent);
    const limit = w.conn.out_limit;
    // Room for an opening without the class, not with it.
    w.conn.out_limit = w.conn.queued() + open_bytes + 24 + 16;
    try w.syncPopups(&asks);
    w.conn.out_limit = limit;
    try testing.expectEqual(0, w.popups_len);
    try testing.expect(w.sync_owed);
    try w.syncPopups(&asks);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, w.popups_len);
    var xb: [4]u32 = undefined;
    try testing.expect(propertyOn(f, popupXids(f, &xb)[0], p.wm_class) != null);
}

// #939: a scale per monitor.

/// A 1x monitor (1920 × 1080 in 508 × 286 mm) at 0, 0 and a 2x one
/// (3840 × 2160 in 508 × 285 mm) right of it.
const two_monitors: test_server.Options = .{
    .shm = false,
    .crtcs = &.{ 0x41, 0x42 },
    .modes = &.{ .{ 0x50, 148_500_000, 2200, 1125, 0 }, .{ 0x52, 594_000_000, 4400, 2250, 0 } },
    .mode_sizes = &.{ .{ 1920, 1080 }, .{ 3840, 2160 } },
    .crtc_modes = &.{ 0x50, 0x52 },
    .crtc_rects = &.{ .{ 0, 0, 1920, 1080 }, .{ 1920, 0, 3840, 2160 } },
    .output_mm = &.{ .{ 508, 286 }, .{ 508, 285 } },
};

/// A window on `f`, its first frame shown and the server's MapNotify
/// heard; its questions answered.
fn mappedOn(f: *Fake) !Window {
    var w = try openOn(f);
    errdefer w.close();
    f.flusher = w.conn;
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &mapNotify(w.window));
    try settle(&w);
    return w;
}

/// RandR's RRNotify (the server's): the monitors changed.
fn rrNotify() [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = test_server.randr_first_event + 1;
    return b;
}

/// Waits for both windows' questions.
fn settleBoth(w: *Window, o: *Window) !void {
    for (0..200) |_| {
        if (w.pending_len == 0 and o.pending_len == 0) return;
        _ = try w.wait(10);
    }
    return error.Timeout;
}

/// The size the last ConfigureWindow asked (its first two values).
fn lastConfigure(f: *Fake) [2]u32 {
    const cw = f.nth(12, null, -1).?;
    return .{ cw.card32(12), cw.card32(16) };
}

test "#939: moved onto a 2x monitor without Xft.dpi: its place asked once, scale 2, the logical size kept (hints first, then one ConfigureWindow at twice the pixels); back: 1" {
    const f = try Fake.start(two_monitors);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try testing.expectEqual(120, w.scale120);
    try w.setLimits(.{ .min_width = 100, .min_height = 100 });
    while (w.nextEvent()) |_| {}
    try f.waitSeq(w.conn.sent);
    const asked = f.count(40, null);
    const configures = f.count(12, null);
    // The window manager's synthetic configure: the place asked, its
    // size not taken.
    f.setOrigin(2000, 100);
    try sendWait(f, &w, &configureAt(w.window, 2000, 100, 777, 555, true));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(asked + 1, f.count(40, null));
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual(configures + 1, f.count(12, null));
    try testing.expectEqual([2]u32{ 1600, 1200 }, lastConfigure(f));
    try testing.expect(findProperty(f, p.wm_normal_hints).?.seq < f.nth(12, null, -1).?.seq);
    var pb: [test_server.Request.kept]u8 = undefined;
    var hw: [18]u32 = undefined;
    const hints = words(propertyData(f, p.wm_normal_hints, &pb), &hw);
    try testing.expectEqual([2]u32{ 200, 200 }, [2]u32{ hints[5], hints[6] });
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
    try testing.expectEqual(Event{ .resize = .{ .width = 800, .height = 600, .scale = 2 } }, w.nextEvent().?);
    // The window manager grants it: the size come back to stays.
    try sendWait(f, &w, &configureAt(w.window, 2000, 100, 1600, 1200, false));
    try settle(&w);
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
    try testing.expectEqual(configures + 1, f.count(12, null));
    // Back on the 1x monitor.
    f.setOrigin(100, 50);
    try sendWait(f, &w, &configureAt(w.window, 100, 50, 1600, 1200, true));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(120, w.scale120);
    try testing.expectEqual([2]u32{ 800, 600 }, lastConfigure(f));
}

test "#939: a window across two monitors takes one's scale only when it holds more than half of it at that scale: none, it stays; no flapping" {
    {
        // 2x left, 1x right; 55% of the window on the 2x one at 1x, so
        // a quarter of it at 2x, and 45% on the 1x one: it stays.
        var o = two_monitors;
        o.crtc_rects = &.{ .{ 3840, 0, 1920, 1080 }, .{ 0, 0, 3840, 2160 } };
        o.origin = .{ 3400, 100 };
        o.pointer = .{ 4000, 100 }; // on the 1x one before it maps
        const f = try Fake.start(o);
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        try testing.expectEqual(120, w.scale120);
        const configures = f.count(12, null);
        for (0..10) |_| try sendWait(f, &w, &configureAt(w.window, 3400, 100, 800, 600, true));
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(120, w.scale120);
        try testing.expectEqual(configures, f.count(12, null));
    }
    {
        // 1x left, 2x right; at 2x three quarters of it on the 2x one:
        // it switches once and stays.
        var o = two_monitors;
        o.origin = .{ 1560, 100 };
        const f = try Fake.start(o);
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(240, w.scale120);
        const configures = f.count(12, null);
        for (0..10) |_| try sendWait(f, &w, &configureAt(w.window, 1560, 100, 1600, 1200, false));
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(240, w.scale120);
        try testing.expectEqual(configures, f.count(12, null));
    }
}

test "#939: a monitor unplugged: a window now on the one left takes its scale; one on none keeps its own" {
    const f = try Fake.start(two_monitors);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try testing.expectEqual(120, w.scale120);
    const pointers = f.count(38, null);
    // The 1x one gone, the 2x one moved to 0, 0, under the window.
    f.acquire();
    f.opts.crtcs = &.{0x42};
    f.opts.crtc_modes = &.{0x52};
    f.opts.crtc_rects = &.{.{ 0, 0, 3840, 2160 }};
    f.opts.output_mm = &.{.{ 508, 285 }};
    f.release();
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
    // Only one far away left: the window on none keeps 2.
    f.acquire();
    f.opts.crtcs = &.{0x41};
    f.opts.crtc_modes = &.{0x50};
    f.opts.crtc_rects = &.{.{ 5000, 0, 1920, 1080 }};
    f.opts.output_mm = &.{.{ 508, 286 }};
    f.release();
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual(pointers, f.count(38, null)); // mapped: never asked
}

test "#939: Xft.dpi set is every monitor's scale; removed, each window its monitor's, its pixels kept" {
    var o = two_monitors;
    o.resources = "Xft.dpi: 144\n";
    const f = try Fake.start(o);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try testing.expectEqual(180, w.scale120);
    f.setOrigin(2000, 100);
    try sendWait(f, &w, &configureAt(w.window, 2000, 100, 1200, 900, false));
    try settle(&w);
    try testing.expectEqual(180, w.scale120);
    try f.waitSeq(w.conn.sent);
    const configures = f.count(12, null);
    // xrdb -remove: the 2x monitor's scale, the pixels as they are.
    f.setProperty(w.root, p.resource_manager, 0, 0, "", false);
    try sendWait(f, &w, &test_server.propertyNotify(w.root, p.resource_manager, true));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual([2]i32{ 1200, 900 }, [2]i32{ w.width, w.height });
    try testing.expectEqual(configures, f.count(12, null));
    // Set again: it wins on every monitor.
    f.setProperty(w.root, p.resource_manager, p.string, 8, "Xft.dpi: 96\n", true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expectEqual(120, w.scale120);
}

test "#939: maximized and moved onto a 2x monitor: scale 2, its pixels kept, no ConfigureWindow" {
    var o = two_monitors;
    o.wm = true;
    o.supported = all_supported;
    const f = try Fake.start(o);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    f.setProperty(w.window, f.atom("_NET_WM_STATE"), p.atom, 32, &atomList(2, .{ f.atom("_NET_WM_STATE_MAXIMIZED_VERT"), f.atom("_NET_WM_STATE_MAXIMIZED_HORZ") }), true);
    _ = try w.wait(1000);
    try settle(&w);
    try testing.expect(w.state.maximized);
    try sendWait(f, &w, &configure(w.window, 1900, 1000));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    const configures = f.count(12, null);
    f.setOrigin(2000, 0);
    try sendWait(f, &w, &configureAt(w.window, 2000, 0, 1900, 1000, true));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual([2]i32{ 1900, 1000 }, [2]i32{ w.width, w.height });
    try testing.expectEqual(configures, f.count(12, null));
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
}

test "#939: hostile or missing sizes and answers: 1x, nothing waited for, frames still drawn" {
    var zero = two_monitors;
    zero.output_mm = &.{ .{ 0, 0 }, .{ 0, 285 } };
    var aspect = two_monitors;
    aspect.output_mm = &.{ .{ 160, 90 }, .{ 160, 90 } };
    var dense = two_monitors;
    dense.output_mm = &.{ .{ 10, 6 }, .{ 10, 6 } };
    var refused = two_monitors;
    refused.output_fails = true;
    var silent = two_monitors;
    silent.output_unanswered = true;
    var nowhere = two_monitors;
    nowhere.origin_reply = .silent;
    var no_randr = two_monitors;
    no_randr.randr = false;
    for ([_]test_server.Options{ zero, aspect, dense, refused, silent, nowhere, no_randr }) |opts| {
        var o = opts;
        o.origin = .{ 2000, 100 };
        o.pointer = .{ 2000, 100 };
        const f = try Fake.start(o);
        defer f.stop();
        const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
        var w = try open(testing.allocator, c, "Hello");
        defer w.close();
        f.flusher = w.conn;
        try w.present(try w.frame(), null);
        f.send(&mapNotify(w.window));
        for (0..20) |_| _ = try w.wait(5);
        try testing.expectEqual(120, w.scale120);
        if (o.output_unanswered) {
            // A change while an output's size is on its way waits for it.
            try sendWait(f, &w, &rrNotify());
            try f.waitSeq(w.conn.sent);
            try testing.expectEqual(1, f.count(test_server.randr_major, randr.op.get_screen_resources_current));
        }
        w.next_frame_ms = 0;
        try testing.expect(w.canDraw());
        try w.present(try w.frame(), null);
    }
}

test "#939: two windows on two monitors, each its own scale; the second, not mapped yet, the pointer's monitor's" {
    var opts = two_monitors;
    opts.pointer = .{ 2500, 300 };
    const f = try Fake.start(opts);
    defer f.stop();
    var w = try mappedOn(f);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(120, w.scale120); // on the 1x one, mapped
    const o = try w.openWindow("Two", 300, 200);
    var origins: [2][3]i32 = .{ .{ @intCast(w.window), 100, 50 }, .{ @intCast(o.window), 2000, 100 } };
    f.acquire();
    f.opts.window_origins = &origins;
    f.release();
    try settleBoth(&w, o);
    try testing.expectEqual(240, o.scale120); // before it maps
    try testing.expectEqual([2]i32{ 600, 400 }, [2]i32{ o.width, o.height });
    try o.present(try o.frame(), null);
    try sendWait(f, &w, &mapNotify(o.window));
    try settleBoth(&w, o);
    try f.waitSeq(w.conn.sent);
    try settleBoth(&w, o);
    try testing.expectEqual(120, w.scale120);
    try testing.expectEqual(240, o.scale120);
    try testing.expectEqual([2]i32{ 300, 200 }, [2]i32{ o.restore_width, o.restore_height });
    o.close();
    w.close();
    f.flusher = null;
}

test "#939: the pointer's answer landing after the window mapped changes nothing" {
    var opts = two_monitors;
    opts.pointer = .{ 2500, 300 };
    const f = try Fake.start(opts);
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setSize(800, 600);
    w.scale120 = 120; // as if the pointer hadn't been asked yet
    try w.ask(.pointer);
    try w.present(try w.frame(), null);
    try settle(&w);
    try testing.expectEqual(120, w.scale120);
}

test "#939: before mapping, the pointer on a 2x monitor: the window maps at twice its logical size (hints), no ConfigureWindow after it maps there" {
    var opts = two_monitors;
    opts.pointer = .{ 2500, 300 };
    opts.origin = .{ 2000, 100 };
    const f = try Fake.start(opts);
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(1, f.count(38, null)); // QueryPointer
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual([2]i32{ 1600, 1200 }, [2]i32{ w.width, w.height });
    var pb: [test_server.Request.kept]u8 = undefined;
    var hw: [18]u32 = undefined;
    const hints = words(propertyData(f, p.wm_normal_hints, &pb), &hw);
    try testing.expectEqual([2]u32{ 1600, 1200 }, [2]u32{ hints[3], hints[4] });
    try testing.expectEqual([2]i32{ 800, 600 }, [2]i32{ w.restore_width, w.restore_height });
    const configures = f.count(12, null);
    try w.present(try w.frame(), null);
    try sendWait(f, &w, &mapNotify(w.window));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual(configures, f.count(12, null));
}

test "#939: a move and RandR's notify in one read: one place asked, one sweep, one rescale" {
    const f = try Fake.start(two_monitors);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try f.waitSeq(w.conn.sent);
    const asked = f.count(40, null);
    const sweeps = f.count(test_server.randr_major, randr.op.get_screen_resources_current);
    const configures = f.count(12, null);
    f.setOrigin(2000, 100);
    try sendWait(f, &w, &(configureAt(w.window, 2000, 100, 800, 600, true) ++ rrNotify()));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual(asked + 1, f.count(40, null));
    try testing.expectEqual(sweeps + 1, f.count(test_server.randr_major, randr.op.get_screen_resources_current));
    try testing.expectEqual(configures + 1, f.count(12, null));
}

test "#939: no room in the out buffer for the place, or for the rescale its answer asks: owed, asked at the next turn; never Stalled" {
    const f = try Fake.start(two_monitors);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try f.waitSeq(w.conn.sent);
    const asked = f.count(40, null);
    f.setOrigin(2000, 100);
    const limit = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued();
    try sendWait(f, &w, &configureAt(w.window, 2000, 100, 800, 600, true));
    w.conn.out_limit = limit;
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(asked, f.count(40, null));
    _ = try w.wait(10);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(asked + 1, f.count(40, null));
    try testing.expectEqual(240, w.scale120);
    // The answer lands with no room for the hints: owed, never Stalled.
    f.setOrigin(100, 50);
    // Room for the place's question (`askPlace`'s 32 bytes) and never
    // for the hints, whenever the answer lands.
    w.conn.out_limit = w.conn.queued() + 32;
    try sendWait(f, &w, &configureAt(w.window, 100, 50, 1600, 1200, true));
    for (0..20) |_| _ = try w.wait(5);
    try testing.expectEqual(240, w.scale120);
    // Owed, or asked again from the owed turn: never dropped.
    try testing.expect(w.place_owed or w.asking(.place));
    w.conn.out_limit = limit;
    _ = try w.wait(10);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(120, w.scale120);
}

test "#939: out of memory anywhere opening with two monitors' sizes and the pointer on the 2x one leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var o = two_monitors;
            o.pointer = .{ 2500, 300 };
            const f = try Fake.start(o);
            defer f.stop();
            const c = try Connection.open(gpa, f.takeClient(), null, 0, 1000);
            var w = try open(gpa, c, "t");
            defer w.close();
            _ = try w.frame();
        }
    }.run, .{});
}

test "#939 review: RESOURCE_MANAGER changed without Xft.dpi: a window whose place isn't known, or that no monitor holds, keeps its scale" {
    {
        // Not mapped, at the pointer's 2x monitor's scale.
        var o = two_monitors;
        o.pointer = .{ 2500, 300 };
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer {
            f.flusher = null;
            w.close();
        }
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try settle(&w);
        try testing.expectEqual(240, w.scale120);
        f.setProperty(w.root, p.resource_manager, p.string, 8, "Xcursor.size: 24\n", true);
        _ = try w.wait(1000);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(240, w.scale120);
        try testing.expectEqual([2]i32{ 1600, 1200 }, [2]i32{ w.width, w.height });
    }
    {
        // 2x left, 1x right; mapped across them, held by neither at its
        // scale there: it keeps the 2x it mapped at.
        var o = two_monitors;
        o.crtc_rects = &.{ .{ 3840, 0, 1920, 1080 }, .{ 0, 0, 3840, 2160 } };
        o.pointer = .{ 1000, 100 };
        o.origin = .{ 3400, 100 };
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer {
            f.flusher = null;
            w.close();
        }
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try settle(&w);
        try testing.expectEqual(240, w.scale120);
        try w.present(try w.frame(), null);
        try sendWait(f, &w, &mapNotify(w.window));
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(240, w.scale120);
        f.setProperty(w.root, p.resource_manager, p.string, 8, "Xcursor.size: 24\n", true);
        _ = try w.wait(1000);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(240, w.scale120);
    }
}

test "#939 review: no place asked on a ConfigureNotify while it can't change the scale (Xft.dpi set, every monitor at the window's); a monitor at another asks it" {
    {
        var o = two_monitors;
        o.resources = "Xft.dpi: 144\n";
        const f = try Fake.start(o);
        defer f.stop();
        var w = try mappedOn(f);
        defer {
            f.flusher = null;
            w.close();
        }
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        const asked = f.count(40, null);
        for (0..10) |_| try sendWait(f, &w, &configureAt(w.window, 2000, 100, 1200, 900, true));
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(asked, f.count(40, null));
        try testing.expectEqual(180, w.scale120);
    }
    {
        // Both monitors 96 dpi: nothing to ask; the second then 2x.
        var o = two_monitors;
        o.output_mm = &.{ .{ 508, 286 }, .{ 1016, 571 } };
        o.origin = .{ 2000, 100 };
        const f = try Fake.start(o);
        defer f.stop();
        var w = try mappedOn(f);
        defer {
            f.flusher = null;
            w.close();
        }
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        const asked = f.count(40, null);
        for (0..10) |_| try sendWait(f, &w, &configureAt(w.window, 2000, 100, 800, 600, true));
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(asked, f.count(40, null));
        try testing.expectEqual(120, w.scale120);
        f.acquire();
        f.opts.output_mm = &.{ .{ 508, 286 }, .{ 508, 285 } };
        f.release();
        try sendWait(f, &w, &rrNotify());
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(asked + 1, f.count(40, null));
        try testing.expectEqual(240, w.scale120);
    }
}

test "#939 review: a place known while it couldn't change the scale is forgotten: a monitor changing later asks it, not an old one" {
    var o = two_monitors;
    o.origin = .{ 2000, 100 };
    const f = try Fake.start(o);
    defer f.stop();
    var w = try mappedOn(f);
    defer {
        f.flusher = null;
        w.close();
    }
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
    // The 2x monitor now 1x: the window too; then moved onto the other.
    f.acquire();
    f.opts.output_mm = &.{ .{ 508, 286 }, .{ 1016, 571 } };
    f.release();
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(120, w.scale120);
    f.setOrigin(100, 50);
    try sendWait(f, &w, &configureAt(w.window, 100, 50, 800, 600, true));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    const configures = f.count(12, null);
    // 2x again: the window, on the 1x one, stays.
    f.acquire();
    f.opts.output_mm = &.{ .{ 508, 286 }, .{ 508, 285 } };
    f.release();
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(120, w.scale120);
    try testing.expectEqual(configures, f.count(12, null));
}

test "#939 review: no room in the out buffer for an output's size or the pointer a sweep asks: owed to the next turn, never Stalled" {
    {
        const f = try Fake.start(two_monitors);
        defer f.stop();
        var w = try mappedOn(f);
        defer {
            f.flusher = null;
            w.close();
        }
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        const outputs = f.count(test_server.randr_major, randr.op.get_output_info);
        // A sweep's first CRTC answered with no room for its output's
        // question.
        const limit = w.conn.out_limit;
        w.conn.out_limit = w.conn.queued();
        w.rr_at = 0;
        w.monitors_next_len = 0;
        var c: [40]u8 = undefined;
        try w.take(.crtc, randr.testCrtcWith(&c, 1, 0x50, .{ 0, 0, 1920, 1080 }, 0x141));
        // The monitors change meanwhile: asked again once this sweep ends.
        const sweeps = f.count(test_server.randr_major, randr.op.get_screen_resources_current);
        w.conn.out_limit = limit;
        try sendWait(f, &w, &rrNotify());
        _ = try w.wait(10);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(outputs + 4, f.count(test_server.randr_major, randr.op.get_output_info));
        try testing.expectEqual(sweeps + 1, f.count(test_server.randr_major, randr.op.get_screen_resources_current));
        try testing.expectEqualSlices(u32, &.{ 120, 240 }, w.monitor_scales[0..w.monitors_len]);
    }
    {
        var o = two_monitors;
        o.pointer = .{ 2500, 300 };
        const f = try Fake.start(o);
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer {
            f.flusher = null;
            w.close();
        }
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try settle(&w);
        try testing.expectEqual(240, w.scale120);
        const pointers = f.count(38, null);
        // A sweep's end with no room for the pointer's question.
        const limit = w.conn.out_limit;
        w.conn.out_limit = w.conn.queued();
        w.rr_at = w.rr.crtcs_len - 1;
        try w.nextCrtc();
        w.conn.out_limit = limit;
        // Another sweep ends before the next turn: still one question.
        w.rr_at = w.rr.crtcs_len - 1;
        try w.nextCrtc();
        _ = try w.wait(10);
        try settle(&w);
        try f.waitSeq(w.conn.sent);
        try settle(&w);
        try testing.expectEqual(pointers + 1, f.count(38, null));
    }
}

test "#939 review: the pointer's answer with no room for the rescale it asks: the pointer asked again at a later turn" {
    const f = try Fake.start(two_monitors);
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer {
        f.flusher = null;
        w.close();
    }
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try settle(&w);
    try testing.expectEqual(120, w.scale120); // the pointer on the 1x one
    f.acquire();
    f.opts.pointer = .{ 2500, 300 };
    f.release();
    const limit = w.conn.out_limit;
    w.conn.out_limit = w.conn.queued() + 16;
    try w.ask(.pointer);
    for (0..10) |_| _ = try w.wait(5);
    try testing.expectEqual(120, w.scale120);
    w.conn.out_limit = limit;
    for (0..10) |_| _ = try w.wait(5);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
}

test "#939 review: no room for the hints as Xft.dpi goes, or as its place's answer lands: each owed, the pixels kept once there's room; never Stalled" {
    var o = two_monitors;
    o.resources = "Xft.dpi: 144\n";
    o.origin = .{ 2000, 100 };
    const f = try Fake.start(o);
    defer f.stop();
    var w = try mappedOn(f);
    defer {
        f.flusher = null;
        w.close();
    }
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(180, w.scale120);
    const size: [2]i32 = .{ w.width, w.height };
    const limit = w.conn.out_limit;
    // RESOURCE_MANAGER's answer with no room for the hints: read again.
    f.setProperty(w.root, p.resource_manager, 0, 0, "", false);
    f.pause(true);
    try sendWait(f, &w, &test_server.propertyNotify(w.root, p.resource_manager, true));
    w.conn.out_limit = w.conn.queued() + 40;
    f.pause(false);
    for (0..20) |_| _ = try w.wait(5);
    try testing.expectEqual(180, w.scale120);
    w.conn.out_limit = limit;
    for (0..10) |_| _ = try w.wait(5);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(240, w.scale120);
    try testing.expectEqual(size, [2]i32{ w.width, w.height });
    // The place asked as it went answered with no room: asked again.
    w.place_for_setting = true;
    f.setOrigin(100, 50);
    var reply: [32]u8 = @splat(0);
    reply[0] = 1;
    reply[1] = 1;
    std.mem.writeInt(i16, reply[12..14], 100, .little);
    std.mem.writeInt(i16, reply[14..16], 50, .little);
    w.conn.out_limit = w.conn.queued() + 40;
    try w.take(.place, &reply);
    try testing.expect(w.place_owed and w.place_for_setting);
    try testing.expectEqual(240, w.scale120);
    w.conn.out_limit = limit;
    for (0..10) |_| _ = try w.wait(5);
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(120, w.scale120);
    try testing.expectEqual(size, [2]i32{ w.width, w.height });
    try testing.expect(!w.place_for_setting);
}

test "#939 review: a CRTC enlarged by xrandr --scale: its mode's pixels say the density, not the CRTC's size" {
    var o = two_monitors;
    o.crtc_modes = &.{ 0x50, 0x50 }; // the second a 1920 × 1080 mode shown at 3840 × 2160
    o.origin = .{ 2000, 100 };
    const f = try Fake.start(o);
    defer f.stop();
    var w = try mappedOn(f);
    defer {
        f.flusher = null;
        w.close();
    }
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqualSlices(u32, &.{ 120, 120 }, w.monitor_scales[0..w.monitors_len]);
    try testing.expectEqual(120, w.scale120);
}

// #931: startup notification.

/// The startup-info messages sent (#931), each put back together from
/// its pieces up to its NUL, '|' between them; each a format-8
/// ClientMessage to `root` with PropertyChangeMask about `window`, a
/// _NET_STARTUP_INFO_BEGIN then _NET_STARTUP_INFO pieces (test-only).
fn startupSent(f: *Fake, window: u32, root: u32, buf: []u8) ![]const u8 {
    const begin_atom = f.atom("_NET_STARTUP_INFO_BEGIN");
    const info_atom = f.atom("_NET_STARTUP_INFO");
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    var ended = true;
    for (f.requests(&reqs)) |r| {
        if (r.opcode != 25 or r.bytes[12] != 33) continue;
        const t = r.card32(20);
        const begin = t == begin_atom;
        if (!begin and t != info_atom) continue;
        try testing.expectEqual(8, r.bytes[13]);
        try testing.expectEqual(root, r.card32(4));
        try testing.expectEqual(1 << 22, r.card32(8));
        try testing.expectEqual(window, r.card32(16));
        if (begin) {
            try testing.expect(ended);
            if (n > 0) {
                buf[n] = '|';
                n += 1;
            }
            ended = false;
        } else try testing.expect(!ended);
        for (r.bytes[24..44]) |c| {
            if (c == 0) {
                ended = true;
                break;
            }
            buf[n] = c;
            n += 1;
        }
    }
    try testing.expect(ended);
    return buf[0..n];
}

/// How many ChangeProperty of `atom` on `window` came (test-only).
fn propertyCount(f: *Fake, window: u32, atom: u32) usize {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| n += @intFromBool(r.opcode == 18 and r.card32(4) == window and r.card32(8) == atom);
    return n;
}

/// The last CARD32 `atom` was set to on `window`, null when it wasn't
/// (test-only).
fn card32Property(f: *Fake, window: u32, atom: u32) ?u32 {
    const r = propertyOn(f, window, atom) orelse return null;
    return r.card32(24);
}

test "x11: startup notification: _NET_STARTUP_ID and _NET_WM_USER_TIME before the window maps, the remove message once it does, once" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try w.startupFrom("launcher-1_TIME42");
    _ = try w.wait(0); // not mapped yet: nothing
    try f.waitSeq(w.conn.sent);
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings("", try startupSent(f, w.window, w.root, &buf));
    const id = propertyOn(f, w.window, f.atom("_NET_STARTUP_ID")).?;
    try testing.expectEqual(f.atom("UTF8_STRING"), id.card32(12));
    try testing.expectEqual(8, id.bytes[16]);
    try testing.expectEqualStrings("launcher-1_TIME42", id.bytes[24..][0..id.card32(20)]);
    const ut = propertyOn(f, w.window, f.atom("_NET_WM_USER_TIME")).?;
    try testing.expectEqual(p.cardinal, ut.card32(12));
    try testing.expectEqual(32, ut.bytes[16]);
    try testing.expectEqual(42, ut.card32(24));
    try w.present(try w.frame(), null);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqualStrings("remove: ID=launcher-1_TIME42", try startupSent(f, w.window, w.root, &buf));
    const map = f.nth(8, null, 0).?.seq;
    try testing.expect(id.seq < map and ut.seq < map);
    try testing.expect(map < f.nth(25, null, -1).?.seq);
    try w.present(try w.frame(), null);
    _ = try w.wait(0);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqualStrings("remove: ID=launcher-1_TIME42", try startupSent(f, w.window, w.root, &buf));
}

test "x11: startup notification: no id, an empty or hostile one: no property, no time, no message; a time of 0 none; without a window manager no time" {
    var long: [ewmh.max_startup_id + 1]u8 = @splat('a');
    for ([_]?[]const u8{ null, "", "a b", "\x01x_TIME5", "caf\xc3\xa9_TIME5", &long }) |id| {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        f.flusher = w.conn;
        defer f.flusher = null;
        try w.startupFrom(id);
        try w.present(try w.frame(), null);
        try f.waitSeq(w.conn.sent);
        var buf: [1024]u8 = undefined;
        try testing.expectEqualStrings("", try startupSent(f, w.window, w.root, &buf));
        try testing.expectEqual(null, propertyOn(f, w.window, f.atom("_NET_STARTUP_ID")));
        try testing.expectEqual(null, propertyOn(f, w.window, f.atom("_NET_WM_USER_TIME")));
    }
    for ([_]struct { bool, []const u8 }{ .{ true, "x_TIME0" }, .{ false, "x_TIME9" } }) |c| {
        const f = try Fake.start(.{ .shm = false, .wm = c[0], .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        f.flusher = w.conn;
        defer f.flusher = null;
        try w.startupFrom(c[1]);
        try w.present(try w.frame(), null);
        try f.waitSeq(w.conn.sent);
        var buf: [1024]u8 = undefined;
        var want: [64]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "remove: ID={s}", .{c[1]}), try startupSent(f, w.window, w.root, &buf));
        try testing.expect(propertyOn(f, w.window, f.atom("_NET_STARTUP_ID")) != null);
        try testing.expectEqual(null, propertyOn(f, w.window, f.atom("_NET_WM_USER_TIME")));
    }
}

test "#1040: x11: a launch token is a startup id at the latest input's time, announced with new:" {
    var buf: [1024]u8 = undefined;
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    defer f.flusher = null;
    try w.setAppId("org.zui.Test");
    w.input_time = 1234;
    try testing.expect(try w.launchToken(9));
    const a = w.takeLaunchToken().?;
    try testing.expectEqual(9, a.request);
    try testing.expectEqual(.startup_id, a.token.?.kind);
    var want: [128]u8 = undefined;
    const id = try std.fmt.bufPrint(&want, "org.zui.Test-{d}-1_TIME1234", .{linux.getpid()});
    try testing.expectEqualStrings(id, a.token.?.text());
    try testing.expectEqual(null, w.takeLaunchToken());
    try f.waitSeq(w.conn.sent);
    var msg: [256]u8 = undefined;
    const sent = try std.fmt.bufPrint(&msg, "new: ID=\"{s}\" NAME=\"org.zui.Test\" SCREEN=0", .{id});
    try testing.expectEqualStrings(sent, try startupSent(f, w.window, w.root, &buf));
}

test "#1040 review: x11: a startup id past what a token holds is answered none and not announced" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    defer f.flusher = null;
    // An app id making the id 256 bytes: "<id>-<pid>-1_TIME1234".
    const pid_len = std.fmt.count("{d}", .{linux.getpid()});
    var idb: [255]u8 = @splat('b');
    @memcpy(idb[0..4], "org.");
    try w.setAppId(idb[0 .. 256 - 1 - pid_len - 11]);
    w.input_time = 1234;
    try testing.expect(try w.launchToken(3));
    const a = w.takeLaunchToken().?;
    try testing.expectEqual(3, a.request);
    try testing.expectEqual(null, a.token);
    try f.waitSeq(w.conn.sent);
    var out: [4]Sent = undefined;
    try testing.expectEqual(0, sentOfType(f, f.atom("_NET_STARTUP_INFO_BEGIN"), &out).len);
}

test "#1040 review: x11: under Ui.run, a token asked with no input after it is heard without waiting for an X event" {
    const Ui = @import("../../core/Ui.zig");
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    try w.setAppId("org.zui.Test");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.reduced_motion = true;
    _ = try ui.sources.addTimer(3000, false); // only so a lost answer can't hang the test
    const App = struct {
        asked: ?u32 = null,
        heard: bool = false,
        timed_out: bool = false,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            if (app.asked == null) app.asked = fr.launchToken();
            for (fr.launch_tokens) |t| if (t.request == app.asked) {
                app.heard = true;
            };
            if (fr.timers.len > 0) app.timed_out = true;
            if (app.heard or app.timed_out) fr.closeWindow();
        }
    };
    var app: App = .{};
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.heard);
    try testing.expect(!app.timed_out);
}

test "x11: activate with another launch's startup id: _NET_ACTIVE_WINDOW at its time and its remove; before mapping the remove at once; without a window manager the remove alone; an empty token neither" {
    var buf: [1024]u8 = undefined;
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        defer f.flusher = null;
        try w.activate("second_TIME77");
        try w.activate("");
        // Hostile: past the longest, a space.
        const long: [ewmh.max_startup_id + 1]u8 = @splat('a');
        try w.activate(&long);
        try w.activate("a b_TIME3");
        try f.waitSeq(w.conn.sent);
        var out: [4]Sent = undefined;
        const got = sentOfType(f, f.atom("_NET_ACTIVE_WINDOW"), &out);
        try testing.expectEqual(4, got.len);
        try testing.expectEqual(77, got[0].data[1]);
        try testing.expectEqualStrings("remove: ID=second_TIME77", try startupSent(f, w.window, w.root, &buf));
    }
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        f.flusher = w.conn;
        defer f.flusher = null;
        try w.activate("pre_TIME5");
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(0, f.count(8, null));
        try testing.expectEqualStrings("remove: ID=pre_TIME5", try startupSent(f, w.window, w.root, &buf));
        try w.present(try w.frame(), null);
        try f.waitSeq(w.conn.sent);
        var out: [4]Sent = undefined;
        try testing.expectEqual(5, sentOfType(f, f.atom("_NET_ACTIVE_WINDOW"), &out)[0].data[1]);
        try testing.expectEqualStrings("remove: ID=pre_TIME5", try startupSent(f, w.window, w.root, &buf));
    }
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        defer f.flusher = null;
        try w.activate("x_TIME5");
        try w.activate("");
        try f.waitSeq(w.conn.sent);
        var out: [4]Sent = undefined;
        try testing.expectEqual(0, sentOfType(f, f.atom("_NET_ACTIVE_WINDOW"), &out).len);
        try testing.expectEqualStrings("remove: ID=x_TIME5", try startupSent(f, w.window, w.root, &buf));
    }
}

test "x11: #931: another launch with both an xdg token and a startup id: the startup id's time and remove; with a token alone the latest input's time, no remove" {
    var buf: [1024]u8 = undefined;
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    defer f.flusher = null;
    try w.activateLaunch("xdg-tok", "second_TIME77");
    try w.activateLaunch("xdg-tok", "");
    try w.activateLaunch("", "");
    try f.waitSeq(w.conn.sent);
    var out: [4]Sent = undefined;
    const got = sentOfType(f, f.atom("_NET_ACTIVE_WINDOW"), &out);
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(77, got[0].data[1]);
    try testing.expectEqual(w.input_time, got[1].data[1]);
    try testing.expectEqualStrings("remove: ID=second_TIME77", try startupSent(f, w.window, w.root, &buf));
}

test "x11: #931: the launch's remove goes as any window first maps, or as the first is retired unmapped, once" {
    var buf: [1024]u8 = undefined;
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        defer f.flusher = null;
        try w.startupFrom("launcher-1_TIME42");
        const o = try w.openWindow("Two", 30, 20);
        defer o.close();
        try o.present(try o.frame(), null);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqualStrings("remove: ID=launcher-1_TIME42", try startupSent(f, w.window, w.root, &buf));
        try w.present(try w.frame(), null);
        _ = try w.wait(0);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqualStrings("remove: ID=launcher-1_TIME42", try startupSent(f, w.window, w.root, &buf));
    }
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try openOn(f);
        f.flusher = w.conn;
        defer w.close();
        defer f.flusher = null;
        try w.startupFrom("launcher-1_TIME42");
        w.retire();
        _ = try w.wait(0);
        try f.waitSeq(w.conn.sent);
        try testing.expectEqualStrings("remove: ID=launcher-1_TIME42", try startupSent(f, w.window, w.root, &buf));
    }
}

test "x11: startup notification with no room: nothing of it sent, all of it on the next turn, never Stalled" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try w.startupFrom("launcher-1_TIME42");
    try f.waitSeq(w.conn.sent);
    var buf: [1024]u8 = undefined;
    const limit = w.conn.out_limit;
    const fr = try w.frame();
    // The map and one piece of two fit.
    w.conn.out_limit = w.conn.queued() + 8 + 44;
    try w.present(fr, null);
    try w.activate("second_TIME77");
    w.conn.out_limit = limit;
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, f.count(8, null));
    try testing.expectEqualStrings("", try startupSent(f, w.window, w.root, &buf));
    _ = try w.wait(0);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqualStrings("remove: ID=launcher-1_TIME42|remove: ID=second_TIME77", try startupSent(f, w.window, w.root, &buf));
    _ = try w.wait(0);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqualStrings("remove: ID=launcher-1_TIME42|remove: ID=second_TIME77", try startupSent(f, w.window, w.root, &buf));
}

test "x11: _NET_WM_USER_TIME follows key and button presses on the window that took them; another window maps at the latest; none without a window manager" {
    {
        const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        defer f.flusher = null;
        const ut = f.atom("_NET_WM_USER_TIME");
        try testing.expectEqual(null, card32Property(f, w.window, ut));
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 100));
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(100, card32Property(f, w.window, ut));
        try sendWait(f, &w, &keyEvent_(&w, false, tk.a, 0, 120));
        var b: [256]u8 = undefined;
        try sendWait(f, &w, xinput.testPointer(&b, test_server.xi_major, .{ .evtype = xinput.ev.button_press, .detail = 1, .window = w.window, .time = 150 }));
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(150, card32Property(f, w.window, ut));
        // One a press, none for the release.
        try testing.expectEqual(2, propertyCount(f, w.window, ut));
        const o = try w.openWindow("Two", 300, 200);
        defer o.close();
        try o.present(try o.frame(), null);
        try f.waitSeq(w.conn.sent);
        // Opened after input: mapped at its time.
        const at = propertyOn(f, o.window, ut).?;
        try testing.expectEqual(150, at.card32(24));
        try testing.expect(at.seq < f.nth(8, null, -1).?.seq);
        try sendWait(f, &w, xinput.testPointer(&b, test_server.xi_major, .{ .evtype = xinput.ev.button_press, .detail = 1, .window = o.window, .time = 200 }));
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(200, card32Property(f, o.window, ut));
        try testing.expectEqual(150, card32Property(f, w.window, ut));
        try sendWait(f, &w, &keyEvent_(o, true, tk.q, 0, 250));
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(250, card32Property(f, o.window, ut));
        try testing.expectEqual(150, card32Property(f, w.window, ut));
    }
    {
        const f = try Fake.start(.{ .shm = false });
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        defer f.flusher = null;
        try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 100));
        const o = try w.openWindow("Two", 300, 200);
        defer o.close();
        try f.waitSeq(w.conn.sent);
        try testing.expectEqual(null, propertyOn(f, w.window, f.atom("_NET_WM_USER_TIME")));
        try testing.expectEqual(null, propertyOn(f, o.window, f.atom("_NET_WM_USER_TIME")));
    }
}

test "x11: #940 review: a dialog of the first set after it retired is transient for the root" {
    const f = try Fake.start(.{ .shm = false, .wm = true });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    w.retire();
    try o.setDialog(&w, false);
    try f.waitSeq(w.conn.sent);
    var pb: [test_server.Request.kept]u8 = undefined;
    try testing.expectEqual(w.root, std.mem.readInt(u32, dataOf(propertyOn(f, o.window, p.wm_transient_for).?, &pb)[0..4], .little));
}

test "x11: #940 review: a second window closed with the out buffer full is still destroyed, its GC freed" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    const o = try w.openWindow("Two", 30, 20);
    const xid = o.window;
    const gc = o.gc;
    try f.waitSeq(w.conn.sent);
    w.conn.out_limit = w.conn.queued();
    o.close();
    for (0..5) |_| _ = try w.wait(10);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(1, countOn(f, 4, null, xid)); // DestroyWindow
    try testing.expectEqual(1, countOn(f, 60, null, gc)); // FreeGC
}

test "x11: #940 review: a paste is heard by every window that waits on its read; another selection's read in memory takes none of it" {
    const f = try Fake.start(.{ .shm = false, .offer = "theirs" });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try sendWait(f, &w, &focusEvent_(o, true, 3));
    try sendWait(f, &w, &keyEvent_(o, true, tk.a, 0, 500));
    try testing.expect(try o.setPrimary("ours"));
    f.setOwner(w.atoms.clipboard, 0x888);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    // The primary selection in memory: answered at once, no read waited
    // on; then the clipboard's read, on its way, waited on too.
    const mine = (try o.readPrimary(testing.allocator)).?;
    testing.allocator.free(mine);
    try testing.expectEqual(null, try o.readClipboard(testing.allocator));
    var evs: [16]Event = undefined;
    var first = false;
    var second = false;
    for (0..200) |_| {
        _ = try w.wait(10);
        for (takeAll(&w, &evs)) |e| first = first or e == .paste;
        for (takeAll(o, &evs)) |e| second = second or e == .paste;
        if (first and second) break;
    }
    try testing.expect(first and second);
    // A primary read the first alone waits on: the second (focused, its
    // own primary read answered from memory before) hears none of it.
    f.send(&test_server.selectionClear(700, w.window, p.primary));
    f.setOwner(p.primary, 0x888);
    try sendWait(f, &w, &keyEvent_(o, true, tk.e, 0, 800));
    try testing.expectEqual(null, try w.readPrimary(testing.allocator));
    first = false;
    second = false;
    for (0..200) |_| {
        _ = try w.wait(10);
        for (takeAll(&w, &evs)) |e| first = first or e == .paste;
        for (takeAll(o, &evs)) |e| second = second or e == .paste;
        if (first) break;
    }
    try testing.expect(first and !second);
}

test "x11: #940 review: presses on two windows in one read: each window's _NET_WM_USER_TIME its own press's; one the out buffer couldn't take sent once it can, with nothing more from the server" {
    const f = try Fake.start(.{ .shm = false, .wm = true, .supported = all_supported });
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    defer f.flusher = null;
    const ut = f.atom("_NET_WM_USER_TIME");
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    try o.present(try o.frame(), null);
    try f.waitSeq(w.conn.sent);
    try sendWait(f, &w, &(keyEvent_(&w, true, tk.a, 0, 100) ++ keyEvent_(o, true, tk.q, 0, 200)));
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(100, card32Property(f, w.window, ut));
    try testing.expectEqual(200, card32Property(f, o.window, ut));
    // No room: owed; room again, the next wait sends it.
    const limit = w.conn.out_limit;
    f.send(&keyEvent_(o, true, tk.e, 0, 300));
    for (0..200) |_| {
        if (w.conn.ready()) break;
        _ = try w.conn.receive();
    }
    w.conn.out_limit = w.conn.queued();
    try w.dispatch();
    try testing.expect(o.user_time_owed);
    w.conn.out_limit = limit;
    _ = try w.wait(10);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(300, card32Property(f, o.window, ut));
}

test "x11: #940 review: retired, the first's connection-wide questions owed for room are still asked" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    w.retire();
    try f.waitSeq(w.conn.sent);
    const before = f.count(test_server.xkb_major, xkb.op.get_map);
    w.asks_owed.insert(.map);
    _ = try o.wait(10);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(before + 1, f.count(test_server.xkb_major, xkb.op.get_map));
}

/// #930: XI2 events joined, to come in one read (test-only).
fn joined(out: []u8, parts: []const []const u8) []const u8 {
    var n: usize = 0;
    for (parts) |x| {
        @memcpy(out[n..][0..x.len], x);
        n += x.len;
    }
    return out[0..n];
}

/// #930: a touch event of the touchscreen (8) for `w` (test-only).
fn sendTouch(f: *Fake, w: *Window, evtype: u16, id: u32, x: f32, y: f32, time: u32) !void {
    try sendXi(f, w, .{ .evtype = evtype, .detail = id, .source = 8, .x = x, .y = y, .time = time });
}

/// #930: the last XISelectEvents on `window`'s mask's first unit and,
/// past it, its second (0: none).
fn xiMaskOn(f: *Fake, window: u32) [2]u32 {
    var reqs: [1024]test_server.Request = undefined;
    var mask: [2]u32 = .{ 0, 0 };
    for (f.requests(&reqs)) |r| if (r.opcode == test_server.xi_major and r.data == xinput.op.select_events and r.card32(4) == window) {
        mask = .{ r.card32(16), if (r.card16(14) == 2) r.card32(20) else 0 };
    };
    return mask;
}

test "#930: touches at XI 2.2: selected with the pointer's events; down, motion, up where they are, the latest input's time; the touchscreen's emulated pointer in the same read, a touchpad's touches passed over" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try testing.expectEqual(2, w.xi_minor);
    try testing.expectEqual([2]u32{ 0x1c01f2, 0 }, xiMaskOn(f, w.window));
    var b: [6][512]u8 = undefined;
    var all: [4096]u8 = undefined;
    const win = w.window;
    try sendWait(f, &w, joined(&all, &.{
        xinput.testPointer(&b[0], test_server.xi_major, .{ .evtype = xinput.ev.touch_begin, .detail = 1, .source = 8, .window = win, .x = 10, .y = 20.5, .time = 5 }),
        // What the server makes of it for clients without touches.
        xinput.testPointer(&b[1], test_server.xi_major, .{ .evtype = xinput.ev.motion, .source = 8, .window = win, .x = 10, .y = 20.5, .flags = xinput.pointer_emulated }),
        xinput.testPointer(&b[2], test_server.xi_major, .{ .evtype = xinput.ev.button_press, .detail = 1, .source = 8, .window = win, .x = 10, .y = 20.5, .flags = xinput.pointer_emulated }),
        xinput.testPointer(&b[3], test_server.xi_major, .{ .evtype = xinput.ev.touch_update, .detail = 1, .source = 8, .window = win, .x = 12, .y = 22, .time = 6 }),
        // A touchpad's fingers: its pointer's.
        xinput.testPointer(&b[4], test_server.xi_major, .{ .evtype = xinput.ev.touch_begin, .detail = 2, .source = 7, .window = win, .x = 1, .y = 1, .time = 6 }),
        xinput.testPointer(&b[5], test_server.xi_major, .{ .evtype = xinput.ev.touch_end, .detail = 1, .source = 8, .window = win, .x = 13, .y = 23, .time = 7 }),
    }));
    // A touch id past i32's: as the server numbers it.
    try sendTouch(f, &w, xinput.ev.touch_begin, 0xffffffff, 3, 4, 8);
    try sendTouch(f, &w, xinput.ev.touch_end, 0xffffffff, 3, 4, 9);
    var evs: [16]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqualSlices(Event, &.{
        .{ .touch = .{ .id = 1, .phase = .down, .x = 10, .y = 20.5, .time = 5 } },
        .{ .touch = .{ .id = 1, .phase = .motion, .x = 12, .y = 22, .time = 6 } },
        .{ .touch = .{ .id = 1, .phase = .up, .x = 13, .y = 23, .time = 7 } },
        .{ .touch = .{ .id = -1, .phase = .down, .x = 3, .y = 4, .time = 8 } },
        .{ .touch = .{ .id = -1, .phase = .up, .x = 3, .y = 4, .time = 9 } },
    }, got);
    try testing.expectEqual(8, w.input_time);
    try testing.expect(w.user_time_owed or w.user_time == 8);
    // A mouse's emulated buttons (no touch) still click.
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .source = 6, .flags = xinput.pointer_emulated });
    try testing.expectEqual(1, takeAll(&w, &evs).len);
}

test "#930: at most max_touches fingers: more dropped with their updates; a finger never down, or down twice, as it was; cut-short touches nothing" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    for (0..max_touches + 1) |i| try sendTouch(f, &w, xinput.ev.touch_begin, @intCast(i), 1, 1, 1);
    try sendTouch(f, &w, xinput.ev.touch_update, max_touches, 2, 2, 2);
    try sendTouch(f, &w, xinput.ev.touch_end, max_touches, 2, 2, 2);
    try sendTouch(f, &w, xinput.ev.touch_update, 99, 2, 2, 2);
    // A slot free again; a finger still down beginning again: as it was.
    try sendTouch(f, &w, xinput.ev.touch_end, 9, 1, 1, 3);
    try sendTouch(f, &w, xinput.ev.touch_begin, 0, 5, 5, 3);
    var tb: [512]u8 = undefined;
    const good = xinput.testPointer(&tb, test_server.xi_major, .{ .evtype = xinput.ev.touch_end, .detail = 0, .source = 8, .window = w.window, .x = 4, .y = 4 });
    for ([_]usize{ 32, 79 }) |n| {
        var cut: [512]u8 = undefined;
        @memcpy(cut[0..n], good[0..n]);
        std.mem.writeInt(u32, cut[4..8], @intCast((n - 32) / 4), .little);
        try sendWait(f, &w, cut[0 .. 32 + (n - 32) / 4 * 4]);
    }
    try sendWait(f, &w, good);
    var evs: [32]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqual(max_touches + 2, got.len);
    for (got[0..max_touches], 0..) |e, i| try testing.expectEqual(Event.Touch{ .id = @intCast(i), .phase = .down, .x = 1, .y = 1, .time = 1 }, e.touch);
    try testing.expectEqual(Event.Touch{ .id = 9, .phase = .up, .x = 1, .y = 1, .time = 3 }, got[max_touches].touch);
    try testing.expectEqual(Event.Touch{ .id = 0, .phase = .up, .x = 4, .y = 4 }, got[max_touches + 1].touch);
}

test "#930: a tooltip's and a second window's touches go to the window touched, at their place there; a window closed forgets its fingers" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try openPopups(f, &w, &.{tipAsk(2, 300, 40)});
    var xs: [4]u32 = undefined;
    const tip = popupXids(f, &xs)[0];
    try testing.expectEqual([2]u32{ 0x1c01f2, 0 }, xiMaskOn(f, tip));
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_begin, .detail = 3, .source = 8, .window = tip, .x = 1, .y = 2 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_end, .detail = 3, .source = 8, .window = tip, .x = 1, .y = 2 });
    var evs: [8]Event = undefined;
    // On the root: the window at 100, 50, the tooltip at 400, 100.
    try testing.expectEqualSlices(Event, &.{
        .{ .touch = .{ .id = 3, .phase = .down, .x = 301, .y = 52 } },
        .{ .touch = .{ .id = 3, .phase = .up, .x = 301, .y = 52 } },
    }, takeAll(&w, &evs));
    const o = try w.openWindow("Two", 30, 20);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual([2]u32{ 0x1c01f2, 0 }, xiMaskOn(f, o.window));
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_begin, .detail = 4, .source = 8, .window = o.window, .x = 7, .y = 8 });
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    try testing.expectEqual(Event.Touch{ .id = 4, .phase = .down, .x = 7, .y = 8 }, takeAll(o, &evs)[0].touch);
    o.close();
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_end, .detail = 4, .source = 8, .window = w.window, .x = 7, .y = 8 });
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    for (w.touches) |t| try testing.expectEqual(null, t);
}

test "#930: a menu's grab cancels the fingers down and the gesture going on; while it grabs, touches dropped and a touchscreen's emulated taps click" {
    var opts = with_compositor;
    opts.xi_minor = 4;
    const f = try Fake.start(opts);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    var cb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&cb, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 3));
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    try sendTouch(f, &w, xinput.ev.touch_begin, 1, 5, 6, 1);
    try sendTouch(f, &w, xinput.ev.touch_update, 1, 7, 8, 2);
    var gb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testGesture(&gb, test_server.xi_major, .{ .evtype = xinput.ev.pinch_begin, .window = w.window }));
    var evs: [16]Event = undefined;
    _ = takeAll(&w, &evs);
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try testing.expectEqualSlices(Event, &.{
        .{ .touch = .{ .id = 1, .phase = .cancel, .x = 7, .y = 8 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .cancel, .fingers = 2 } },
    }, takeAll(&w, &evs));
    try sendTouch(f, &w, xinput.ev.touch_update, 1, 9, 9, 3);
    try sendTouch(f, &w, xinput.ev.touch_begin, 2, 9, 9, 3);
    try sendWait(f, &w, xinput.testGesture(&gb, test_server.xi_major, .{ .evtype = xinput.ev.swipe_begin, .window = w.window }));
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .source = 8, .x = 9, .y = 9, .flags = xinput.pointer_emulated, .time = 4 });
    const got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expect(got[0].pointer_button.pressed);
}

test "#930: a touchscreen gone (the devices asked again without it) cancels its fingers" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try sendTouch(f, &w, xinput.ev.touch_begin, 5, 1, 2, 1);
    var evs: [8]Event = undefined;
    _ = takeAll(&w, &evs);
    var b: [2048]u8 = undefined;
    const list = xinput.testDevices(&b, 0, .{});
    try w.take(.devices, list);
    try testing.expectEqual(0, takeAll(&w, &evs).len); // still there
    std.mem.writeInt(u16, b[8..10], 4, .little); // the touchscreen and pens not listed
    try w.take(.devices, list);
    try testing.expectEqualSlices(Event, &.{.{ .touch = .{ .id = 5, .phase = .cancel, .x = 1, .y = 2 } }}, takeAll(&w, &evs));
    try sendTouch(f, &w, xinput.ev.touch_end, 5, 1, 2, 2);
    try testing.expectEqual(0, takeAll(&w, &evs).len);
}

test "#930: a pen: enters at its first event, moves with pressure and tilt, its tip down and up (the latest input, the press held), stylus buttons; an eraser after it leaves it first; the mouse after: the pen leaves, the pointer comes in; the pointer's leave leaves" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try testing.expect(w.devices.find(9).?.pen != null);
    var cb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&cb, test_server.xi_major, xinput.ev.enter, w.window, 1, 1, 0));
    var evs: [16]Event = undefined;
    _ = takeAll(&w, &evs);
    const vals: []const struct { u16, f64 } = &.{ .{ 2, 65535.0 / 2.0 }, .{ 3, 20 }, .{ 4, -10 } };
    try sendXi(f, &w, .{ .source = 9, .x = 3, .y = 4, .time = 10, .valuators = vals });
    try sendXi(f, &w, .{ .source = 9, .x = 5, .y = 6, .time = 11, .valuators = &.{.{ 2, 0 }} });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .source = 9, .x = 5, .y = 6, .time = 12, .mods = 1 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 3, .source = 9, .x = 5, .y = 6, .time = 13 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 3, .source = 9, .x = 5, .y = 6, .time = 14 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 2, .source = 9, .x = 5, .y = 6, .time = 15 });
    try testing.expectEqual(12, w.input_time);
    try testing.expectEqual(1, w.press.?.button);
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 1, .source = 9, .x = 5, .y = 6, .time = 16 });
    try testing.expectEqual(null, w.press);
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 8, .source = 9, .x = 5, .y = 6, .time = 17 });
    const half: f32 = @floatCast((65535.0 / 2.0) / 65535.0);
    try testing.expectEqualSlices(Event, &.{
        .{ .pen = .{ .tool = .pen, .phase = .enter, .x = 3, .y = 4, .pressure = half, .tilt_x = 20, .tilt_y = -10, .time = 10 } },
        .{ .pen = .{ .tool = .pen, .phase = .motion, .x = 5, .y = 6, .tilt_x = 20, .tilt_y = -10, .time = 11 } },
        .{ .pen = .{ .tool = .pen, .phase = .down, .x = 5, .y = 6, .tilt_x = 20, .tilt_y = -10, .down = true, .time = 12, .mods = .{ .shift = true } } },
        .{ .pen = .{ .tool = .pen, .phase = .button, .x = 5, .y = 6, .tilt_x = 20, .tilt_y = -10, .down = true, .button = 0x14b, .pressed = true, .time = 13 } },
        .{ .pen = .{ .tool = .pen, .phase = .button, .x = 5, .y = 6, .tilt_x = 20, .tilt_y = -10, .down = true, .button = 0x14b, .time = 14 } },
        .{ .pen = .{ .tool = .pen, .phase = .button, .x = 5, .y = 6, .tilt_x = 20, .tilt_y = -10, .down = true, .button = 0x14c, .pressed = true, .time = 15 } },
        .{ .pen = .{ .tool = .pen, .phase = .up, .x = 5, .y = 6, .tilt_x = 20, .tilt_y = -10, .time = 16 } },
    }, takeAll(&w, &evs));
    // The eraser: the pen leaves first.
    try sendXi(f, &w, .{ .source = 10, .x = 7, .y = 8, .time = 20 });
    try testing.expectEqualSlices(Event, &.{
        .{ .pen = .{ .tool = .pen, .phase = .leave, .x = 5, .y = 6, .tilt_x = 20, .tilt_y = -10 } },
        .{ .pen = .{ .tool = .eraser, .phase = .enter, .x = 7, .y = 8, .time = 20 } },
    }, takeAll(&w, &evs));
    // The mouse: the eraser leaves, the pointer comes in where it is.
    try sendXi(f, &w, .{ .source = 6, .x = 9, .y = 9 });
    try testing.expectEqualSlices(Event, &.{
        .{ .pen = .{ .tool = .eraser, .phase = .leave, .x = 7, .y = 8 } },
        .{ .pointer_enter = .{ .x = 9, .y = 9 } },
    }, takeAll(&w, &evs));
    // The pen again, then the pointer leaving the window: a pen leave.
    try sendXi(f, &w, .{ .source = 9, .x = 2, .y = 2 });
    try sendWait(f, &w, xinput.testCrossing(&cb, test_server.xi_major, xinput.ev.leave, w.window, 2, 2, 0));
    const got = takeAll(&w, &evs);
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(.enter, got[0].pen.phase);
    try testing.expectEqual(.leave, got[1].pen.phase);
    try testing.expectEqual(null, w.pen);
}

test "#930: gestures at XI 2.4: selected (a mask of two units); a pinch's begin, updates (a scale that isn't a size keeps the last), end; a swipe cancelled; updates of none, or of the other kind, nothing" {
    const f = try Fake.start(.{ .shm = false, .xi_minor = 4 });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try testing.expectEqual([2]u32{ 0xf81c01f2, 1 }, xiMaskOn(f, w.window));
    var gb: [128]u8 = undefined;
    const g = struct {
        fn send(fk: *Fake, win: *Window, buf: []u8, t: xinput.TestGesture) !void {
            var q = t;
            q.window = win.window;
            try sendWait(fk, win, xinput.testGesture(buf, test_server.xi_major, q));
        }
    };
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.pinch_update, .dx = 1 }); // none begun
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.pinch_begin, .fingers = 2, .scale = 1 });
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.pinch_update, .dx = 1.5, .dy = -2, .scale = 1.25, .angle = 3 });
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.pinch_update, .scale = 0, .angle = -1 });
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.pinch_update, .scale = -2 });
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.swipe_update, .dx = 9 }); // the other kind
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.pinch_end, .scale = 1.5 });
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.swipe_begin, .fingers = 3 });
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.swipe_update, .fingers = 3, .dx = 4, .dy = 5 });
    try g.send(f, &w, &gb, .{ .evtype = xinput.ev.swipe_end, .fingers = 3, .flags = xinput.gesture_cancelled });
    // Cut short: nothing.
    const whole = xinput.testGesture(&gb, test_server.xi_major, .{ .evtype = xinput.ev.swipe_begin, .window = w.window });
    std.mem.writeInt(u32, gb[4..8], 14, .little);
    try sendWait(f, &w, whole[0..88]);
    var evs: [16]Event = undefined;
    try testing.expectEqualSlices(Event, &.{
        .{ .gesture = .{ .kind = .pinch, .phase = .begin, .fingers = 2 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .update, .fingers = 2, .dx = 1.5, .dy = -2, .scale = 1.25, .rotation = 3 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .update, .fingers = 2, .scale = 1.25, .rotation = -1 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .update, .fingers = 2, .scale = 1.25 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .end, .fingers = 2, .scale = 1.25 } },
        .{ .gesture = .{ .kind = .swipe, .phase = .begin, .fingers = 3 } },
        .{ .gesture = .{ .kind = .swipe, .phase = .update, .fingers = 3, .dx = 4, .dy = 5 } },
        .{ .gesture = .{ .kind = .swipe, .phase = .cancel, .fingers = 3 } },
    }, takeAll(&w, &evs));
}

test "#930: below 2.4 no gestures, below 2.2 no touches: neither selected nor heard" {
    for ([_]u16{ 0, 2 }) |minor| {
        const f = try Fake.start(.{ .shm = false, .xi_minor = minor });
        defer f.stop();
        var w = try openOn(f);
        defer w.close();
        f.flusher = w.conn;
        defer f.flusher = null;
        try settle(&w);
        try testing.expectEqual([2]u32{ if (minor == 0) 0x1f2 else 0x1c01f2, 0 }, xiMaskOn(f, w.window));
        var gb: [128]u8 = undefined;
        try sendWait(f, &w, xinput.testGesture(&gb, test_server.xi_major, .{ .evtype = xinput.ev.swipe_begin, .window = w.window }));
        try sendTouch(f, &w, xinput.ev.touch_begin, 1, 1, 1, 1);
        var evs: [4]Event = undefined;
        try testing.expectEqual(@as(usize, if (minor == 0) 0 else 1), takeAll(&w, &evs).len);
    }
}

test "#930: touches and gestures refused (BadValue): the pointer's events alone selected again on every window and popup, once" {
    var opts = with_compositor;
    opts.xi_select_refused = true;
    const f = try Fake.start(opts);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    _ = try w.wait(10);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, w.xi_minor);
    try testing.expectEqual([2]u32{ 0x1f2, 0 }, xiMaskOn(f, w.window));
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try openPopups(f, &w, &.{tipAsk(2, 300, 40)});
    var xs: [4]u32 = undefined;
    try testing.expectEqual([2]u32{ 0x1f2, 0 }, xiMaskOn(f, o.window));
    try testing.expectEqual([2]u32{ 0x1f2, 0 }, xiMaskOn(f, popupXids(f, &xs)[0]));
    // A popup opened before the refusal came (as if it hadn't yet):
    // selected again too.
    w.xi_minor = 4;
    try openPopups(f, &w, &.{ tipAsk(2, 300, 40), tipAsk(3, 300, 80) });
    try settle(&w);
    _ = try w.wait(10);
    try f.waitSeq(w.conn.sent);
    try testing.expectEqual(0, w.xi_minor);
    try testing.expectEqual([2]u32{ 0x1f2, 0 }, xiMaskOn(f, popupXids(f, &xs)[1]));
    try sendTouch(f, &w, xinput.ev.touch_begin, 1, 1, 1, 1);
    var evs: [4]Event = undefined;
    try testing.expectEqual(0, takeAll(&w, &evs).len);
}

test "#930 review: a finger on a popup destroyed (closed by the app, or by another client) cancelled; its later events nothing" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try openPopups(f, &w, &.{ tipAsk(2, 300, 40), tipAsk(3, 300, 80) });
    var xs: [4]u32 = undefined;
    const tips = popupXids(f, &xs);
    const first = tips[0];
    const second = tips[1];
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_begin, .detail = 3, .source = 8, .window = first, .x = 1, .y = 2 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_begin, .detail = 4, .source = 8, .window = second, .x = 1, .y = 2 });
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_begin, .detail = 5, .source = 8, .window = w.window, .x = 1, .y = 2 });
    var evs: [8]Event = undefined;
    try testing.expectEqual(3, takeAll(&w, &evs).len);
    // The app closes the first: its finger cancelled where it last was.
    try w.syncPopups(&.{tipAsk(3, 300, 80)});
    try testing.expectEqualSlices(Event, &.{.{ .touch = .{ .id = 3, .phase = .cancel, .x = 301, .y = 52 } }}, takeAll(&w, &evs));
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_end, .detail = 3, .source = 8, .window = first, .x = 1, .y = 2 });
    // Another client destroys the second.
    try sendWait(f, &w, &structureEvent(17, second));
    const got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(4, got[0].touch.id);
    try testing.expectEqual(.cancel, got[0].touch.phase);
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_end, .detail = 4, .source = 8, .window = second, .x = 1, .y = 2 });
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    // The window's finger still down, the others' slots free.
    var down: usize = 0;
    for (w.touches) |t| down += @intFromBool(t != null);
    try testing.expectEqual(1, down);
}

test "#930 review: a menu's grab refused: touches and gestures still heard, a touchscreen's emulated taps passed over; held: touches dropped, the taps click" {
    var opts = with_compositor;
    opts.xi_minor = 4;
    opts.grab_status = 1; // AlreadyGrabbed, every time
    const f = try Fake.start(opts);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    var cb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&cb, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 3));
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    var evs: [16]Event = undefined;
    _ = takeAll(&w, &evs);
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    try settle(&w);
    try testing.expectEqual(.refused, w.grab_pointer);
    _ = takeAll(&w, &evs);
    try sendTouch(f, &w, xinput.ev.touch_begin, 2, 9, 9, 3);
    try sendXi(f, &w, .{ .evtype = xinput.ev.motion, .source = 8, .x = 9, .y = 9, .flags = xinput.pointer_emulated, .time = 3 });
    var gb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testGesture(&gb, test_server.xi_major, .{ .evtype = xinput.ev.swipe_begin, .fingers = 3, .window = w.window }));
    try testing.expectEqualSlices(Event, &.{
        .{ .touch = .{ .id = 2, .phase = .down, .x = 9, .y = 9, .time = 3 } },
        .{ .gesture = .{ .kind = .swipe, .phase = .begin, .fingers = 3 } },
    }, takeAll(&w, &evs));
    // Held: touches dropped, the emulated tap clicks.
    w.grab_pointer = .held;
    try sendTouch(f, &w, xinput.ev.touch_begin, 6, 9, 9, 5);
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_press, .detail = 1, .source = 8, .x = 9, .y = 9, .flags = xinput.pointer_emulated, .time = 6 });
    const got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expect(got[0].pointer_button.pressed);
}

test "#930 review: a pen unplugged while near leaves" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    var cb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&cb, test_server.xi_major, xinput.ev.enter, w.window, 1, 1, 0));
    try sendXi(f, &w, .{ .source = 9, .x = 3, .y = 4, .time = 10 });
    var evs: [8]Event = undefined;
    _ = takeAll(&w, &evs);
    var b: [2048]u8 = undefined;
    const list = xinput.testDevices(&b, 0, .{});
    try w.take(.devices, list);
    try testing.expectEqual(0, takeAll(&w, &evs).len); // still there
    std.mem.writeInt(u16, b[8..10], 4, .little); // the touchscreen and pens not listed
    try w.take(.devices, list);
    try testing.expectEqualSlices(Event, &.{.{ .pen = .{ .tool = .pen, .phase = .leave, .x = 3, .y = 4 } }}, takeAll(&w, &evs));
    try testing.expectEqual(null, w.pen);
}

/// #930 review: the server's refusal of an XISelectEvents with touches
/// (test-only).
fn refuseTouches(w: *Window) !void {
    var err: [32]u8 = @splat(0);
    err[1] = bad_value;
    err[10] = test_server.xi_major;
    std.mem.writeInt(u16, err[8..10], xinput.op.select_events, .little);
    try w.handleError(&err, w.conn.sent + 1000);
}

test "#930 review: the pointer's events alone selected again with the out buffer at its limit and the server reading nothing" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try openPopups(f, &w, &.{tipAsk(2, 300, 40)});
    var xs: [4]u32 = undefined;
    const tip = popupXids(f, &xs)[0];
    f.flusher = null;
    f.pause(true);
    const limit = w.conn.out_limit;
    const at = w.conn.queued();
    w.conn.out_limit = at;
    const sent = w.conn.sent;
    try refuseTouches(&w);
    try testing.expectEqual(sent + 3, w.conn.sent); // sent past it
    try testing.expectEqual(at, w.conn.out_limit); // the limit put back
    w.conn.out_limit = limit;
    f.flusher = w.conn;
    f.pause(false);
    try f.waitSeq(w.conn.sent);
    for ([_]u32{ w.window, o.window, tip }) |x| try testing.expectEqual([2]u32{ 0x1f2, 0 }, xiMaskOn(f, x));
}

test "#930 review: out of memory selecting the pointer's events alone: none sent, every window's owed to the next wait" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try openPopups(f, &w, &.{tipAsk(2, 300, 40)});
    var xs: [4]u32 = undefined;
    const tip = popupXids(f, &xs)[0];
    try f.waitSeq(w.conn.sent);
    try w.conn.flush();
    try testing.expectEqual(0, w.conn.queued());
    // An empty out buffer that must grow, and no memory to grow it.
    const c = w.conn;
    c.out_len = 0;
    c.out_sent = 0;
    c.out = try c.gpa.realloc(c.out, 0);
    const gpa = c.gpa;
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    c.gpa = failing.allocator();
    const sent = c.sent;
    try refuseTouches(&w);
    c.gpa = gpa;
    try testing.expectEqual(sent, c.sent);
    try testing.expect(w.select_owed);
    try testing.expectEqual(0, o.xi_minor);
    _ = try w.wait(10);
    try testing.expect(!w.select_owed);
    try testing.expect(c.sent >= sent + 3);
    try f.waitSeq(c.sent);
    for ([_]u32{ w.window, o.window, tip }) |x| try testing.expectEqual([2]u32{ 0x1f2, 0 }, xiMaskOn(f, x));
}

// #933: drag and drop (XDND).

/// Rounds of the window's requests read by the fake and its answers
/// handled (test-only).
fn dndPump(f: *Fake, w: *Window) !void {
    for (0..6) |_| {
        try f.waitSeq(w.conn.sent);
        for (0..3) |_| _ = try w.wait(2);
    }
}

/// An XDND message from a peer, as its SendEvent comes (test-only).
fn xdndMsg(window: u32, t: u32, l: [5]u32) [32]u8 {
    var b: [32]u8 = @splat(0);
    b[0] = 33 | 0x80;
    b[1] = 32;
    std.mem.writeInt(u32, b[4..8], window, .little);
    std.mem.writeInt(u32, b[8..12], t, .little);
    for (l, 0..) |x, i| std.mem.writeInt(u32, b[12 + 4 * i ..][0..4], x, .little);
    return b;
}

/// An XDND message the window sent: SendEvent's destination, the
/// event's window and data.
const SentMsg = struct { dest: u32, window: u32, l: [5]u32 };

/// The messages of `type` the window sent, in order (test-only).
fn sentMsgs(f: *Fake, @"type": u32, out: []SentMsg) []SentMsg {
    var reqs: [1024]test_server.Request = undefined;
    var n: usize = 0;
    for (f.requests(&reqs)) |r| if (r.opcode == 25 and r.card32(12 + 8) == @"type" and n < out.len) {
        var l: [5]u32 = undefined;
        for (&l, 0..) |*x, i| x.* = r.card32(12 + 12 + 4 * i);
        out[n] = .{ .dest = r.card32(4), .window = r.card32(12 + 4), .l = l };
        n += 1;
    };
    return out[0..n];
}

fn lastMsg(f: *Fake, @"type": u32) ?SentMsg {
    var out: [64]SentMsg = undefined;
    const got = sentMsgs(f, @"type", &out);
    return if (got.len == 0) null else got[got.len - 1];
}

/// A window on the fake with a drag from peer 0x777 over it at root
/// 110, 70 (the window at 10, 20 on the root), offering `types`, its
/// first position answered (test-only).
fn dragIn(f: *Fake, w: *Window, types: [3]u32) !void {
    f.setStack(w.window, 0, 10, 20);
    f.setOwner(w.atoms.xdnd_selection, 0x777);
    f.send(&xdndMsg(w.window, w.atoms.xdnd_enter, .{ 0x777, 5 << 24, types[0], types[1], types[2] }));
    f.send(&xdndMsg(w.window, w.atoms.xdnd_position, .{ 0x777, 0, 110 << 16 | 70, 1000, w.atoms.xdnd_action_copy }));
    try dndPump(f, w);
}

test "x11: #933: XdndAware (version 5) on every top-level window, not on popups' windows" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try openPopups(f, &w, &.{tipAsk(2, 300, 40)});
    for ([_]u32{ w.window, o.window }) |x| {
        const r = propertyOn(f, x, w.atoms.xdnd_aware) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(p.atom, r.card32(12));
        try testing.expectEqual(5, r.card32(24));
    }
    var xs: [4]u32 = undefined;
    try testing.expectEqual(null, propertyOn(f, popupXids(f, &xs)[0], w.atoms.xdnd_aware));
}

test "x11: #933: a drop from another client: drag_enter at its place, Status refusing until the app takes it, the data read as the type taken at the drop's time, the drop, Finished" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    try dragIn(f, &w, .{ a.mime_text, a.mime_uri_list, 0 });
    var evs: [8]Event = undefined;
    const got = takeAll(&w, &evs);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(Event{ .drag_enter = .{ .x = 100, .y = 50, .text = true, .uris = true } }, got[0]);
    const s0 = lastMsg(f, a.xdnd_status) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(0x777, s0.dest);
    try testing.expectEqual(w.window, s0.l[0]);
    try testing.expectEqual(0, s0.l[1] & 1);
    // The app takes text: a fresh Status, accepting a copy; the same
    // again sends nothing.
    try w.acceptDrag("text/plain");
    try w.acceptDrag("text/plain");
    try dndPump(f, &w);
    var out: [16]SentMsg = undefined;
    try testing.expectEqual(2, sentMsgs(f, a.xdnd_status, &out).len);
    const s1 = lastMsg(f, a.xdnd_status).?;
    try testing.expectEqual(1, s1.l[1] & 1);
    try testing.expectEqual(a.xdnd_action_copy, s1.l[4]);
    // A stranger's drop, and one for another window: not taken.
    f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x778, 0, 1234, 0, 0 }));
    f.send(&xdndMsg(0x5555, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
    // Two motions at once: the second's place asked once the first's is
    // in; then the drop.
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 115 << 16 | 75, 1001, a.xdnd_action_copy }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 120 << 16 | 75, 1001, a.xdnd_action_copy }));
    f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
    try dndPump(f, &w);
    const moved = takeAll(&w, &evs);
    try testing.expectEqual(Event{ .drag_motion = .{ .x = 110, .y = 55 } }, moved[moved.len - 1]);
    try testing.expectEqual(1, f.count(24, null));
    const cs = f.nth(24, null, -1) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(w.window, cs.card32(4));
    try testing.expectEqual(a.xdnd_selection, cs.card32(8));
    try testing.expectEqual(a.mime_text, cs.card32(12));
    try testing.expectEqual(a.zui_xdnd, cs.card32(16));
    try testing.expectEqual(1234, cs.card32(20));
    try testing.expectEqual(null, lastMsg(f, a.xdnd_finished));
    f.setProperty(w.window, a.zui_xdnd, a.mime_text, 8, "hello", false);
    f.send(&test_server.selectionNotify(1234, w.window, a.xdnd_selection, a.mime_text, a.zui_xdnd, true));
    try dndPump(f, &w);
    try testing.expectEqual(Event{ .drop = .{ .x = 110, .y = 55 } }, takeAll(&w, &evs)[0]);
    const d = w.dropData() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("text/plain", d.kind);
    try testing.expectEqualStrings("hello", d.data);
    w.takeDrop();
    try testing.expectEqual(null, w.dropData());
    const fin = lastMsg(f, a.xdnd_finished) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(0x777, fin.dest);
    try testing.expectEqual(w.window, fin.l[0]);
    try testing.expectEqual(1, fin.l[1]);
    try testing.expectEqual(a.xdnd_action_copy, fin.l[2]);
}

test "x11: #933: more than three types come from the source's XdndTypeList (bounded, ATOM/32 only); one of no type zui takes: no drag_enter, refused" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var list: [xdnd.max_types + 8]u32 = @splat(0x9999);
    list[list.len - 1] = a.mime_png; // past max_types: not read
    list[3] = a.mime_jpeg;
    f.setProperty(0x777, a.xdnd_type_list, p.atom, 32, std.mem.sliceAsBytes(&list), false);
    f.setStack(w.window, 0, 10, 20);
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0x777, 5 << 24 | 1, 0x9999, 0x9999, 0x9999 }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 110 << 16 | 70, 1000, a.xdnd_action_copy }));
    try dndPump(f, &w);
    var evs: [8]Event = undefined;
    try testing.expectEqual(Event{ .drag_enter = .{ .x = 100, .y = 50, .jpeg = true } }, takeAll(&w, &evs)[0]);
    f.send(&xdndMsg(w.window, a.xdnd_leave, .{ 0x777, 0, 0, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(Event.drag_leave, takeAll(&w, &evs)[0]);
    // A type list that isn't atoms: nothing it offers is taken.
    f.setProperty(0x777, a.xdnd_type_list, p.string, 8, "text/plain", false);
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0x777, 5 << 24 | 1, 0, 0, 0 }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 110 << 16 | 70, 1000, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    try testing.expectEqual(0, lastMsg(f, a.xdnd_status).?.l[1] & 1);
}

test "x11: #933: hostile peers: an old version ignored, a stranger's position refused, messages for windows not ours or sources of 0 passed over, a drop never taken refused" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [8]Event = undefined;
    // Version 2: not followed.
    f.setStack(w.window, 0, 10, 20);
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0x777, 2 << 24, a.mime_text, 0, 0 }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 110 << 16 | 70, 1000, 0 }));
    // A window not ours, a source of 0.
    f.send(&xdndMsg(0x5555, a.xdnd_enter, .{ 0x778, 5 << 24, a.mime_text, 0, 0 }));
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0, 5 << 24, a.mime_text, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    // The stranger's position got a refusal (it doesn't wait for one).
    const s = lastMsg(f, a.xdnd_status) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(0x777, s.dest);
    try testing.expectEqual(0, s.l[1] & 1);
    // A drag the app never takes, dropped: a leave, Finished not taken,
    // nothing read.
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    _ = takeAll(&w, &evs);
    f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(Event.drag_leave, takeAll(&w, &evs)[0]);
    try testing.expectEqual(0, lastMsg(f, a.xdnd_finished).?.l[1]);
    try testing.expectEqual(0, f.count(24, null));
    // Hostile bytes: every field of each message flipped, never a panic.
    for ([_]u32{ a.xdnd_enter, a.xdnd_position, a.xdnd_drop, a.xdnd_leave, a.xdnd_status, a.xdnd_finished }) |t| for (0..5) |i| {
        var l: [5]u32 = .{ 0x777, 5 << 24 | 1, 0xffffffff, 0, 0 };
        l[i] ^= 0xdeadbeef;
        f.send(&xdndMsg(w.window, t, l));
    };
    try dndPump(f, &w);
}

test "x11: #933: a drop whose data never comes or is refused: a leave and Finished not taken; a drag entering while a drop is read refused" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [8]Event = undefined;
    w.dnd.read_timeout = 400;
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    try w.acceptDrag("text/plain");
    f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
    try dndPump(f, &w);
    _ = takeAll(&w, &evs);
    // Another drag meanwhile: its position refused, nothing heard.
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0x778, 5 << 24, a.mime_text, 0, 0 }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x778, 0, 110 << 16 | 70, 1000, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    try testing.expectEqual(0x778, lastMsg(f, a.xdnd_status).?.dest);
    // The owner never answers.
    std.Io.sleep(testing.io, .fromMilliseconds(420), .awake) catch {};
    try dndPump(f, &w);
    try testing.expectEqual(Event.drag_leave, takeAll(&w, &evs)[0]);
    try testing.expectEqual(0, lastMsg(f, a.xdnd_finished).?.l[1]);
    try testing.expectEqual(null, w.dropData());
    // The owner refuses (property None).
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    try w.acceptDrag("text/plain");
    f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, 1300, 0, 0 }));
    try dndPump(f, &w);
    f.send(&test_server.selectionNotify(1300, w.window, a.xdnd_selection, a.mime_text, 0, true));
    try dndPump(f, &w);
    var saw_leave = false;
    for (takeAll(&w, &evs)) |e| saw_leave = saw_leave or e == .drag_leave;
    try testing.expect(saw_leave);
    try testing.expectEqual(2, blk: {
        var out: [8]SentMsg = undefined;
        break :blk sentMsgs(f, a.xdnd_finished, &out).len;
    });
}

test "x11: #933: two windows: a drag goes to the one it names, its drop kept for it alone" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    const a = w.atoms;
    var evs: [8]Event = undefined;
    try dragIn(f, o, .{ a.mime_uri_list, 0, 0 });
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    try testing.expect(takeAll(o, &evs)[0] == .drag_enter);
    // The first's frame says nothing: only the window it's over does.
    try w.acceptDrag("text/uri-list");
    try testing.expectEqual(0, lastMsg(f, a.xdnd_status).?.l[1] & 1);
    try o.acceptDrag("text/uri-list");
    f.send(&xdndMsg(o.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
    try dndPump(f, &w);
    f.setProperty(w.window, a.zui_xdnd, a.mime_uri_list, 8, "file:///a\r\n", false);
    f.send(&test_server.selectionNotify(1234, w.window, a.xdnd_selection, a.mime_uri_list, a.zui_xdnd, true));
    try dndPump(f, &w);
    try testing.expectEqual(null, w.dropData());
    try testing.expectEqualStrings("file:///a\r\n", o.dropData().?.data);
    try testing.expectEqual(o.window, lastMsg(f, a.xdnd_finished).?.l[0]);
}

/// The fake's stack for a drag out (test-only): the root's child the
/// frame 0x500 at 300, 0, holding peer 0x600 at 300, 20, XdndAware at
/// `version` (none: not aware).
fn peerStack(f: *Fake, w: *const Window, version: ?u32) void {
    f.setStack(0x100, 0x500, 0, 0);
    f.setStack(0x500, 0x600, 300, 0);
    f.setStack(0x600, 0, 300, 20);
    if (version) |v| f.setProperty(0x600, w.atoms.xdnd_aware, p.atom, 32, std.mem.asBytes(&v), false);
}

/// A left press held on `w` at 10, 10 (the root's 110, 60), time 500
/// (test-only).
fn holdPress(f: *Fake, w: *Window) !void {
    try sendXi(f, w, .{ .evtype = xinput.ev.button_press, .detail = 1, .x = 10, .y = 10, .root = .{ 110, 60 }, .time = 500 });
}

/// The pointer moved to the root's `x`, `y` (test-only).
fn moveTo(f: *Fake, w: *Window, x: f32, y: f32, mods: u8) !void {
    try sendXi(f, w, .{ .x = x - 100, .y = y - 50, .root = .{ x, y }, .time = 550, .mods = mods });
    try dndPump(f, w);
}

fn releaseAt(f: *Fake, w: *Window, x: f32, y: f32) !void {
    try sendXi(f, w, .{ .evtype = xinput.ev.button_release, .detail = 1, .x = x - 100, .y = y - 50, .root = .{ x, y }, .time = 600 });
    try dndPump(f, w);
}

fn endOf(w: *Window) ?Event.DragEnd {
    var evs: [16]Event = undefined;
    var found: ?Event.DragEnd = null;
    for (takeAll(w, &evs)) |e| if (e == .drag_end) {
        found = e.drag_end;
    };
    return found;
}

test "x11: #933: a drag out: no button held is false; held, XdndSelection owned, the aware window under the pointer found through the frame, Enter, Position, Status, Drop at the release's time, Finished's move" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    const items = [_]formats.Item{.{ .mime = "text/plain", .data = "hi" }};
    try testing.expect(!try w.startDrag(&items, .{ .copy = true, .move = true }, null));
    peerStack(f, &w, 5);
    try holdPress(f, &w);
    // Out of the window (where Ui hands the drag over).
    try moveTo(f, &w, 500, 140, 0);
    var evs: [16]Event = undefined;
    _ = takeAll(&w, &evs);
    try testing.expect(try w.startDrag(&items, .{ .copy = true, .move = true }, null));
    try dndPump(f, &w);
    const own = f.nth(22, null, -1) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(a.xdnd_selection, own.card32(8));
    try testing.expectEqual(500, own.card32(12));
    // The window hears the pointer leave, nothing of its moves after.
    try moveTo(f, &w, 500, 140, 0);
    const heard = takeAll(&w, &evs);
    try testing.expect(heard.len >= 1 and heard[heard.len - 1] == .pointer_leave);
    for (heard) |e| try testing.expect(e != .pointer_motion or e.pointer_motion.x < 900);
    const ent = lastMsg(f, a.xdnd_enter) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(0x600, ent.dest);
    try testing.expectEqual(0x600, ent.window);
    try testing.expectEqual(w.window, ent.l[0]);
    try testing.expectEqual(5, ent.l[1] >> 24);
    // Plain text goes by more than three names: the rest in XdndTypeList.
    try testing.expectEqual(1, ent.l[1] & 1);
    try testing.expect(propertyOn(f, w.window, a.xdnd_type_list) != null);
    const pos = lastMsg(f, a.xdnd_position) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(500 << 16 | 140, pos.l[2]);
    try testing.expectEqual(Cursor.no_drop, w.dnd_cursor.?);
    // A Status from another window, or to another: passed over.
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x999, 1, 0, 0, a.xdnd_action_copy }));
    f.send(&xdndMsg(0x5555, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expect(w.dnd_out.status_owed and !w.dnd_out.accepted);
    try testing.expectEqual(a.xdnd_action_copy, pos.l[4]);
    // Another motion while its Status is owed: held, sent after it.
    try moveTo(f, &w, 510, 140, 0);
    var out: [8]SentMsg = undefined;
    try testing.expectEqual(1, sentMsgs(f, a.xdnd_position, &out).len);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expectEqual(2, sentMsgs(f, a.xdnd_position, &out).len);
    try testing.expectEqual(Cursor.copy, w.dnd_cursor.?);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try releaseAt(f, &w, 510, 140);
    const drop = lastMsg(f, a.xdnd_drop) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(600, drop.l[2]);
    try testing.expectEqual(null, endOf(&w));
    // The peer reads the data, then says it moved it.
    f.send(&test_server.selectionRequest(600, w.window, 0x601, a.xdnd_selection, a.utf8_string, 0x50));
    try dndPump(f, &w);
    var pb: [16]u8 = undefined;
    try testing.expectEqualStrings("hi", f.property(0x601, 0x50, &pb).?.data);
    f.send(&xdndMsg(w.window, a.xdnd_finished, .{ 0x600, 1, a.xdnd_action_move, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(.move, endOf(&w).?);
    try testing.expectEqual(null, w.dnd_cursor);
}

/// A drag out of text from `w` over the peer, its Enter and Position
/// sent (test-only).
fn dragOver(f: *Fake, w: *Window, version: ?u32, actions: Event.DragActions) !void {
    peerStack(f, w, version);
    try holdPress(f, w);
    try moveTo(f, w, 500, 140, 0);
    const items = [_]formats.Item{.{ .mime = "text/plain", .data = "hi" }};
    try testing.expect(try w.startDrag(&items, actions, null));
    try dndPump(f, w);
}

test "x11: #933: drag out endings: version 4's last Status action, a refusal (Leave), no Finished in time, no Status in time, cancelDrag, nothing under the pointer" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    // Version 4: Finished says nothing; the last Status's move.
    try dragOver(f, &w, 4, .{ .copy = true, .move = true });
    try testing.expectEqual(4, lastMsg(f, a.xdnd_enter).?.l[1] >> 24);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_move }));
    try dndPump(f, &w);
    try testing.expectEqual(Cursor.move, w.dnd_cursor.?);
    // Another button let go: still dragging.
    try sendXi(f, &w, .{ .evtype = xinput.ev.button_release, .detail = 3, .x = 400, .y = 90, .root = .{ 500, 140 }, .time = 590 });
    try dndPump(f, &w);
    try testing.expectEqual(null, lastMsg(f, a.xdnd_drop));
    try releaseAt(f, &w, 500, 140);
    f.send(&xdndMsg(w.window, a.xdnd_finished, .{ 0x600, 0, 0, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(.move, endOf(&w).?);
    // Let go before the Status: the drop waits for it.
    try dragOver(f, &w, 5, .{});
    var out0: [8]SentMsg = undefined;
    const drops = sentMsgs(f, a.xdnd_drop, &out0).len;
    try releaseAt(f, &w, 500, 140);
    try testing.expectEqual(drops, sentMsgs(f, a.xdnd_drop, &out0).len);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expectEqual(drops + 1, sentMsgs(f, a.xdnd_drop, &out0).len);
    f.send(&xdndMsg(w.window, a.xdnd_finished, .{ 0x600, 1, a.xdnd_action_copy, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(.copy, endOf(&w).?);
    // Refused: a Leave at the release, cancelled.
    var out: [8]SentMsg = undefined;
    const leaves = sentMsgs(f, a.xdnd_leave, &out).len;
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 0, 0, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(Cursor.no_drop, w.dnd_cursor.?);
    try releaseAt(f, &w, 500, 140);
    try testing.expectEqual(leaves + 1, sentMsgs(f, a.xdnd_leave, &out).len);
    try testing.expectEqual(.cancelled, endOf(&w).?);
    try testing.expectEqual(Cursor.no_drop, w.dnd_cursor orelse Cursor.no_drop);
    // Accepted, dropped, no Finished in time.
    w.dnd_finish_ms = 20;
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try releaseAt(f, &w, 500, 140);
    std.Io.sleep(testing.io, .fromMilliseconds(30), .awake) catch {};
    try dndPump(f, &w);
    try testing.expectEqual(.cancelled, endOf(&w).?);
    // No Status at all in time: refused at the release.
    w.dnd_status_ms = 20;
    try dragOver(f, &w, 5, .{});
    try releaseAt(f, &w, 500, 140);
    std.Io.sleep(testing.io, .fromMilliseconds(30), .awake) catch {};
    try dndPump(f, &w);
    try testing.expectEqual(.cancelled, endOf(&w).?);
    w.dnd_status_ms = xdnd.status_timeout_ms;
    // cancelDrag: a Leave, no drag_end.
    const l2 = sentMsgs(f, a.xdnd_leave, &out).len;
    try dragOver(f, &w, 5, .{});
    w.cancelDrag();
    try dndPump(f, &w);
    try testing.expectEqual(l2 + 1, sentMsgs(f, a.xdnd_leave, &out).len);
    try releaseAt(f, &w, 500, 140);
    try testing.expectEqual(null, endOf(&w));
    // Not aware, an old version: no target; cancelled at the release.
    const enters = sentMsgs(f, a.xdnd_enter, &out).len;
    for ([_]?u32{ null, 2 }) |v| {
        f.deleteProperty(0x600, a.xdnd_aware, false);
        try dragOver(f, &w, v, .{});
        try releaseAt(f, &w, 500, 140);
        try testing.expectEqual(.cancelled, endOf(&w).?);
    }
    try testing.expectEqual(enters, sentMsgs(f, a.xdnd_enter, &out).len);
}

test "x11: #933: XdndProxy: messages to the proxy that names itself, the window field the target's; one that doesn't name itself passed over" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    const proxy: u32 = 0x650;
    f.setProperty(0x600, a.xdnd_proxy, p.window, 32, std.mem.asBytes(&proxy), false);
    f.setProperty(proxy, a.xdnd_proxy, p.window, 32, std.mem.asBytes(&proxy), false);
    f.setProperty(proxy, a.xdnd_aware, p.atom, 32, std.mem.asBytes(&@as(u32, 5)), false);
    try dragOver(f, &w, null, .{});
    const e = lastMsg(f, a.xdnd_enter) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(proxy, e.dest);
    try testing.expectEqual(0x600, e.window);
    w.cancelDrag();
    try releaseAt(f, &w, 500, 140);
    // The proxy names another: the target's own XdndAware.
    const other: u32 = 0x651;
    f.setProperty(proxy, a.xdnd_proxy, p.window, 32, std.mem.asBytes(&other), false);
    try dragOver(f, &w, 5, .{});
    try testing.expectEqual(0x600, lastMsg(f, a.xdnd_enter).?.dest);
}

test "x11: #933: the action asked: Shift a move, Ctrl a copy, both an ask (with XdndActionList), each only when allowed" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    try dragOver(f, &w, 5, .{ .copy = true, .move = true, .ask = true });
    try testing.expect(propertyOn(f, w.window, a.xdnd_action_list) != null);
    for ([_]struct { u8, u32 }{ .{ 1, a.xdnd_action_move }, .{ 4, a.xdnd_action_copy }, .{ 5, a.xdnd_action_ask } }, 0..) |c, i| {
        f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
        try moveTo(f, &w, 500 + @as(f32, @floatFromInt(i + 1)), 140, c[0]);
        try testing.expectEqual(c[1], lastMsg(f, a.xdnd_position).?.l[4]);
    }
    w.cancelDrag();
}

test "x11: #933: a drag out brought back over the app's windows: drag_enter and motion there, no XDND; dropped on its own window a drop with nothing read, on another its data; refused cancelled" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    const a = w.atoms;
    var out: [8]SentMsg = undefined;
    var evs: [16]Event = undefined;
    // Out over the peer, back over the first.
    try dragOver(f, &w, 5, .{ .copy = true, .move = true });
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    f.setStack(0x100, w.window, 0, 0);
    f.setStack(w.window, 0, 100, 50);
    _ = takeAll(&w, &evs);
    try moveTo(f, &w, 120, 60, 0);
    try testing.expectEqual(1, sentMsgs(f, a.xdnd_leave, &out).len);
    try testing.expectEqual(Event{ .drag_enter = .{ .x = 20, .y = 10, .text = true, .own = true } }, takeAll(&w, &evs)[0]);
    try moveTo(f, &w, 125, 60, 0);
    try testing.expectEqual(Event{ .drag_motion = .{ .x = 25, .y = 10 } }, takeAll(&w, &evs)[0]);
    try testing.expectEqual(Cursor.no_drop, w.dnd_cursor.?);
    try w.acceptDrag("text/plain");
    try testing.expectEqual(Cursor.copy, w.dnd_cursor.?);
    try releaseAt(f, &w, 125, 60);
    const got = takeAll(&w, &evs);
    try testing.expectEqual(Event{ .drop = .{ .x = 25, .y = 10 } }, got[0]);
    try testing.expectEqual(Event{ .drag_end = .copy }, got[got.len - 1]);
    try testing.expectEqual(null, w.dropData());
    // Over the second window: its drop has the data.
    try dragOver(f, &w, 5, .{ .copy = false, .move = true });
    f.setStack(0x100, o.window, 0, 0);
    f.setStack(o.window, 0, 400, 100);
    try moveTo(f, &w, 410, 110, 0);
    try testing.expect(takeAll(o, &evs)[0] == .drag_enter);
    try o.acceptDrag("text/plain");
    try releaseAt(f, &w, 410, 110);
    try testing.expectEqual(Event{ .drop = .{ .x = 10, .y = 10 } }, takeAll(o, &evs)[0]);
    try testing.expectEqualStrings("hi", o.dropData().?.data);
    try testing.expectEqual(.move, endOf(&w).?);
    // Not taken: a leave, cancelled.
    try dragOver(f, &w, 5, .{});
    f.setStack(0x100, o.window, 0, 0);
    try moveTo(f, &w, 410, 110, 0);
    _ = takeAll(o, &evs);
    try o.acceptDrag(null);
    try releaseAt(f, &w, 410, 110);
    try testing.expectEqual(Event.drag_leave, takeAll(o, &evs)[0]);
    try testing.expectEqual(.cancelled, endOf(&w).?);
}

test "x11: #933: a window closed mid-drag: the drag over it forgotten, its drops freed; the drag out it started ended without an event" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    {
        const o = try w.openWindow("Two", 30, 20);
        try dragIn(f, o, .{ a.mime_text, 0, 0 });
        try o.acceptDrag("text/plain");
        f.send(&xdndMsg(o.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
        try dndPump(f, &w);
        o.close();
        f.setProperty(w.window, a.zui_xdnd, a.mime_text, 8, "hello", false);
        f.send(&test_server.selectionNotify(1234, w.window, a.xdnd_selection, a.mime_text, a.zui_xdnd, true));
        try dndPump(f, &w);
        try testing.expectEqual(0, lastMsg(f, a.xdnd_finished).?.l[1]);
        try testing.expectEqual(0, w.drops_len);
    }
    {
        const o = try w.openWindow("Three", 30, 20);
        peerStack(f, &w, 5);
        try sendXi(f, o, .{ .evtype = xinput.ev.button_press, .detail = 1, .window = o.window, .x = 1, .y = 1, .root = .{ 110, 60 }, .time = 700 });
        const items = [_]formats.Item{.{ .mime = "text/plain", .data = "hi" }};
        try testing.expect(try o.startDrag(&items, .{}, null));
        try moveTo(f, &w, 500, 140, 0);
        var out: [8]SentMsg = undefined;
        const leaves = sentMsgs(f, a.xdnd_leave, &out).len;
        o.close();
        try dndPump(f, &w);
        try testing.expectEqual(leaves + 1, sentMsgs(f, a.xdnd_leave, &out).len);
        try testing.expect(w.dnd_out.from == null);
    }
}

test "x11: #933: an out buffer with no room: never Stalled from dispatch; a drop's place and a drag out's look owed, sent once there's room; startDrag false" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [16]Event = undefined;
    const limit = w.conn.out_limit;
    f.setStack(w.window, 0, 10, 20);
    w.conn.out_limit = 8;
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0x777, 5 << 24, a.mime_text, 0, 0 }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 110 << 16 | 70, 1000, a.xdnd_action_copy }));
    for (0..3) |_| _ = try w.wait(5);
    try testing.expect(w.dnd_in.translate_owed);
    try testing.expectEqual(0, takeAll(&w, &evs).len);
    w.conn.out_limit = limit;
    try dndPump(f, &w);
    try testing.expectEqual(Event{ .drag_enter = .{ .x = 100, .y = 50, .text = true } }, takeAll(&w, &evs)[0]);
    f.send(&xdndMsg(w.window, a.xdnd_leave, .{ 0x777, 0, 0, 0, 0 }));
    try dndPump(f, &w);
    _ = takeAll(&w, &evs);
    // A drag out: no room for the copy, false; then a look owed.
    peerStack(f, &w, 5);
    try holdPress(f, &w);
    try moveTo(f, &w, 500, 140, 0);
    const items = [_]formats.Item{.{ .mime = "text/plain", .data = "hi" }};
    w.conn.out_limit = w.conn.queued();
    try testing.expect(!try w.startDrag(&items, .{}, null));
    w.conn.out_limit = limit;
    try testing.expect(try w.startDrag(&items, .{}, null));
    try dndPump(f, &w);
    var out: [8]SentMsg = undefined;
    const enters = sentMsgs(f, a.xdnd_enter, &out).len;
    try testing.expectEqual(1, enters);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    w.conn.out_limit = 8;
    try sendXi(f, &w, .{ .x = 410, .y = 100, .root = .{ 510, 150 }, .time = 560 });
    for (0..3) |_| _ = try w.wait(5);
    try testing.expect(w.dnd_out.walk_owed);
    w.conn.out_limit = limit;
    try dndPump(f, &w);
    try testing.expectEqual(510 << 16 | 150, lastMsg(f, a.xdnd_position).?.l[2]);
    w.cancelDrag();
}

test "x11: #933: drops the app doesn't take: the oldest of more than event.max_drops goes" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [8]Event = undefined;
    for (0..event.max_drops + 1) |i| {
        try dragIn(f, &w, .{ a.mime_text, 0, 0 });
        try w.acceptDrag("text/plain");
        const t: u32 = @intCast(2000 + i);
        f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, t, 0, 0 }));
        try dndPump(f, &w);
        const text = [_]u8{'a' + @as(u8, @intCast(i))};
        f.setProperty(w.window, a.zui_xdnd, a.mime_text, 8, &text, false);
        f.send(&test_server.selectionNotify(t, w.window, a.xdnd_selection, a.mime_text, a.zui_xdnd, true));
        try dndPump(f, &w);
        _ = takeAll(&w, &evs);
    }
    try testing.expectEqual(event.max_drops, w.drops_len);
    try testing.expectEqualStrings("b", w.dropData().?.data);
}

test "x11: #933: a source gone without XdndLeave: the pointer's Enter (its grab over) ends the drag over the window" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [8]Event = undefined;
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    try testing.expect(takeAll(&w, &evs)[0] == .drag_enter);
    var b: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&b, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 2));
    try testing.expectEqual(Event.drag_leave, takeAll(&w, &evs)[0]);
    try testing.expectEqual(0, w.dnd_in.source);
}

test "x11: #933: the first window retired: its drops freed, the drag over it forgotten, its drag out cancelled" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    const a = w.atoms;
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    try w.acceptDrag("text/plain");
    f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
    try dndPump(f, &w);
    f.setProperty(w.window, a.zui_xdnd, a.mime_text, 8, "hello", false);
    f.send(&test_server.selectionNotify(1234, w.window, a.xdnd_selection, a.mime_text, a.zui_xdnd, true));
    try dndPump(f, &w);
    try testing.expectEqual(1, w.drops_len);
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    try testing.expect(w.dnd_in.on == &w);
    w.retire();
    try testing.expectEqual(0, w.drops_len);
    try testing.expectEqual(null, w.dnd_in.on);
}

/// A pointer crossing into `window` as XI2 sends it, of `mode`
/// (test-only).
fn crossingOf(buf: []u8, window: u32, mode: u8) []const u8 {
    const b = xinput.testCrossing(buf, test_server.xi_major, xinput.ev.enter, window, 5, 6, 2);
    buf[18] = mode;
    return b;
}

test "x11: #933: XdndSelection taken by another client mid-drag: a Leave to the target, the drag ends cancelled; nothing offered after" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    try dragOver(f, &w, 5, .{});
    var out: [8]SentMsg = undefined;
    const leaves = sentMsgs(f, a.xdnd_leave, &out).len;
    f.send(&test_server.selectionClear(700, w.window, a.xdnd_selection));
    try dndPump(f, &w);
    try testing.expectEqual(.cancelled, endOf(&w).?);
    try testing.expectEqual(leaves + 1, sentMsgs(f, a.xdnd_leave, &out).len);
    try testing.expect(w.dnd_out.from == null);
    var list: [selection.max_targets]u32 = undefined;
    try testing.expectEqual(0, w.dnd.targetList(w.selCtx(), &list, false).len);
}

test "x11: #933: a target's action held to what the drag out allows: a move it doesn't allow a copy; nothing allowed refused" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    // Copy only: a Status and a Finished saying move are a copy.
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_move }));
    try dndPump(f, &w);
    try testing.expectEqual(Cursor.copy, w.dnd_cursor.?);
    try releaseAt(f, &w, 500, 140);
    try testing.expect(lastMsg(f, a.xdnd_drop) != null);
    f.send(&xdndMsg(w.window, a.xdnd_finished, .{ 0x600, 1, a.xdnd_action_move, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(.copy, endOf(&w).?);
    // Version 4: the last Status's move, a copy.
    try dragOver(f, &w, 4, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_move }));
    try releaseAt(f, &w, 500, 140);
    f.send(&xdndMsg(w.window, a.xdnd_finished, .{ 0x600, 0, 0, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(.copy, endOf(&w).?);
    // Move only: a target taking it as a copy refuses it (a Leave).
    var out: [8]SentMsg = undefined;
    const leaves = sentMsgs(f, a.xdnd_leave, &out).len;
    try dragOver(f, &w, 5, .{ .copy = false, .move = true });
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expectEqual(Cursor.no_drop, w.dnd_cursor.?);
    try releaseAt(f, &w, 500, 140);
    try testing.expectEqual(leaves + 1, sentMsgs(f, a.xdnd_leave, &out).len);
    try testing.expectEqual(.cancelled, endOf(&w).?);
}

test "x11: #933: the pointer's ungrab Enter (a source letting go before its XdndDrop): the drop still taken; no drop in time, the drag over" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [16]Event = undefined;
    var b: [128]u8 = undefined;
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    try w.acceptDrag("text/plain");
    _ = takeAll(&w, &evs);
    try sendWait(f, &w, crossingOf(&b, w.window, notify_ungrab));
    try testing.expectEqual(0x777, w.dnd_in.source);
    for (takeAll(&w, &evs)) |e| try testing.expect(e != .drag_leave);
    f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
    try dndPump(f, &w);
    f.setProperty(w.window, a.zui_xdnd, a.mime_text, 8, "hello", false);
    f.send(&test_server.selectionNotify(1234, w.window, a.xdnd_selection, a.mime_text, a.zui_xdnd, true));
    try dndPump(f, &w);
    try testing.expectEqualStrings("hello", w.dropData().?.data);
    try testing.expectEqual(1, lastMsg(f, a.xdnd_finished).?.l[1]);
    w.takeDrop();
    // A Position after it: the source is at it still.
    w.dnd_ungrab_ms = 20;
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    _ = takeAll(&w, &evs);
    try sendWait(f, &w, crossingOf(&b, w.window, notify_ungrab));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 111 << 16 | 70, 1001, a.xdnd_action_copy }));
    try dndPump(f, &w);
    std.Io.sleep(testing.io, .fromMilliseconds(30), .awake) catch {};
    try dndPump(f, &w);
    try testing.expectEqual(0x777, w.dnd_in.source);
    // No drop after it: over once its time is up.
    try sendWait(f, &w, crossingOf(&b, w.window, notify_ungrab));
    try testing.expectEqual(0x777, w.dnd_in.source);
    std.Io.sleep(testing.io, .fromMilliseconds(30), .awake) catch {};
    try dndPump(f, &w);
    try testing.expectEqual(0, w.dnd_in.source);
    var left = false;
    for (takeAll(&w, &evs)) |e| left = left or e == .drag_leave;
    try testing.expect(left);
}

test "x11: #933: a drag out's look keeps the pointer's latest point: moves during a look end at the last; a release during one drops on what's under the release" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try w.dndPointer(true, false, 0, 510, 140, 551, 0);
    try w.dndPointer(true, false, 0, 520, 140, 552, 0);
    try dndPump(f, &w);
    // The first look's Position at its own point, the next owed.
    try testing.expectEqual(510 << 16 | 140, lastMsg(f, a.xdnd_position).?.l[2]);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expectEqual(520 << 16 | 140, lastMsg(f, a.xdnd_position).?.l[2]);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    // Another peer under the pointer, moved to and let go on at once.
    f.setStack(0x100, 0x700, 0, 0);
    f.setStack(0x700, 0, 600, 0);
    f.setProperty(0x700, a.xdnd_aware, p.atom, 32, std.mem.asBytes(&@as(u32, 5)), false);
    try w.dndPointer(true, false, 0, 610, 140, 560, 0);
    try w.dndPointer(false, false, 1, 610, 140, 561, 0);
    try dndPump(f, &w);
    try testing.expectEqual(null, lastMsg(f, a.xdnd_drop));
    try testing.expectEqual(0x700, lastMsg(f, a.xdnd_enter).?.dest);
    try testing.expectEqual(610 << 16 | 140, lastMsg(f, a.xdnd_position).?.l[2]);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x700, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    const drop = lastMsg(f, a.xdnd_drop) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(0x700, drop.dest);
    try testing.expectEqual(561, drop.l[2]);
    w.cancelDrag();
}

test "x11: #933: xdnd: an accepting Status from the old target while the release's look goes on: the drop goes under the release point, else a Leave" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var out: [8]SentMsg = undefined;
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    // Another peer under the release's point; the look at it unread
    // while the old target's Status comes.
    f.setStack(0x100, 0x700, 0, 0);
    f.setStack(0x700, 0, 600, 0);
    f.setProperty(0x700, a.xdnd_aware, p.atom, 32, std.mem.asBytes(&@as(u32, 5)), false);
    f.pause(true);
    try w.dndPointer(false, false, 1, 610, 140, 561, 0);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    for (0..3) |_| _ = try w.wait(2);
    f.pause(false);
    try dndPump(f, &w);
    try testing.expectEqual(0x700, lastMsg(f, a.xdnd_enter).?.dest);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x700, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    const drops = sentMsgs(f, a.xdnd_drop, &out);
    try testing.expectEqual(1, drops.len);
    try testing.expectEqual(0x700, drops[0].dest);
    w.cancelDrag();
    _ = endOf(&w);
    f.forget();
    // Nothing under the release's point: a Leave, no drop, cancelled.
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    f.setStack(0x100, 0, 0, 0);
    f.pause(true);
    try w.dndPointer(false, false, 1, 700, 140, 571, 0);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    for (0..3) |_| _ = try w.wait(2);
    f.pause(false);
    try dndPump(f, &w);
    try testing.expectEqual(0, sentMsgs(f, a.xdnd_drop, &out).len);
    try testing.expect(lastMsg(f, a.xdnd_leave) != null);
    try testing.expectEqual(.cancelled, endOf(&w).?);
}

test "x11: #933: wait doesn't spin while a look or a place is on its way, owed after it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    w.dnd_in = .{ .source = 0x777, .translate_seq = 99, .translate_owed = true };
    try testing.expectEqual(null, w.dndTimeout(Connection.now()));
    w.dnd_in = .{};
    w.dnd_out = .{ .from = &w, .walk_owed = true, .walk = .{ .left = 1 } };
    try testing.expectEqual(null, w.dndTimeout(Connection.now()));
    w.dnd_out = .{};
}

test "x11: #933: a drop's read cut short (past its limit) is refused, not a drop of part of it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [16]Event = undefined;
    try dragIn(f, &w, .{ a.mime_text, 0, 0 });
    try w.acceptDrag("text/plain");
    w.dnd.read_limit = 3;
    f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
    try dndPump(f, &w);
    f.setProperty(w.window, a.zui_xdnd, a.mime_text, 8, "hello", false);
    f.send(&test_server.selectionNotify(1234, w.window, a.xdnd_selection, a.mime_text, a.zui_xdnd, true));
    try dndPump(f, &w);
    try testing.expectEqual(0, lastMsg(f, a.xdnd_finished).?.l[1]);
    try testing.expectEqual(0, w.drops_len);
    for (takeAll(&w, &evs)) |e| try testing.expect(e != .drop);
}

test "x11: #933: a drop's place the server can't say (another screen): a refusing Status, not none" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    f.acquire();
    f.opts.origin_reply = .other_screen;
    f.release();
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0x777, 5 << 24, a.mime_text, 0, 0 }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 110 << 16 | 70, 1000, a.xdnd_action_copy }));
    try dndPump(f, &w);
    const s = lastMsg(f, a.xdnd_status) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(0x777, s.dest);
    try testing.expectEqual(0, s.l[1] & 1);
}

test "x11: #933: XdndTypeList not asked (no room): the Enter's three types still offered" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [16]Event = undefined;
    f.setStack(w.window, 0, 10, 20);
    const limit = w.conn.out_limit;
    w.conn.out_limit = 8;
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0x777, 5 << 24 | 1, a.mime_text, 0, 0 }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 110 << 16 | 70, 1000, a.xdnd_action_copy }));
    for (0..3) |_| _ = try w.wait(5);
    w.conn.out_limit = limit;
    try dndPump(f, &w);
    try testing.expectEqual(Event{ .drag_enter = .{ .x = 100, .y = 50, .text = true } }, takeAll(&w, &evs)[0]);
}

test "x11: #933: a peer gone mid-drag out (BadWindow on its message): the drag ends cancelled at once" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    f.goneWindow(0x600);
    try releaseAt(f, &w, 500, 140);
    try testing.expectEqual(.cancelled, endOf(&w).?);
}

test "x11: #933: a drag out grabs the keyboard (Escape wherever the focus is) until it ends; the root's XdndProxy over nothing else (a desktop)" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    const grabbed = f.count(31, null);
    try dragOver(f, &w, 5, .{});
    try testing.expectEqual(grabbed + 1, f.count(31, null));
    const g = f.nth(31, null, -1).?;
    try testing.expectEqual(w.window, g.card32(4));
    try testing.expectEqual(500, g.card32(8));
    const ungrabs = f.count(32, null);
    w.cancelDrag();
    try dndPump(f, &w);
    try testing.expectEqual(ungrabs + 1, f.count(32, null));
    // XdndSelection given up, its copy gone: nobody reads it after.
    try testing.expectEqual(null, w.dnd.items);
    const none = f.nth(22, null, -1).?;
    try testing.expectEqual(0, none.card32(4));
    try testing.expectEqual(a.xdnd_selection, none.card32(8));
    // Nothing under the pointer but the root, whose proxy names itself.
    const proxy: u32 = 0x660;
    f.setProperty(0x100, a.xdnd_proxy, p.window, 32, std.mem.asBytes(&proxy), false);
    f.setProperty(proxy, a.xdnd_proxy, p.window, 32, std.mem.asBytes(&proxy), false);
    f.setProperty(proxy, a.xdnd_aware, p.atom, 32, std.mem.asBytes(&@as(u32, 5)), false);
    try holdPress(f, &w);
    try moveTo(f, &w, 500, 140, 0);
    f.setStack(0x100, 0, 0, 0);
    const items = [_]formats.Item{.{ .mime = "text/plain", .data = "hi" }};
    try testing.expect(try w.startDrag(&items, .{}, null));
    try dndPump(f, &w);
    const e = lastMsg(f, a.xdnd_enter) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(proxy, e.dest);
    try testing.expectEqual(0x100, e.window);
    w.cancelDrag();
}

test "x11: #933: out of memory anywhere on a drop's way: taken or refused, never both, nothing leaked" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [16]Event = undefined;
    var out: [64]SentMsg = undefined;
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        const gpa = w.gpa;
        w.gpa = fa.allocator();
        w.dnd.gpa = fa.allocator();
        const finished = sentMsgs(f, a.xdnd_finished, &out).len;
        try dragIn(f, &w, .{ a.mime_text, 0, 0 });
        try w.acceptDrag("text/plain");
        f.send(&xdndMsg(w.window, a.xdnd_drop, .{ 0x777, 0, 1234, 0, 0 }));
        try dndPump(f, &w);
        f.setProperty(w.window, a.zui_xdnd, a.mime_text, 8, "hello", false);
        f.send(&test_server.selectionNotify(1234, w.window, a.xdnd_selection, a.mime_text, a.zui_xdnd, true));
        try dndPump(f, &w);
        w.gpa = gpa;
        w.dnd.gpa = gpa;
        const fins = sentMsgs(f, a.xdnd_finished, &out);
        try testing.expectEqual(finished + 1, fins.len);
        const took = w.drops_len == 1;
        try testing.expectEqual(@intFromBool(took), fins[fins.len - 1].l[1]);
        if (took) try testing.expectEqualStrings("hello", w.dropData().?.data);
        if (took) w.takeDrop();
        _ = takeAll(&w, &evs);
        f.forget();
        if (!fa.has_induced_failure) break;
    }
}

test "x11: #933: a SendEvent's BadWindow reaches the selections: an answer to a requestor gone ends" {
    const f = try Fake.start(.{ .shm = false, .test_setup = .{ .max_request = 1024 } });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    w.input_time = 50;
    var big: [10_000]u8 = @splat('x');
    _ = try w.setClipboard(&big);
    try dndPump(f, &w);
    f.send(&test_server.selectionRequest(60, w.window, 0x779, w.atoms.clipboard, w.atoms.utf8_string, 0x500));
    try dndPump(f, &w);
    var n: usize = 0;
    for (w.clipboard.transfers) |t| n += @intFromBool(t.requestor == 0x779);
    try testing.expectEqual(1, n);
    var err: [32]u8 = @splat(0);
    err[1] = bad_window;
    std.mem.writeInt(u32, err[4..8], 0x779, .little);
    err[10] = 25;
    try w.handleError(&err, 1 << 40);
    for (w.clipboard.transfers) |t| try testing.expectEqual(0, t.requestor);
    try testing.expect(!w.logged.isSet(bad_window));
}

test "x11: #933: let go: a Position owed goes before the drop; a release elsewhere than the last look, or during one over nothing, looks there first" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    // A Position owed at the release: sent on the Status, the drop on the
    // next.
    try dragOver(f, &w, 5, .{});
    try w.dndPointer(true, false, 0, 510, 140, 551, 0);
    try dndPump(f, &w);
    try w.dndPointer(false, false, 1, 510, 140, 552, 0);
    try dndPump(f, &w);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expectEqual(null, lastMsg(f, a.xdnd_drop));
    try testing.expectEqual(510 << 16 | 140, lastMsg(f, a.xdnd_position).?.l[2]);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expectEqual(552, (lastMsg(f, a.xdnd_drop) orelse return error.TestUnexpectedResult).l[2]);
    f.send(&xdndMsg(w.window, a.xdnd_finished, .{ 0x600, 1, a.xdnd_action_copy, 0, 0 }));
    try dndPump(f, &w);
    try testing.expectEqual(.copy, endOf(&w).?);
    f.forget();
    // Let go at another point, no motion before: a look there, its
    // Position, then the drop.
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try w.dndPointer(false, false, 1, 530, 140, 600, 0);
    try dndPump(f, &w);
    try testing.expectEqual(null, lastMsg(f, a.xdnd_drop));
    try testing.expectEqual(530 << 16 | 140, lastMsg(f, a.xdnd_position).?.l[2]);
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expect(lastMsg(f, a.xdnd_drop) != null);
    w.cancelDrag();
    _ = endOf(&w);
    // Let go during a look over nothing: a Leave, cancelled.
    var out: [8]SentMsg = undefined;
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    const leaves = sentMsgs(f, a.xdnd_leave, &out).len;
    f.setStack(0x100, 0, 0, 0);
    try w.dndPointer(true, false, 0, 700, 140, 610, 0);
    try w.dndPointer(false, false, 1, 700, 140, 611, 0);
    try dndPump(f, &w);
    try testing.expectEqual(.cancelled, endOf(&w).?);
    try testing.expectEqual(leaves + 1, sentMsgs(f, a.xdnd_leave, &out).len);
}

test "x11: #933: XdndSelection lost and the button let go in one read: no drop sent, cancelled" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    f.send(&test_server.selectionClear(700, w.window, a.xdnd_selection));
    try releaseAt(f, &w, 500, 140);
    try testing.expectEqual(null, lastMsg(f, a.xdnd_drop));
    try testing.expectEqual(.cancelled, endOf(&w).?);
}

test "x11: #933: a source with no XdndTypeList though it said more: the Enter's three types stand" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const a = w.atoms;
    var evs: [16]Event = undefined;
    f.setStack(w.window, 0, 10, 20);
    f.send(&xdndMsg(w.window, a.xdnd_enter, .{ 0x777, 5 << 24 | 1, a.mime_text, 0, 0 }));
    f.send(&xdndMsg(w.window, a.xdnd_position, .{ 0x777, 0, 110 << 16 | 70, 1000, a.xdnd_action_copy }));
    try dndPump(f, &w);
    try testing.expectEqual(Event{ .drag_enter = .{ .x = 100, .y = 50, .text = true } }, takeAll(&w, &evs)[0]);
}

test "x11: #933: out of memory copying a drag out's data for another of the app's windows: a leave there, cancelled" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    var evs: [16]Event = undefined;
    try dragOver(f, &w, 5, .{});
    f.setStack(0x100, o.window, 0, 0);
    f.setStack(o.window, 0, 400, 100);
    try moveTo(f, &w, 410, 110, 0);
    _ = takeAll(o, &evs);
    try o.acceptDrag("text/plain");
    var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const gpa = w.gpa;
    w.gpa = fa.allocator();
    try w.dndPointer(false, false, 1, 410, 110, 600, 0);
    w.gpa = gpa;
    try testing.expect(fa.has_induced_failure);
    try testing.expectEqual(Event.drag_leave, takeAll(o, &evs)[0]);
    try testing.expectEqual(.cancelled, endOf(&w).?);
    try testing.expectEqual(null, o.dropData());
}

/// #937: an fcitx input method ready on a socket pair, the window's; the
/// test keeps the bus's end (`bus.deinit` only: the window frees the IM).
fn withDbusIm(w: *Window) !InputMethod.TestPair {
    var pair: InputMethod.TestPair = try .ready(testing.allocator);
    w.dbus_im = pair.im;
    pair.im = undefined;
    return pair;
}

/// Turns the window a few times (test-only).
fn imTurns(w: *Window, n: usize) !void {
    for (0..n) |_| _ = try w.wait(5);
}

test "x11: #937: keys through the D-Bus input method: FocusIn, the caret on the root once the place is known, a commit and a key it gives back in order" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var bus = try withDbusIm(&w);
    defer bus.bus.deinit();
    const ic = InputMethod.ic_path;
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    // Nothing takes text yet: not focused.
    try w.setTextInput(.{ .x = 30, .y = 40, .w = 2, .h = 16 });
    try bus.skipCall("FocusIn", ic);
    // The server's repeats go through it, zui's off.
    try testing.expect(w.xim_repeat);
    try imTurns(&w, 20);
    {
        // The fake's origin is 100, 50.
        var rect = try bus.expectCall("SetCursorRect", ic);
        defer rect.deinit(testing.allocator);
        var r = rect.message.reader();
        try testing.expectEqual(@as(i32, 130), try r.int32());
        try testing.expectEqual(@as(i32, 90), try r.int32());
    }
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 10));
    try sendWait(f, &w, &keyEvent_(&w, false, tk.a, 0, 11));
    var k1 = try bus.takeKey(ic);
    {
        var r = k1.message.reader();
        try testing.expectEqual(@as(u32, 'a'), try r.uint32());
        try testing.expectEqual(@as(u32, tk.a), try r.uint32());
    }
    var k2 = try bus.takeKey(ic);
    // Held while the IM has them: nothing yet.
    var evs: [16]Event = undefined;
    try imTurns(&w, 5);
    for (takeAll(&w, &evs)) |e| try testing.expect(e == .keyboard_enter);
    try bus.fcitxSignal(":1.5", "CommitString", "s", "\x02\x00\x00\x00\xc3\xa1\x00");
    try bus.answer(":1.5", &k1, true);
    try bus.answer(":1.5", &k2, false);
    try imTurns(&w, 20);
    const got = takeAll(&w, &evs);
    var tb: [16]u8 = undefined;
    try testing.expectEqualStrings("á", typedText(got, &tb));
    try testing.expectEqual(2, got.len);
    try testing.expect(got[0] == .text);
    try testing.expect(got[1] == .key and !got[1].key.pressed and got[1].key.code == tk.a - 8);
    // The window moved: the caret again, on the root.
    f.setOrigin(200, 50);
    try sendWait(f, &w, &focusEvent_(&w, false, 3));
    try bus.skipCall("FocusOut", ic);
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    try bus.skipCall("FocusIn", ic);
    try imTurns(&w, 20);
    // The place it had first, then where it is now.
    for ([_]i32{ 130, 230 }) |x| {
        var rect = try bus.expectCall("SetCursorRect", ic);
        defer rect.deinit(testing.allocator);
        var r = rect.message.reader();
        try testing.expectEqual(x, try r.int32());
    }
}

test "x11: #937: a D-Bus input method that never gets ready: XIM instead, from the environment" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    w.zone_env = .init(testing.allocator);
    try w.zone_env.?.put("XMODIFIERS", "@im=test");
    var bus: InputMethod.TestPair = try .init(testing.allocator, &InputMethod.fcitx);
    w.dbus_im = bus.im;
    bus.im = undefined;
    defer bus.bus.deinit();
    for (0..2) |_| {
        try bus.skipCall("AddMatch", "/org/freedesktop/DBus");
        var c = try bus.expectCall("CreateInputContext", InputMethod.fcitx.path);
        defer c.deinit(testing.allocator);
        try bus.errorFrom(":1.5", c.message, "org.freedesktop.DBus.Error.ServiceUnknown");
        try imTurns(&w, 10);
    }
    try testing.expect(w.dbus_im == null);
    try testing.expect(w.xim.name_len > 0);
    // Keys the app's again.
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 10));
    var evs: [8]Event = undefined;
    var tb: [8]u8 = undefined;
    try testing.expectEqualStrings("a", typedText(takeAll(&w, &evs), &tb));
}

test "x11: #937 review: the first window retired, a D-Bus input method that never gets ready: XIM for the others" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    w.zone_env = .init(testing.allocator);
    try w.zone_env.?.put("XMODIFIERS", "@im=test");
    var bus: InputMethod.TestPair = try .init(testing.allocator, &InputMethod.fcitx);
    w.dbus_im = bus.im;
    bus.im = undefined;
    defer bus.bus.deinit();
    const o = try w.openWindow("Two", 300, 200);
    defer o.close();
    w.retire();
    for (0..2) |_| {
        try bus.skipCall("AddMatch", "/org/freedesktop/DBus");
        var c = try bus.expectCall("CreateInputContext", InputMethod.fcitx.path);
        defer c.deinit(testing.allocator);
        try bus.errorFrom("org.freedesktop.DBus", c.message, "org.freedesktop.DBus.Error.ServiceUnknown");
        try imTurns(&w, 10);
    }
    try testing.expect(w.dbus_im == null);
    try testing.expect(o.xim.name_len > 0 and o.xim.state != .off);
    try testing.expect(w.xim.state == .off);
}

test "x11: #937 review: no keymap yet, or nothing taking text (a password field): keys the app's, not the D-Bus input method's" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var bus = try withDbusIm(&w);
    defer bus.bus.deinit();
    const ic = InputMethod.ic_path;
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    try w.setTextInput(.{ .x = 30, .y = 40, .w = 2, .h = 16 });
    try bus.skipCall("FocusIn", ic);
    try imTurns(&w, 20);
    try bus.skipCall("SetCursorRect", ic);
    const km = w.keys.keymap;
    w.keys.keymap = null;
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 10));
    try sendWait(f, &w, &keyEvent_(&w, false, tk.a, 0, 11));
    w.keys.keymap = km;
    var evs: [8]Event = undefined;
    var keyed = false;
    for (takeAll(&w, &evs)) |e| keyed = keyed or e == .key;
    try testing.expect(keyed);
    // A field that gives no caret: FocusOut, its keys never sent.
    try w.setTextInput(null);
    try bus.skipCall("FocusOut", ic);
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 12));
    var tb: [8]u8 = undefined;
    try testing.expectEqualStrings("a", typedText(takeAll(&w, &evs), &tb));
    // Nothing more went to the IM: the next call is the caret's once a
    // field takes text again.
    try w.setTextInput(.{ .x = 30, .y = 40, .w = 2, .h = 16 });
    try bus.skipCall("FocusIn", ic);
}

test "x11: #937: another window closed with keys the D-Bus input method holds: dropped, the first's keys still go" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer w.close();
    var bus = try withDbusIm(&w);
    defer bus.bus.deinit();
    const ic = InputMethod.ic_path;
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    const o = try w.openWindow("Two", 300, 200);
    try sendWait(f, &w, &focusEvent_(o, true, 3));
    try o.setTextInput(.{ .x = 30, .y = 40, .w = 2, .h = 16 });
    try bus.skipCall("FocusIn", ic);
    try imTurns(&w, 20);
    try bus.skipCall("SetCursorRect", ic);
    try sendWait(f, &w, &keyEvent_(o, true, tk.a, 0, 10));
    var k1 = try bus.takeKey(ic);
    o.close();
    try bus.skipCall("FocusOut", ic);
    // #949 review: what answers its focus nobody's until this is answered.
    var reset = try bus.expectCall("Reset", ic);
    reset.deinit(testing.allocator);
    try bus.answer(":1.5", &k1, false);
    try imTurns(&w, 10);
    var evs: [8]Event = undefined;
    for (takeAll(&w, &evs)) |e| try testing.expect(e != .key and e != .text);
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    try w.setTextInput(.{ .x = 30, .y = 40, .w = 2, .h = 16 });
    try bus.skipCall("FocusIn", ic);
    try imTurns(&w, 20);
    try bus.skipCall("SetCursorRect", ic);
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 12));
    var k2 = try bus.takeKey(ic);
    try bus.answer(":1.5", &k2, false);
    try imTurns(&w, 10);
    var tb: [8]u8 = undefined;
    try testing.expectEqualStrings("a", typedText(takeAll(&w, &evs), &tb));
}

test "x11: #949 review: popups synced empty while the D-Bus input method waits for the window's place: the place still lands, the caret sent" {
    const f = try Fake.start(with_compositor);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try testing.expect(w.canPopup());
    var bus = try withDbusIm(&w);
    defer bus.bus.deinit();
    const ic = InputMethod.ic_path;
    try sendWait(f, &w, &focusEvent_(&w, true, 3));
    try w.setTextInput(.{ .x = 30, .y = 40, .w = 2, .h = 16 });
    try bus.skipCall("FocusIn", ic);
    // The frame's popups synced (none) before the place's answer.
    try w.syncPopups(&.{});
    try w.syncPopups(&.{});
    try imTurns(&w, 20);
    var rect = try bus.expectCall("SetCursorRect", ic);
    defer rect.deinit(testing.allocator);
    var r = rect.message.reader();
    try testing.expectEqual(@as(i32, 130), try r.int32());
}

test "x11: #949 review: a drag out let go during a look that finds another of the app's windows: dropped once it takes it" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    const a = w.atoms;
    var evs: [16]Event = undefined;
    try dragOver(f, &w, 5, .{});
    f.send(&xdndMsg(w.window, a.xdnd_status, .{ 0x600, 1, 0, 0, a.xdnd_action_copy }));
    try dndPump(f, &w);
    f.setStack(0x100, o.window, 0, 0);
    f.setStack(o.window, 0, 400, 100);
    try w.dndPointer(true, false, 0, 410, 110, 560, 0);
    try w.dndPointer(false, false, 1, 410, 110, 561, 0);
    try dndPump(f, &w);
    try testing.expect(takeAll(o, &evs)[0] == .drag_enter);
    try testing.expectEqual(null, endOf(&w));
    // Its next frame takes it: the drop.
    try o.acceptDrag("text/plain");
    try dndPump(f, &w);
    try testing.expectEqual(Event{ .drop = .{ .x = 10, .y = 10 } }, takeAll(o, &evs)[0]);
    try testing.expectEqualStrings("hi", o.dropData().?.data);
    try testing.expectEqual(.copy, endOf(&w).?);
    // Refused by its frame: a leave, cancelled.
    try dragOver(f, &w, 5, .{});
    f.setStack(0x100, o.window, 0, 0);
    try w.dndPointer(true, false, 0, 410, 110, 570, 0);
    try w.dndPointer(false, false, 1, 410, 110, 571, 0);
    try dndPump(f, &w);
    _ = takeAll(o, &evs);
    try o.acceptDrag(null);
    try dndPump(f, &w);
    try testing.expectEqual(Event.drag_leave, takeAll(o, &evs)[0]);
    try testing.expectEqual(.cancelled, endOf(&w).?);
    // Never answered: cancelled past the Status time.
    w.dnd_status_ms = 300;
    try dragOver(f, &w, 5, .{});
    f.setStack(0x100, o.window, 0, 0);
    try w.dndPointer(true, false, 0, 410, 110, 580, 0);
    try w.dndPointer(false, false, 1, 410, 110, 581, 0);
    try dndPump(f, &w);
    try testing.expect(takeAll(o, &evs)[0] == .drag_enter);
    try testing.expectEqual(null, endOf(&w));
    std.Io.sleep(testing.io, .fromMilliseconds(320), .awake) catch {};
    try dndPump(f, &w);
    try testing.expectEqual(Event.drag_leave, takeAll(o, &evs)[0]);
    try testing.expectEqual(.cancelled, endOf(&w).?);
}

test "x11: #949 review: the release ending a drag out lets go of the press it began from: no drag out after without a button held" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    f.flusher = w.conn;
    defer f.flusher = null;
    defer w.close();
    try dragOver(f, &w, 5, .{});
    try releaseAt(f, &w, 500, 140);
    try testing.expectEqual(null, w.press);
    w.cancelDrag();
    _ = endOf(&w);
    const items = [_]formats.Item{.{ .mime = "text/plain", .data = "hi" }};
    try testing.expect(!try w.startDrag(&items, .{}, null));
}

test "x11: #949 review: the first window retired with fingers down on it: they're forgotten, the others' touches heard" {
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    try f.waitSeq(w.conn.sent);
    for (0..max_touches) |i| try sendTouch(f, &w, xinput.ev.touch_begin, @intCast(i), 1, 1, 1);
    var evs: [16]Event = undefined;
    try testing.expectEqual(max_touches, takeAll(&w, &evs).len);
    w.retire();
    try sendXi(f, &w, .{ .evtype = xinput.ev.touch_begin, .detail = 20, .source = 8, .window = o.window, .x = 7, .y = 8 });
    try testing.expectEqualSlices(Event, &.{.{ .touch = .{ .id = 20, .phase = .down, .x = 7, .y = 8 } }}, takeAll(o, &evs));
}

test "x11: #949 review: touches and gestures refused after they began (another window's selection): the fingers down and the gesture cancelled first" {
    var opts: test_server.Options = .{ .shm = false };
    opts.xi_minor = 4;
    const f = try Fake.start(opts);
    defer f.stop();
    var w = try openOn(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    try testing.expectEqual(4, w.xi_minor);
    try sendTouch(f, &w, xinput.ev.touch_begin, 2, 9, 9, 3);
    var gb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testGesture(&gb, test_server.xi_major, .{ .evtype = xinput.ev.swipe_begin, .fingers = 3, .window = w.window }));
    var evs: [16]Event = undefined;
    _ = takeAll(&w, &evs);
    f.acquire();
    f.opts.xi_select_refused = true;
    f.release();
    const o = try w.openWindow("Two", 30, 20);
    defer o.close();
    for (0..5) |_| {
        try f.waitSeq(w.conn.sent);
        _ = try w.wait(5);
    }
    try testing.expectEqual(0, w.xi_minor);
    try testing.expectEqualSlices(Event, &.{
        .{ .touch = .{ .id = 2, .phase = .cancel, .x = 9, .y = 9 } },
        .{ .gesture = .{ .kind = .swipe, .phase = .cancel, .fingers = 3 } },
    }, takeAll(&w, &evs));
}

test "x11: #949 review: a menu's pointer grab held only once asked again: the fingers down since cancelled then" {
    var opts = with_compositor;
    opts.xi_minor = 4;
    opts.grab_refusals = 2;
    const f = try Fake.start(opts);
    defer f.stop();
    var w = try popupWindow(f);
    defer w.close();
    f.flusher = w.conn;
    defer f.flusher = null;
    try settle(&w);
    var cb: [128]u8 = undefined;
    try sendWait(f, &w, xinput.testCrossing(&cb, test_server.xi_major, xinput.ev.enter, w.window, 5, 6, 3));
    try sendXi(f, &w, .{ .x = 5, .y = 6, .device = 2 });
    var evs: [16]Event = undefined;
    _ = takeAll(&w, &evs);
    try openPopups(f, &w, &.{menuAsk(1, 10, 20)});
    try settle(&w);
    try settle(&w);
    try testing.expectEqual(.refused, w.grab_pointer);
    try sendTouch(f, &w, xinput.ev.touch_begin, 2, 9, 9, 3);
    try testing.expectEqual(1, takeAll(&w, &evs).len);
    // A key asks again: granted, the finger cancelled.
    try sendWait(f, &w, &keyEvent_(&w, true, tk.a, 0, 4));
    try settle(&w);
    try settle(&w);
    try testing.expectEqual(.held, w.grab_pointer);
    var cancelled = false;
    for (takeAll(&w, &evs)) |e| if (e == .touch) {
        try testing.expectEqual(Event.Touch.Phase.cancel, e.touch.phase);
        cancelled = true;
    };
    try testing.expect(cancelled);
}

/// #958: `w`'s outputs as listed now.
fn listedOutputs(w: *const Window) ![]const WindowFrame.Output {
    return w.outputList(testing.allocator);
}

fn freeOutputs(list: []const WindowFrame.Output) void {
    for (list) |o| testing.allocator.free(o.name);
    testing.allocator.free(list);
}

const named_monitors: test_server.Options = blk: {
    var o = two_monitors;
    o.output_names = &.{ "DP-1", "HDMI-A-1" };
    o.primary_output = 0x142;
    break :blk o;
};

test "#958: RandR's monitors listed: names, logical sizes at each one's scale, the primary; changes counted only once watched" {
    const f = try Fake.start(named_monitors);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try testing.expect(w.canListOutputs());
    try testing.expectEqual(0, w.outputChanges());
    try w.watchOutputs();
    const watched = w.outputChanges();
    try testing.expect(watched != 0);
    try w.watchOutputs(); // again: nothing
    try testing.expectEqual(watched, w.outputChanges());
    const list = try listedOutputs(&w);
    defer freeOutputs(list);
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("DP-1", list[0].name);
    try testing.expectEqualStrings("", list[0].description);
    try testing.expectEqual([3]f32{ 1920, 1080, 1 }, [3]f32{ @floatFromInt(list[0].width), @floatFromInt(list[0].height), list[0].scale });
    try testing.expectEqual(@as(?bool, false), list[0].primary);
    // The 4K one at 2x: 1920 × 1080 logical, and primary.
    try testing.expectEqualStrings("HDMI-A-1", list[1].name);
    try testing.expectEqual([3]f32{ 1920, 1080, 2 }, [3]f32{ @floatFromInt(list[1].width), @floatFromInt(list[1].height), list[1].scale });
    try testing.expectEqual(@as(?bool, true), list[1].primary);
}

test "#958: a CRTC whose mode the resources don't list still has its output's name, at scale 1" {
    var o = named_monitors;
    o.crtc_modes = &.{ 0x50, 0x99 }; // 0x99: no such mode listed
    const f = try Fake.start(o);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try w.watchOutputs();
    const list = try listedOutputs(&w);
    defer freeOutputs(list);
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("HDMI-A-1", list[1].name);
    try testing.expectEqual(@as(f32, 1), list[1].scale);
}

test "#958: a monitor unplugged and the primary moved are changes after RandR's notify; a notify changing nothing isn't" {
    const f = try Fake.start(named_monitors);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try w.watchOutputs();
    const watched = w.outputChanges();
    // Nothing changed: no change counted.
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expectEqual(watched, w.outputChanges());
    // The primary moved to DP-1.
    f.acquire();
    f.opts.primary_output = 0x141;
    f.release();
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    const moved = w.outputChanges();
    try testing.expect(moved != watched);
    {
        const list = try listedOutputs(&w);
        defer freeOutputs(list);
        try testing.expectEqual(@as(?bool, true), list[0].primary);
        try testing.expectEqual(@as(?bool, false), list[1].primary);
    }
    // DP-1 renamed (another connector at that CRTC): a change.
    f.acquire();
    f.opts.output_names = &.{ "DP-2", "HDMI-A-1" };
    f.release();
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expect(w.outputChanges() != moved);
    // GetOutputPrimary refused now: not known, a change.
    const renamed = w.outputChanges();
    f.acquire();
    f.opts.primary_fails = true;
    f.release();
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expect(w.outputChanges() != renamed);
    {
        const list = try listedOutputs(&w);
        defer freeOutputs(list);
        try testing.expectEqualStrings("DP-2", list[0].name);
        try testing.expectEqual(@as(?bool, null), list[0].primary);
    }
    // HDMI-A-1 unplugged.
    f.acquire();
    f.opts.crtcs = &.{0x41};
    f.opts.crtc_modes = &.{0x50};
    f.opts.crtc_rects = &.{.{ 0, 0, 1920, 1080 }};
    f.opts.output_mm = &.{.{ 508, 286 }};
    f.opts.output_names = &.{"DP-1"};
    f.release();
    try sendWait(f, &w, &rrNotify());
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expect(w.outputChanges() != moved);
    const list = try listedOutputs(&w);
    defer freeOutputs(list);
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings("DP-1", list[0].name);
}

test "#958: Xft.dpi's scale on every monitor; its going a change" {
    var o = named_monitors;
    o.resources = "Xft.dpi: 144\n";
    const f = try Fake.start(o);
    defer f.stop();
    var w = try mappedOn(f);
    defer w.close();
    try w.watchOutputs();
    const watched = w.outputChanges();
    {
        const list = try listedOutputs(&w);
        defer freeOutputs(list);
        try testing.expectEqual([2]f32{ 1.5, 1.5 }, [2]f32{ list[0].scale, list[1].scale });
        try testing.expectEqual([2]i32{ 1280, 720 }, [2]i32{ list[0].width, list[0].height });
        try testing.expectEqual([2]i32{ 2560, 1440 }, [2]i32{ list[1].width, list[1].height });
    }
    f.setProperty(w.root, p.resource_manager, 0, 0, "", false);
    try sendWait(f, &w, &test_server.propertyNotify(w.root, p.resource_manager, true));
    try settle(&w);
    try f.waitSeq(w.conn.sent);
    try settle(&w);
    try testing.expect(w.outputChanges() != watched);
    const list = try listedOutputs(&w);
    defer freeOutputs(list);
    try testing.expectEqual([2]f32{ 1, 2 }, [2]f32{ list[0].scale, list[1].scale });
}

test "#958: hostile and missing answers: GetOutputPrimary refused, primary unknown; GetOutputInfo refused, no names; a name not UTF-8 or too long; no RandR, none listed" {
    {
        var o = named_monitors;
        o.primary_fails = true;
        o.output_fails = true;
        const f = try Fake.start(o);
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        const list = try listedOutputs(&w);
        defer freeOutputs(list);
        try testing.expectEqual(2, list.len);
        try testing.expectEqual(@as(?bool, null), list[0].primary);
        try testing.expectEqualStrings("", list[1].name);
        try testing.expectEqual(@as(f32, 1), list[1].scale); // no size known: 1x
    }
    {
        var o = named_monitors;
        // 80 bytes of Ä: cut at a character, 64 bytes.
        const long = comptime blk: {
            var b: [80]u8 = undefined;
            for (0..40) |i| b[2 * i ..][0..2].* = "\xc3\x84".*;
            break :blk b;
        };
        o.output_names = &.{ "bad\xff", &long };
        o.primary_output = 0; // none made primary
        const f = try Fake.start(o);
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        const list = try listedOutputs(&w);
        defer freeOutputs(list);
        try testing.expectEqualStrings("", list[0].name);
        try testing.expectEqualStrings(long[0..64], list[1].name);
        try testing.expectEqual(@as(?bool, false), list[0].primary);
        try testing.expectEqual(@as(?bool, false), list[1].primary);
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
        try testing.expectError(error.OutOfMemory, w.outputList(failing.allocator()));
    }
    {
        // None made primary, a CRTC whose output isn't known (0): not it.
        var o = named_monitors;
        o.primary_output = 0;
        o.output_mm = &.{.{ 508, 286 }};
        const f = try Fake.start(o);
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        const list = try listedOutputs(&w);
        defer freeOutputs(list);
        try testing.expectEqual(2, list.len);
        try testing.expectEqual(@as(?bool, false), list[1].primary);
    }
    {
        var o = named_monitors;
        o.randr = false;
        const f = try Fake.start(o);
        defer f.stop();
        var w = try mappedOn(f);
        defer w.close();
        try testing.expect(!w.canListOutputs());
    }
}
