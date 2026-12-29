// SPDX-License-Identifier: MIT

//! A top-level Wayland window: finds the compositor's globals, creates a
//! wl_surface with the xdg_toplevel role and runs the configure handshake.
//!
//! Pixels reach the compositor through shared memory (wl_shm): a memfd
//! holding two buffers, so we draw into one while the compositor may still
//! read the other. `frame` hands out a free buffer, `present` attaches and
//! commits it. Wayland shows a surface only once a buffer is committed.
//!
//! HiDPI: `width`/`height` are logical (surface coordinates); frames are
//! drawn in pixels at `scale`. With wp_fractional_scale_v1 + wp_viewporter
//! the buffer is logical × scale (e.g. 1.5) and the viewport maps it back
//! to the logical size; otherwise an integer wl_surface buffer scale.
//!
//! Several windows: `openWindow` makes another toplevel on the same
//! connection, a `Window` of its own (surface, role, buffers, configure,
//! frame callback, events) whose connection, globals and seat are the
//! first window's. The first window reads the socket for all of them and
//! routes each event by object: a surface's to its window, the pointer's
//! to the window it entered (`wl_pointer.enter` names the surface), keys
//! to the one with the keyboard focus (`wl_keyboard.enter`), a drag from
//! another app to the one it entered (`wl_data_device.enter`). The
//! first window may close first (`retire`, #563): its toplevel goes, the
//! connection and seat stay for the others until its `close`.
//!
//! Popups (`syncPopups`): menus, dropdowns and tooltips on surfaces of
//! their own with the xdg_popup role, each a `Window` in the first
//! one's `others` (so events route to it as to another toplevel) with a
//! `role` naming its toplevel. An xdg_positioner says where it goes (an
//! anchor rect, gravity, flip/slide/resize); the compositor's answer
//! (xdg_popup.configure) is its place (`popupPlaces`). Its pointer and
//! keyboard events go to its toplevel's queue, moved to its place
//! there, so the app's frames see one window; crossing between a
//! toplevel and its popups is a motion, not a leave and an enter.
//!
//! Protocols: wayland.xml (wl_display, wl_registry, wl_compositor,
//! wl_surface, wl_shm, wl_shm_pool, wl_buffer), xdg-shell.xml
//! (xdg_wm_base, xdg_surface, xdg_toplevel, xdg_positioner, xdg_popup), fractional-scale-v1.xml,
//! viewporter.xml; input: wl_seat, wl_pointer, wl_keyboard (keymap and
//! key handling in `keyboard.zig`), cursor-shape-v1.

const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.wayland);
const trace = @import("trace.zig");
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");
const data_device = @import("clipboard.zig");
const formats = @import("../formats.zig");
const Clipboard = data_device.Clipboard;
const TextInput = @import("text_input.zig").TextInput;
const Foreign = @import("foreign.zig").Foreign;
const Outputs = @import("outputs.zig").Outputs;
const ForeignWindow = @import("../frame.zig").ForeignWindow;
const event = @import("../event.zig");
const Event = event.Event;
const Cursor = @import("../cursor.zig").Cursor;
const xcursor = @import("xcursor.zig");
const WindowFrame = @import("../frame.zig");
const launch = @import("../launch.zig");
const app_id = @import("../app_id.zig");
const Keyboard = @import("keyboard.zig").Keyboard;
const Bitmap = @import("../../render/Bitmap.zig");
const wall_timer = @import("../wall_timer.zig");
const linux = std.os.linux;

const Window = @This();

/// Highest versions we speak. We bind min(ours, advertised).
pub const compositor_version = 6;
/// xdg_wm_base version asked for.
pub const wm_base_version = 6;
/// wl_shm version asked for.
pub const shm_version = 1;
/// wl_seat (and wl_pointer) version: 5 groups events into frames, 8 adds
/// high-resolution wheel steps (axis_value120).
pub const seat_version = 8;
/// zwlr_layer_shell_v1's version bound: 4 has `on_demand` keyboards.
pub const layer_shell_version = 4;

// ponytail: opcodes written by hand for the handful of messages we use.
// Generate them from the protocol XML once the list gets long.
const display_id = 1;
const op = struct {
    const cursor_shape_manager_destroy = 0;
    const cursor_shape_manager_get_pointer = 1;
    const cursor_shape_device_destroy = 0;
    const cursor_shape_device_set_shape = 1;
    const seat_get_pointer = 0;
    const seat_get_keyboard = 1;
    const seat_get_touch = 2;
    const touch_release = 0; // since v3
    const touch_down = 0; // events from here on
    const touch_up = 1;
    const touch_motion = 2;
    const touch_cancel = 4;
    const gestures_get_swipe = 0;
    const gestures_get_pinch = 1;
    const gestures_release = 2; // since v2
    const tablet_manager_get_seat = 0;
    const tablet_manager_destroy = 1;
    const tablet_seat_destroy = 0;
    const tablet_seat_tablet_added = 0; // events from here on
    const tablet_seat_tool_added = 1;
    const tablet_seat_pad_added = 2;
    const tablet_destroy = 0;
    const tablet_removed = 4; // event
    const tool_destroy = 1;
    const tool_type = 0; // events from here on
    const tool_removed = 5;
    const tool_proximity_in = 6;
    const tool_proximity_out = 7;
    const tool_down = 8;
    const tool_up = 9;
    const tool_motion = 10;
    const tool_pressure = 11;
    const tool_distance = 12;
    const tool_tilt = 13;
    const tool_rotation = 14;
    const tool_slider = 15;
    const tool_button = 17;
    const tool_frame = 18;
    const pad_destroy = 1;
    const gesture_destroy = 0;
    const gesture_begin = 0; // events from here on
    const gesture_update = 1;
    const gesture_end = 2;
    const keyboard_release = 0; // since v3
    const keyboard_keymap = 0; // events from here on
    const keyboard_enter = 1;
    const keyboard_leave = 2;
    const keyboard_key = 3;
    const keyboard_modifiers = 4;
    const keyboard_repeat_info = 5; // since v4
    const seat_release = 3; // since v5
    const seat_capabilities = 0; // event
    const pointer_set_cursor = 0;
    const pointer_release = 1; // since v3
    const pointer_enter = 0; // events from here on
    const pointer_leave = 1;
    const pointer_motion = 2;
    const pointer_button = 3;
    const pointer_axis = 4;
    const pointer_frame = 5;
    const pointer_axis_source = 6;
    const pointer_axis_discrete = 8; // v5-7; v8 sends axis_value120
    const pointer_axis_value120 = 9;
    const display_sync = 0;
    const display_get_registry = 1;
    const display_error = 0; // event
    const registry_bind = 0;
    const registry_global = 0; // event
    const registry_global_remove = 1; // event
    const layer_shell_get_layer_surface = 0;
    const layer_surface_set_size = 0;
    const layer_surface_set_anchor = 1;
    const layer_surface_set_exclusive_zone = 2;
    const layer_surface_set_margin = 3;
    const layer_surface_set_keyboard_interactivity = 4;
    const layer_surface_ack_configure = 6;
    const layer_surface_destroy = 7;
    const layer_surface_configure = 0; // event
    const layer_surface_closed = 1; // event
    const lock_manager_lock = 1;
    const lock_destroy = 0;
    const lock_get_lock_surface = 1;
    const lock_unlock_and_destroy = 2;
    const lock_locked = 0; // event
    const lock_finished = 1; // event
    const lock_surface_destroy = 0;
    const lock_surface_ack_configure = 1;
    const lock_surface_configure = 0; // event
    const callback_done = 0; // event
    const compositor_create_surface = 0;
    const surface_destroy = 0;
    const surface_attach = 1;
    const surface_damage = 2;
    const surface_frame = 3;
    const surface_set_buffer_scale = 8;
    const surface_preferred_buffer_scale = 2; // event, wl_compositor v6
    const fractional_manager_destroy = 0;
    const fractional_manager_get_fractional_scale = 1;
    const fractional_destroy = 0;
    const fractional_preferred_scale = 0; // event
    const viewporter_destroy = 0;
    const viewporter_get_viewport = 1;
    const viewport_destroy = 0;
    const viewport_set_destination = 2;
    const surface_commit = 6;
    const surface_damage_buffer = 9; // since wl_compositor v4
    const shm_create_pool = 0;
    const shm_pool_create_buffer = 0;
    const shm_pool_destroy = 1;
    const buffer_destroy = 0;
    const buffer_release = 0; // event
    const wm_base_destroy = 0;
    const wm_base_get_xdg_surface = 2;
    const wm_base_pong = 3;
    const wm_base_ping = 0; // event
    const wm_base_create_positioner = 1;
    const positioner_destroy = 0;
    const positioner_set_size = 1;
    const positioner_set_anchor_rect = 2;
    const positioner_set_anchor = 3;
    const positioner_set_gravity = 4;
    const positioner_set_constraint_adjustment = 5;
    const positioner_set_offset = 6;
    const positioner_set_reactive = 7; // since v3
    const popup_destroy = 0;
    const popup_grab = 1;
    const popup_reposition = 2; // since v3
    const popup_configure = 0; // events from here on
    const popup_done = 1;
    const xdg_surface_destroy = 0;
    const xdg_surface_get_toplevel = 1;
    const xdg_surface_get_popup = 2;
    const xdg_surface_set_window_geometry = 3;
    const xdg_surface_ack_configure = 4;
    const xdg_surface_configure = 0; // event
    const toplevel_destroy = 0;
    const toplevel_set_parent = 1;
    const toplevel_set_title = 2;
    const toplevel_set_app_id = 3;
    const toplevel_show_window_menu = 4;
    const toplevel_move = 5;
    const toplevel_resize = 6;
    const toplevel_set_max_size = 7;
    const toplevel_set_min_size = 8;
    const toplevel_set_maximized = 9;
    const toplevel_unset_maximized = 10;
    const toplevel_set_fullscreen = 11;
    const toplevel_unset_fullscreen = 12;
    const toplevel_set_minimized = 13;
    const toplevel_configure = 0; // event
    const toplevel_close = 1; // event
    const toplevel_wm_capabilities = 3; // event, since v5
    /// xdg_toplevel.state values (in configure's `states` array).
    const state_maximized = 1;
    const state_fullscreen = 2;
    const state_activated = 4;
    const state_tiled_left = 5;
    const state_tiled_right = 6;
    const state_tiled_top = 7;
    const state_tiled_bottom = 8;
    /// xdg_toplevel.wm_capabilities values.
    const capability_window_menu = 1;
    const capability_maximize = 2;
    const capability_fullscreen = 3;
    const capability_minimize = 4;
    const activation_destroy = 0;
    const activation_get_token = 1;
    const activation_activate = 2;
    const token_set_serial = 0;
    const token_set_app_id = 1;
    const token_set_surface = 2;
    const token_commit = 3;
    const token_destroy = 4;
    const token_done = 0; // event
    // zxdg_exporter_v2 / zxdg_exported_v2 (xdg-foreign-unstable-v2)
    const exporter_destroy = 0;
    const exporter_export_toplevel = 1;
    const exported_destroy = 0;
    const exported_handle = 0; // event
    // xdg_wm_dialog_v1 / xdg_dialog_v1 (xdg-dialog-v1, staging)
    const wm_dialog_destroy = 0;
    const wm_dialog_get_xdg_dialog = 1;
    const dialog_destroy = 0;
    const dialog_set_modal = 1;
    const dialog_unset_modal = 2;
    const decoration_manager_destroy = 0;
    const decoration_manager_get_toplevel_decoration = 1;
    const decoration_destroy = 0;
    const decoration_set_mode = 1;
    const decoration_configure = 0; // event
    const decoration_client_side = 1;
    const decoration_server_side = 2;
};

conn: Connection,
registry: u32,
compositor: u32 = 0,
/// Bound wl_compositor version; damage_buffer needs 4.
compositor_bound: u32 = 0,
wm_base: u32 = 0,
shm: u32 = 0,
fractional_manager: u32 = 0,
viewporter: u32 = 0,
fractional: u32 = 0,
viewport: u32 = 0,
surface: u32 = 0,
xdg_surface: u32 = 0,
toplevel: u32 = 0,

/// Window size in logical pixels (surface coordinates), from the last
/// configure; `Buffer` has the buffer size in physical pixels. A configure of 0 means
/// "you choose": the restore size (`setSize`, else the default), within `limits`.
width: i32 = 0,
height: i32 = 0,
/// The size to go back to when not maximized, fullscreen or tiled
/// (logical pixels): the last such configure's, or the app's (`setSize`).
/// Used when a configure leaves the size to the app (0); saved by
/// `zui.WindowState`.
restore_width: i32 = default_width,
restore_height: i32 = default_height,
/// The size limits the app set (`setLimits`).
limits: WindowFrame.Limits = .{},
/// Size from xdg_toplevel.configure, applied at xdg_surface.configure.
pending_width: i32 = 0,
pending_height: i32 = 0,
pending_activated: bool = false,
/// The compositor says the window is active (has focus): its last
/// configure listed xdg_toplevel's `activated` state.
activated: bool = false,
/// Maximized, fullscreen, tiled sides: from the last configure.
state: WindowFrame.State = .{},
pending_state: WindowFrame.State = .{},
/// Window controls the compositor supports (xdg_toplevel.wm_capabilities).
capabilities: WindowFrame.Capabilities = .{},
/// Who draws the title bar and borders: the compositor when it offers
/// xdg-decoration and agrees (`setDecorations`), else the app.
decorations: WindowFrame.Decorations = .client,
pending_decorations: WindowFrame.Decorations = .client,
decoration_manager: u32 = 0,
/// zxdg_toplevel_decoration_v1 of the toplevel.
decoration: u32 = 0,
/// xdg_activation_v1, when the compositor has it (`activate`).
activation: u32 = 0,
/// zxdg_exporter_v2, when the compositor has it (`exportHandle`; the
/// first window's, shared).
exporter: u32 = 0,
/// This window's zxdg_exported_v2 once asked for; its handle when it came.
exported: u32 = 0,
handle_buf: [max_handle]u8 = undefined,
handle_len: usize = 0,
/// xdg_wm_dialog_v1, when the compositor has it (`setDialog`; the first
/// window's, shared).
wm_dialog: u32 = 0,
/// This window's xdg_dialog_v1 once it was made a dialog.
dialog: u32 = 0,

/// Preferred scale in 120ths (120 = 1.0, 180 = 1.5), from
/// wp_fractional_scale_v1 or 120 × wl_surface.preferred_buffer_scale.
scale120: u32 = 120,
/// What the surface was last committed with, to send changes only.
committed_scale120: u32 = 120,
/// A configure was acked and no commit has followed yet.
configure_uncommitted: bool = false,
committed_width: i32 = 0,
committed_height: i32 = 0,

pool: Pool = .{},
buffers: [2]ShmBuffer = .{ .{}, .{} },
/// Set once the compositor sent xdg_surface.configure and we acked it.
configured: bool = false,
// ponytail: the first seat only; multi-seat setups are rare on desktops.
seat: u32 = 0,
/// Other fds `wait` watches (the debug server's, the accessibility
/// bus's, the session bus's for the portals): one readable ends the wait. -1 for none. `Ui.run` fills them.
watch_fds: [max_watched]linux.fd_t = @splat(-1),
/// The wall-clock timer (`setWallTimer`: `Frame.redrawAt`), a timerfd
/// `wait` watches too; the first window's.
wall: wall_timer.Timer = .{},
/// The app's own fds (`Ui.sources`, core/Sources.zig), with what each
/// is waited for (POLLIN, POLLOUT): the first `app_fds_len` count; one
/// ready ends the wait. `Ui.run` fills them.
app_fds: [max_app_fds]linux.pollfd = undefined,
app_fds_len: usize = 0,
/// The frame loop's wake fd (`Ui.wake`, core/wake.zig): readable when
/// another thread asked for a frame; ends the wait. -1 for none.
wake_fd: linux.fd_t = -1,
/// Copy and paste (`setClipboard`, `readClipboard`).
clipboard: Clipboard,
/// The primary selection (`setPrimary`, `readPrimary`).
primary: Clipboard,
/// Input methods (`setTextInput`; text and preedit events).
text_input: TextInput = .{},
/// Other clients' windows (`watchForeign`, foreign.zig); the first
/// window's.
foreign: Foreign = .{},
/// The window-list globals, kept unbound until a frame asks
/// (`watchForeign`): wlr's manager, else ext's list.
foreign_manager: ?Global = null,
foreign_list: ?Global = null,
/// zxdg_output_manager_v1, kept unbound until a frame lists the outputs
/// (`watchOutputs`, #924).
// ponytail: these globals are copied once at open: a manager announced
// later (a compositor restarting its xdg-output or window-list support)
// is never used. Take them in the registry's late `global` when one does.
xdg_output_global: ?Global = null,
/// Serial of the latest key or button press: setting the selection needs
/// one, to show the user asked for it.
input_serial: u32 = 0,
/// The window `input_serial` came on (review of #1040: a touch on one
/// window may leave the keyboard on another); null for the first.
input_on: ?*Window = null,
/// Serial of the latest button press: a drag out starts from it.
press_serial: u32 = 0,
/// Bound wl_seat version (wl_pointer has the same).
seat_bound: u32 = 0,
pointer: u32 = 0,
keyboard: u32 = 0,
/// The seat's wl_touch, 0 without a touchscreen.
touch: u32 = 0,
/// zwp_pointer_gestures_v1, and its swipe and pinch gestures of the
/// pointer; 0 without them.
gestures: u32 = 0,
swipe: u32 = 0,
pinch: u32 = 0,
/// Bound zwp_pointer_gestures_v1 version.
gestures_bound: u32 = 0,
/// zwp_tablet_manager_v2 and the seat's tablet seat; 0 without them.
tablet_manager: u32 = 0,
tablet_seat: u32 = 0,
/// Of the first window: the tablets and the tools the tablet seat
/// announced (0: a free slot).
tablets: [max_tablets]u32 = @splat(0),
tools: [max_tools]PenTool = @splat(.{}),
/// The keyboard released last, whose events may still arrive.
dropped_keyboard: u32 = 0,
/// Keymap, modifiers, focus and repeat of the keyboard.
keys: Keyboard,
/// Whether the window has keyboard focus (enter, no leave since).
keyboard_focus: bool = false,
cursor_shape_manager: u32 = 0,
/// Bound wp_cursor_shape_manager_v1 version (2 adds dnd_ask, all_resize).
cursor_shape_bound: u32 = 0,
/// wp_cursor_shape_device_v1 of the pointer.
cursor_device: u32 = 0,
/// The cursor the app wants (`setCursor`).
cursor: Cursor = .default,
/// Serial of the latest pointer enter; set_shape must quote it.
enter_serial: u32 = 0,
/// Shape value last sent since that enter; 0 = none yet.
cursor_sent: u32 = 0,
/// Without cursor-shape-v1: where the cursor theme is (`setCursorEnv`;
/// its strings in `cursor_env_mem`, ours).
cursor_env: xcursor.Env = .{},
cursor_env_mem: []u8 = &.{},
/// `TZ`, `TZDIR`, `DBUS_SYSTEM_BUS_ADDRESS`, `LC_ALL`, `LC_MESSAGES`,
/// `LANG`, `ZUI_DEBUG` and `XDG_RUNTIME_DIR` as `openFromEnv` found them
/// (copies, ours), for the local zone `Ui.run` reads and follows, the
/// locale it reads and the debug server it starts (#944) (`zoneEnv`);
/// null when opened by `open`.
zone_env: ?std.process.Environ.Map = null,
/// The cursor surface the theme's images go on, and the buffer on it.
cursor_surface: u32 = 0,
cursor_buffer: u32 = 0,
/// Theme images loaded so far, per shape, at `cursor_scale`.
cursor_images: std.EnumArray(Cursor, CursorSlot) = .initFill(.untried),
cursor_scale: u32 = 0,
/// Pointer position in logical units (scaled when an event is queued,
/// so a scale change between motion and a click is honored).
pointer_x: f32 = 0,
pointer_y: f32 = 0,
/// Between pointer enter and leave.
pointer_inside: bool = false,
/// Axis events of the current pointer frame, sent as one scroll event.
scroll: Event.Scroll = .{ .x = 0, .y = 0 },
scroll_pending: bool = false,

/// Input and window events not handled yet (`nextEvent`).
events: event.Queue = .{},
/// Size of the last resize event queued.
reported_size: Event.Size = .{ .width = 0, .height = 0, .scale = 0 },

/// The window this one was opened from (`openWindow`): the connection,
/// the seat and its input are that one's; null for the first.
parent: ?*Window = null,
/// The windows opened from this one and not closed yet.
others: std.ArrayList(*Window) = .empty,
/// Its first window closed before it: `close` frees it alone.
orphaned: bool = false,
/// The first window's own toplevel closed while others stay (`retire`).
retired: bool = false,
/// The compositor's outputs (outputs.zig), the first window's: bound
/// once layer shell or a session lock is offered, or a frame lists
/// them (`watchOutputs`).
outputs: Outputs = .{},
/// zwlr_layer_shell_v1 (#807), the first window's, and its version.
layer_shell: u32 = 0,
layer_shell_bound: u32 = 0,
/// This window's layer surface, if it is one (`openLayer`).
layer_surface: u32 = 0,
/// The compositor ended this surface for good (a layer surface's
/// `closed`): a `close` event queued, nothing drawn after.
gone: bool = false,
/// ext_session_lock_manager_v1 (#808), the session's lock and what it
/// is at: the first window's.
lock_manager: u32 = 0,
session_lock: u32 = 0,
lock_state: WindowFrame.LockState = .none,
/// `unlock` asked while locking: `destroy` is refused once the
/// compositor sent `locked`, which may be on its way, so the lock waits
/// for its answer (`locked`: unlocked; `finished`: destroyed).
lock_withdrawn: bool = false,
/// An unlock sent and not yet known to have reached the compositor:
/// `close` syncs first, or the session may stay locked.
unlock_unsynced: bool = false,
/// This window's ext_session_lock_surface_v1, if it is one
/// (`openLockSurface`), and the output it covers.
lock_surface: u32 = 0,
lock_output: u32 = 0,
/// The xdg_activation_token_v1 `raise` waits on, 0 for none.
raise_token: u32 = 0,
/// #1040: tokens asked for other processes (`launchToken`), each its
/// xdg_activation_token_v1 and the app's request id; the first window's.
launch_pending: [launch.max_pending]struct { obj: u32, request: u32 } = undefined,
launch_n: usize = 0,
/// Their answers, for `takeLaunchToken`.
launch_answers: launch.Answers = .{},
/// Of the first window: the window the pointer is over, the one with
/// the keyboard focus, and the one a drag from another app last entered
/// (this one or another); null for none.
pointer_on: ?*Window = null,
keyboard_on: ?*Window = null,
drag_on: ?*Window = null,
/// Of the first window: the fingers down, each with the window it
/// touched (null: a free slot) and where it last was there.
touches: [max_touches]TouchPoint = @splat(.{}),
/// Of the first window: the window a touchpad gesture began on, and
/// its fingers and pinch scale so far; null when none goes on.
gesture_on: ?*Window = null,
gesture_kind: Event.Gesture.Kind = .swipe,
gesture_fingers: u32 = 0,
gesture_scale: f32 = 1,
/// Of the first window: the window our drag out started from, for its
/// end; null once that window closes.
drag_from: ?*Window = null,
/// The app id set (`setAppId`), sent for windows opened later too.
app_id_buf: [app_id.max_len]u8 = undefined,
app_id_len: usize = 0,

/// Id of the wl_callback of an in-flight roundtrip, 0 if none.
sync_callback: u32 = 0,
/// Id of the pending frame callback, 0 if none. The compositor fires it
/// when it is a good time to draw the next frame (vsync, and never while
/// the window is hidden).
frame_callback: u32 = 0,

/// Bumped when one of this window's popups is placed or done
/// (`syncPopups`): the app's next frame should hear it.
popup_changes: u32 = 0,
/// Set when this `Window` is a popup (`syncPopups`): an xdg_popup of
/// a toplevel, drawn by that one's frames.
role: ?PopupRole = null,
xdg_popup: u32 = 0,
/// Bound xdg_wm_base version: popups need 3 (reposition).
wm_base_bound: u32 = 0,
/// Of the first window: where the surface the pointer is over sits in
/// the window it belongs to (a popup's place; 0 for a toplevel), in
/// logical pixels.
pointer_dx: f32 = 0,
pointer_dy: f32 = 0,
/// Of the first window: the window the pointer and the keyboard focus
/// just left, told only if they don't come right back to another of its
/// surfaces (a popup of it, or it from one): crossing between a window
/// and its popups is no leave.
pointer_leaving: ?*Window = null,
keyboard_leaving: ?*Window = null,
/// The surfaces they left.
pointer_left: u32 = 0,
keyboard_left: u32 = 0,

/// `SystemResources`: the system refused a resource other than memory
/// for the buffer pool (a file descriptor limit, say).
pub const Error = Connection.Error || error{ MissingGlobal, ProtocolError, Truncated, OutOfMemory, SystemResources };

/// A shape's theme image: not looked for yet, looked for and missing,
/// or loaded.
const CursorSlot = union(enum) { untried, missing, image: xcursor.Loaded };

/// What a popup `Window` is: whose, opened from what, as asked, and where
/// the compositor put it.
const PopupRole = struct {
    /// The toplevel whose frames draw it and hear its input.
    owner: *Window,
    /// The popup it opens from (a submenu's menu); null: `owner`.
    over: ?*Window,
    /// As the app last asked (`syncPopups`).
    ask: WindowFrame.Popup,
    /// What was last sent to the compositor, in logical pixels.
    sent: Positioned,
    /// Its box from the last configure, relative to `over`'s (or the
    /// window's), logical; and the one waiting for xdg_surface.configure.
    box: [4]i32 = @splat(0),
    pending: [4]i32 = @splat(0),
    /// The compositor closed it (xdg_popup.popup_done).
    done: bool = false,
    /// xdg_popup.grab was sent for it: a grab asked for but not sent (no
    /// press yet, or off the end of the chain) isn't in the grab chain.
    grabbed: bool = false,
    /// A buffer was committed: popups may open from it.
    mapped: bool = false,
    /// The last xdg_popup.reposition's token.
    token: u32 = 0,
};

/// A popup's placement as the compositor gets it (logical pixels).
const Positioned = struct {
    anchor: [4]i32,
    size: [2]i32,
    side: WindowFrame.Side,
    gap: i32,
    margin: i32,
    end: bool = false,
};

/// Shared memory holding both buffers at the current window size.
pub const Pool = struct {
    id: u32 = 0,
    mem: []align(std.heap.page_size_min) u8 = &.{},
    width: i32 = 0,
    height: i32 = 0,
};

/// One of the two shared memory buffers frames are drawn into.
pub const ShmBuffer = struct {
    id: u32 = 0,
    /// Byte offset of this buffer in the pool.
    offset: usize = 0,
    /// Attached and committed; the compositor may read it until release.
    busy: bool = false,
};

/// A buffer to draw the next frame into. Pixels are ARGB8888: one u32
/// per pixel, 0xAARRGGBB, premultiplied alpha, rows `stride` pixels apart.
pub const Buffer = struct {
    pixels: []u32,
    /// Size in pixels: the logical window size times `scale`.
    width: i32,
    height: i32,
    /// Pixels per logical unit. Draw logical coordinates multiplied by it.
    scale: f32,
    stride: usize,
    /// Index into `Window.buffers`.
    buffer: u1,
};

/// Largest buffer side in pixels: sizes and scales from the compositor
/// are clamped so two ARGB buffers of this size still fit the i32 pool
/// size wl_shm takes.
pub const max_pixels = 16383;
comptime {
    std.debug.assert(2 * max_pixels * max_pixels * 4 <= std.math.maxInt(i32));
}

/// Scales outside 1/4x to 8x (in 120ths) are clamped.
fn clampScale(scale120: u64) u32 {
    return @intCast(std.math.clamp(scale120, 30, 960));
}

/// Width a window opens at until the compositor says (logical pixels).
pub const default_width = 800;
/// Height a window opens at until the compositor says (logical pixels).
pub const default_height = 600;

/// What `open` and `openFromEnv` say about why they failed, beyond the
/// error.
pub const Diagnostics = struct {
    /// With `MissingGlobal`: the interface the compositor lacks, such as
    /// "xdg_wm_base".
    missing_global: ?[]const u8 = null,
};

/// Opens a window titled `title` on the compositor the environment names:
/// `$WAYLAND_DISPLAY` in `$XDG_RUNTIME_DIR`, as every Wayland client
/// finds it; an absolute `$WAYLAND_DISPLAY` is the socket's path itself. `env` is the process's
/// (`std.process.Init.environ_map`). `diag`, if given, says more about
/// a failure (`Diagnostics`). Fails with:
/// - `NoDisplay`: no `$XDG_RUNTIME_DIR` for a relative name, or no
///   `$WAYLAND_DISPLAY` and nothing at "wayland-0", the name libwayland
///   tries then: not in a Wayland session (an X11 one, a TTY, SSH);
/// - `ConnectionRefused`: no socket at that path, or nothing listening
///   on it (refused or reset): the compositor isn't running there;
/// - `AccessDenied`: a socket the app may not open (another user's
///   session, an app run with sudo or su); not logged;
/// - `NameTooLong`: a path too long for a socket;
/// - `MissingGlobal`: the compositor lacks a global zui needs
///   (`wl_compositor`, `wl_shm`, `xdg_wm_base`), named in
///   `diag.missing_global` and logged;
/// - else as `open`.
pub fn openFromEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, diag: ?*Diagnostics) EnvError!Window {
    return fromEnv(gpa, env, title, diag);
}

/// `openFromEnv`, or with no `title` `connectFromEnv`.
fn fromEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, title: ?[]const u8, diag: ?*Diagnostics) EnvError!Window {
    var buf: [108]u8 = undefined;
    const display = env.get("WAYLAND_DISPLAY");
    const path = try Connection.socketPath(&buf, env.get("XDG_RUNTIME_DIR"), display);
    const conn = Connection.connect(path) catch |e| return if (e == error.ConnectionRefused and display == null) error.NoDisplay else e;
    var w = try openWith(gpa, conn, title, diag);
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
    for ([_][]const u8{ "TZ", "TZDIR", "DBUS_SYSTEM_BUS_ADDRESS", "LC_ALL", "LC_MESSAGES", "LANG", "ZUI_DEBUG", "XDG_RUNTIME_DIR" }) |k| if (env.get(k)) |v| try w.zone_env.?.put(k, v);
    return w;
}

/// What `openFromEnv` and `connectFromEnv` fail with.
pub const EnvError = Error || error{ NoDisplay, NameTooLong, ConnectionRefused, AccessDenied };

/// `openFromEnv` with no toplevel (#925): connected to the compositor
/// the environment names as `connect` is, for an app of layer surfaces
/// or a session lock alone. Fails as `openFromEnv`.
pub fn connectFromEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, diag: ?*Diagnostics) EnvError!Window {
    return fromEnv(gpa, env, null, diag);
}

/// `open` with no toplevel, ever (#925): the connection, the globals
/// and the seat, the first window retired from the start (`retired`:
/// no surface of its own, nothing routed to it). Layer surfaces
/// (`openLayer`) and lock surfaces (`lock`, `openLockSurface`) are made
/// on it; `Ui.run` builds no main window for it. `xdg_wm_base` is
/// still needed (`MissingGlobal`), as for popups.
pub fn connect(gpa: std.mem.Allocator, conn: Connection, diag: ?*Diagnostics) Error!Window {
    return openWith(gpa, conn, null, diag);
}

/// The environment the local zone is read from (`Ui.run`, when the app
/// hasn't read it with `Ui.loadLocalZone`) and the system bus it is
/// followed on: `openFromEnv`'s `TZ`, `TZDIR` and
/// `DBUS_SYSTEM_BUS_ADDRESS`; also the locale's and the debug server's
/// (#944: `ZUI_DEBUG`, `XDG_RUNTIME_DIR`); null when opened by `open`.
pub fn zoneEnv(w: *const Window) ?*const std.process.Environ.Map {
    return if (w.zone_env) |*m| m else null;
}

/// Arms the wall-clock timer for `at` (ns since 1970), or disarms it
/// (null): `wait` wakes then, or when the clock is set. False when it
/// can't be armed (no timerfd).
pub fn setWallTimer(self: *Window, at: ?i96) bool {
    return self.root().wall.arm(at);
}

/// What the wall-clock timer says (`wall_timer.Timer.take`).
pub fn takeWallTimer(self: *Window) wall_timer.Wake {
    return self.root().wall.take();
}

/// Creates a top-level window on `conn`, which it takes ownership of
/// (closed by `close`, or here on error). Returns after the first
/// configure has been acked, so `width`/`height` are known.
/// `MissingGlobal` when the compositor lacks `wl_compositor`, `wl_shm`
/// or `xdg_wm_base`, named in `diag.missing_global` if `diag` is given.
pub fn open(gpa: std.mem.Allocator, conn: Connection, title: []const u8, diag: ?*Diagnostics) Error!Window {
    return openWith(gpa, conn, title, diag);
}

/// `open`, or with no `title` `connect`.
fn openWith(gpa: std.mem.Allocator, conn: Connection, title: ?[]const u8, diag: ?*Diagnostics) Error!Window {
    var w: Window = .{ .conn = conn, .registry = 0, .keys = .init(gpa), .clipboard = .init(gpa, .clipboard), .primary = .init(gpa, .primary) };
    errdefer w.link().close();
    errdefer w.keys.deinit();
    const c = w.link();

    // Globals: the registry announces them, the roundtrip waits until it
    // has announced all of them (global events are handled in `handle`).
    var globals: Globals = .{};
    w.registry = try c.newObject(.wl_registry);
    try c.request(display_id, op.display_get_registry, .{w.registry});
    try w.roundtrip(&globals);
    const comp = globals.compositor orelse return missing(diag, "wl_compositor");
    const wm = globals.wm_base orelse return missing(diag, "xdg_wm_base");
    const shm = globals.shm orelse return missing(diag, "wl_shm");

    w.compositor = try w.bind(comp, "wl_compositor", compositor_version);
    w.compositor_bound = @min(comp.version, compositor_version);
    w.wm_base = try w.bind(wm, "xdg_wm_base", wm_base_version);
    w.wm_base_bound = @min(wm.version, wm_base_version);
    w.shm = try w.bind(shm, "wl_shm", shm_version);
    // Fractional scaling needs both; without them we fall back to integer.
    if (globals.fractional_manager != null and globals.viewporter != null) {
        w.fractional_manager = try w.bind(globals.fractional_manager.?, "wp_fractional_scale_manager_v1", 1);
        w.viewporter = try w.bind(globals.viewporter.?, "wp_viewporter", 1);
    }

    // Input: the seat says what devices it has (capabilities event).
    if (globals.seat) |g| {
        w.seat = try w.bind(g, "wl_seat", seat_version);
        w.seat_bound = @min(g.version, seat_version);
    }
    if (globals.tablet_manager) |g| if (w.seat != 0) {
        w.tablet_manager = try w.bind(g, "zwp_tablet_manager_v2", 1);
        w.tablet_seat = try c.newObject(.zwp_tablet_seat_v2);
        try c.request(w.tablet_manager, op.tablet_manager_get_seat, .{ w.tablet_seat, w.seat });
    };
    if (globals.pointer_gestures) |g| if (w.seat != 0) {
        w.gestures = try w.bind(g, "zwp_pointer_gestures_v1", gestures_version);
        w.gestures_bound = @min(g.version, gestures_version);
    };
    if (globals.cursor_shape_manager) |g| {
        w.cursor_shape_manager = try w.bind(g, "wp_cursor_shape_manager_v1", 2);
        w.cursor_shape_bound = @min(g.version, 2);
    }
    if (globals.data_device_manager) |g| if (w.seat != 0) {
        const manager = try w.bind(g, "wl_data_device_manager", data_device.version);
        try w.clipboard.start(c, manager, @min(g.version, data_device.version), w.seat);
    };
    if (globals.primary_manager) |g| {
        if (w.seat != 0) {
            const manager = try w.bind(g, "zwp_primary_selection_device_manager_v1", data_device.primary_version);
            try w.primary.start(c, manager, data_device.primary_version, w.seat);
        }
    } else {
        log.info("no zwp_primary_selection_device_manager_v1: selected text pastes only in this window", .{});
    }
    if (globals.text_input_manager) |g| if (w.seat != 0) {
        const manager = try w.bind(g, "zwp_text_input_manager_v3", 1);
        try w.text_input.start(c, manager, w.seat);
    };

    if (globals.activation) |g| w.activation = try w.bind(g, "xdg_activation_v1", 1);
    if (globals.exporter) |g| w.exporter = try w.bind(g, "zxdg_exporter_v2", 1);
    if (globals.wm_dialog) |g| w.wm_dialog = try w.bind(g, "xdg_wm_dialog_v1", 1);
    if (globals.layer_shell) |g| {
        w.layer_shell = try w.bind(g, "zwlr_layer_shell_v1", layer_shell_version);
        w.layer_shell_bound = @min(g.version, layer_shell_version);
    }
    // Outputs only for what is placed on one: their names in by a
    // roundtrip.
    if (globals.lock_manager) |g| w.lock_manager = try w.bind(g, "ext_session_lock_manager_v1", 1);
    if (w.layer_shell != 0 or w.lock_manager != 0) {
        try w.outputs.bindAll(c, w.registry);
        try w.roundtrip(&globals);
    }
    // Not bound until a frame asks: the list sends every window's title.
    w.foreign_manager = globals.foreign_manager;
    w.foreign_list = globals.foreign_list;
    w.xdg_output_global = globals.xdg_output_manager;

    if (w.fractional_manager == 0 and w.compositor_bound < 6) {
        log.info("no fractional scale nor wl_compositor v6 (bound v{d}): drawing at scale 1", .{w.compositor_bound});
    }

    const t = title orelse {
        // No toplevel (#925): retired from the start; the decoration
        // manager bound for toplevels `openWindow` makes later.
        if (globals.decoration_manager) |g| w.decoration_manager = try w.bind(g, "zxdg_decoration_manager_v1", 1);
        w.retired = true;
        return w;
    };
    try w.createToplevel(t, globals.decoration_manager);
    while (!w.configured) try w.dispatchWith(&globals);
    return w;
}

/// Gives the window its surface with the xdg_toplevel role, titled
/// `title`, and commits it: the compositor answers with a configure.
/// `decoration_global`: the decoration manager to bind first (the first
/// window); the others use the bound one.
fn createToplevel(w: *Window, title: []const u8, decoration_global: ?Global) Error!void {
    const c = w.link();
    // A wl_surface becomes a window by getting the xdg_toplevel role.
    try w.createSurface();
    w.xdg_surface = try c.newObject(.xdg_surface);
    try c.request(w.wm_base, op.wm_base_get_xdg_surface, .{ w.xdg_surface, w.surface });
    w.toplevel = try c.newObject(.xdg_toplevel);
    try c.request(w.xdg_surface, op.xdg_surface_get_toplevel, .{w.toplevel});
    try c.request(w.toplevel, op.toplevel_set_title, .{title});
    const first = w.root();
    if (first.app_id_len > 0) try c.request(w.toplevel, op.toplevel_set_app_id, .{first.app_id_buf[0..first.app_id_len]});
    // Exported as it is made (xdg-foreign): the handle comes back with
    // the first configure, so portal dialogs the first frame asks for
    // name their parent.
    _ = try w.exportHandle();
    // Server-side decorations when the compositor offers them, asked
    // before the first commit; it says what it picked in a configure.
    if (decoration_global) |g| w.decoration_manager = try w.bind(g, "zxdg_decoration_manager_v1", 1);
    if (w.decoration_manager != 0) {
        w.decoration = try c.newObject(.zxdg_toplevel_decoration_v1);
        try c.request(w.decoration_manager, op.decoration_manager_get_toplevel_decoration, .{ w.decoration, w.toplevel });
        try c.request(w.decoration, op.decoration_set_mode, .{@as(u32, op.decoration_server_side)});
    }
    // Size limits are double-buffered: they apply with this commit.
    if (!std.meta.eql(w.limits, WindowFrame.Limits{})) {
        try c.request(w.toplevel, op.toplevel_set_min_size, .{ w.limits.min_width, w.limits.min_height });
        try c.request(w.toplevel, op.toplevel_set_max_size, .{ w.limits.max_width, w.limits.max_height });
    }
    // Committing without a buffer asks the compositor for a configure.
    try c.request(w.surface, op.surface_commit, .{});
}

/// The window's wl_surface, with its fractional scale and viewport.
fn createSurface(w: *Window) Error!void {
    const c = w.link();
    w.surface = try c.newObject(.wl_surface);
    try c.request(w.compositor, op.compositor_create_surface, .{w.surface});
    if (w.fractional_manager != 0) {
        w.fractional = try c.newObject(.wp_fractional_scale_v1);
        try c.request(w.fractional_manager, op.fractional_manager_get_fractional_scale, .{ w.fractional, w.surface });
        w.viewport = try c.newObject(.wp_viewport);
        try c.request(w.viewporter, op.viewporter_get_viewport, .{ w.viewport, w.surface });
    }
}

/// Gives the window's surface the layer role (#807) as `opts` says and
/// commits it: the compositor answers with a configure.
fn createLayer(w: *Window, opts: WindowFrame.Layer) Error!void {
    const c = w.link();
    const first = w.root();
    try w.createSurface();
    var ns: [WindowFrame.Layer.max_namespace]u8 = undefined;
    const ns_len = @import("foreign.zig").keep(&ns, opts.namespace);
    const output: u32 = if (opts.output) |name| first.outputs.find(name) orelse blk: {
        log.info("layer surface: no output named that: the compositor's choice", .{});
        break :blk 0;
    } else 0;
    w.layer_surface = try c.newObject(.zwlr_layer_surface_v1);
    try c.request(first.layer_shell, op.layer_shell_get_layer_surface, .{ w.layer_surface, w.surface, output, @backingInt(opts.layer), ns[0..ns_len] });
    try c.request(w.layer_surface, op.layer_surface_set_size, .{ @as(u32, @intCast(opts.width)), @as(u32, @intCast(opts.height)) });
    try c.request(w.layer_surface, op.layer_surface_set_anchor, .{@as(u32, @as(u4, @bitCast(opts.anchor)))});
    try c.request(w.layer_surface, op.layer_surface_set_exclusive_zone, .{opts.exclusive_zone});
    try c.request(w.layer_surface, op.layer_surface_set_margin, .{ opts.margin.top, opts.margin.right, opts.margin.bottom, opts.margin.left });
    var keyboard = opts.keyboard;
    if (keyboard == .on_demand and first.layer_shell_bound < 4) {
        log.info("layer shell v{d}: no on-demand keyboard, none", .{first.layer_shell_bound});
        keyboard = .none;
    }
    try c.request(w.layer_surface, op.layer_surface_set_keyboard_interactivity, .{@backingInt(keyboard)});
    try c.request(w.surface, op.surface_commit, .{});
}

/// Destroys the window's surface and what is on it: its buffers, its
/// role. The connection and the seat stay.
fn destroyToplevel(w: *Window) void {
    const c = w.link();
    w.destroyPool();
    // Best effort: the compositor may already be gone.
    if (w.viewport != 0) c.request(w.viewport, op.viewport_destroy, .{}) catch {};
    if (w.fractional != 0) c.request(w.fractional, op.fractional_destroy, .{}) catch {};
    if (w.decoration != 0) c.request(w.decoration, op.decoration_destroy, .{}) catch {};
    if (w.exported != 0) c.request(w.exported, op.exported_destroy, .{}) catch {};
    if (w.raise_token != 0) c.request(w.raise_token, op.token_destroy, .{}) catch {};
    w.raise_token = 0;
    // Review of #1040: each one still asked answered none, not lost
    // (a retired first window's others keep running).
    for (w.launch_pending[0..w.launch_n]) |p| {
        c.request(p.obj, op.token_destroy, .{}) catch {};
        _ = w.launch_answers.push(.{ .request = p.request, .token = null });
    }
    w.launch_n = 0;
    if (w.dialog != 0) c.request(w.dialog, op.dialog_destroy, .{}) catch {};
    if (w.toplevel != 0) c.request(w.toplevel, op.toplevel_destroy, .{}) catch {};
    if (w.xdg_popup != 0) c.request(w.xdg_popup, op.popup_destroy, .{}) catch {};
    if (w.xdg_surface != 0) c.request(w.xdg_surface, op.xdg_surface_destroy, .{}) catch {};
    // After `closed` too: the protocol asks for it.
    // Role objects before their wl_surface (defunct_role_object).
    if (w.layer_surface != 0) c.request(w.layer_surface, op.layer_surface_destroy, .{}) catch {};
    if (w.lock_surface != 0) c.request(w.lock_surface, op.lock_surface_destroy, .{}) catch {};
    if (w.surface != 0) c.request(w.surface, op.surface_destroy, .{}) catch {};
    w.layer_surface = 0;
    w.lock_surface = 0;
    w.lock_output = 0;
    w.xdg_popup = 0;
    w.viewport = 0;
    w.fractional = 0;
    w.decoration = 0;
    w.exported = 0;
    w.handle_len = 0;
    w.dialog = 0;
    w.toplevel = 0;
    w.xdg_surface = 0;
    w.surface = 0;
}

/// Opens another window of the app on this one's connection: another
/// wl_surface with the xdg_toplevel role, titled `title`, `width` ×
/// `height` logical pixels where the compositor leaves the size to the
/// app (`setSize`), with the first window's app id. Returns once it is
/// configured, as `open`. Its input comes through the first window's
/// seat, routed to the window the pointer is over or that has the
/// keyboard focus; the first window's `wait` (any window's) waits for
/// all of them; each has its own frames, frame callbacks, configures and
/// close. Close it with `close`, which frees it, before or after the
/// first window's.
pub fn openWindow(self: *Window, title: []const u8, width: i32, height: i32) Error!*Window {
    const w = self.root();
    const o = try w.newOther(width, height);
    errdefer o.close();
    try o.createToplevel(title, null);
    while (!o.configured) try w.dispatch();
    return o;
}

/// Whether the compositor makes layer surfaces (#807): wlroots
/// compositors, KWin, COSMIC; not GNOME.
pub fn canLayer(w: *const Window) bool {
    return w.root().layer_shell != 0;
}

/// Opens a layer surface (#807: a panel, dock, launcher or on-screen
/// display) on this window's connection, as `opts` says, `opts.width` ×
/// `opts.height` logical px (a side of 0 the compositor's, between its
/// anchors). Returns once configured, as `openWindow`; its input
/// through the first window's seat; `activated` while it has the
/// keyboard. The compositor's `closed` makes it `gone`, with a `close`
/// event; `close` destroys it then. `Closed` when the compositor closes
/// it before showing it (no output on). `Unsupported` without the protocol (logged at info),
/// `InvalidLayer` as `Layer.check` says.
pub fn openLayer(self: *Window, opts: WindowFrame.Layer) (Error || error{ Unsupported, InvalidLayer, Closed })!*Window {
    const w = self.root();
    if (w.layer_shell == 0) {
        log.info("no zwlr_layer_shell_v1: no layer surfaces", .{});
        return error.Unsupported;
    }
    try opts.check();
    const o = try w.newOther(if (opts.width > 0) opts.width else w.width, if (opts.height > 0) opts.height else w.height);
    errdefer o.close();
    o.decorations = .server;
    try o.createLayer(opts);
    // Closed before any configure (no output to show it on): no wait.
    while (!o.configured and !o.gone) try w.dispatch();
    if (o.gone) return error.Closed;
    return o;
}

/// Whether the session can be locked (#808: ext-session-lock-v1;
/// sway, Hyprland, niri, KWin, COSMIC; not GNOME).
pub fn canLock(w: *const Window) bool {
    return w.root().lock_manager != 0;
}

/// Where the session lock is: asked, `locked` once the compositor says
/// so, `none` again after `unlock` or when it ended it (`finished`).
pub fn lockState(w: *const Window) WindowFrame.LockState {
    const first = w.root();
    return if (first.lock_withdrawn) .none else first.lock_state;
}

/// Asks the compositor to lock the session (#808): the app then shows a
/// lock surface on every output (`openLockSurface`) until it `unlock`s.
/// Nothing while a lock is asked or held. `Unsupported` without the
/// protocol. The lock outlives the app: one that quits leaves the
/// session locked, as the protocol means it to.
pub fn lock(self: *Window) (Error || error{Unsupported})!void {
    const w = self.root();
    if (w.lock_manager == 0) return error.Unsupported;
    if (w.session_lock != 0) {
        w.lock_withdrawn = false; // asked again before the answer: kept
        return;
    }
    const c = w.link();
    const id = try c.newObject(.ext_session_lock_v1);
    try c.request(w.lock_manager, op.lock_manager_lock, .{id});
    w.session_lock = id;
    w.lock_state = .locking;
}

/// Ends the lock: unlocked if the compositor locked it, else the ask
/// withdrawn. Its lock surfaces end (`gone`, a `close` event each).
pub fn unlock(self: *Window) Error!void {
    const w = self.root();
    if (w.session_lock == 0) return;
    if (w.lock_state != .locked) {
        w.lock_withdrawn = true;
        for (w.others.items) |o| if (o.lock_surface != 0) o.endSurface();
        return;
    }
    try w.link().request(w.session_lock, op.lock_unlock_and_destroy, .{});
    w.unlock_unsynced = true;
    w.endLock();
}

/// The lock object gone: its surfaces end.
fn endLock(w: *Window) void {
    w.session_lock = 0;
    w.lock_withdrawn = false;
    w.lock_state = .none;
    for (w.others.items) |o| if (o.lock_surface != 0) o.endSurface();
}

/// The compositor ended this surface: a `close` event, nothing drawn.
fn endSurface(w: *Window) void {
    if (w.gone) return;
    w.gone = true;
    w.events.push(.close);
}

/// Makes the lock surface of the next output that has none while a lock
/// is asked or held, as the protocol asks of a locking client; it draws
/// once its configure comes (at that output's size). Null when every
/// output has one, or no lock. Its input comes through the first window's seat.
pub fn openLockSurface(self: *Window) Error!?*Window {
    const w = self.root();
    if (w.session_lock == 0 or w.lock_withdrawn) return null;
    const out = for (w.outputs.slice()) |o| {
        if (o.id != 0 and !w.hasLockSurface(o.id)) break o.id;
    } else return null;
    const o = try w.newOther(w.width, w.height);
    errdefer o.close();
    o.decorations = .server;
    try o.createSurface();
    const c = w.link();
    o.lock_surface = try c.newObject(.ext_session_lock_surface_v1);
    o.lock_output = out;
    try c.request(w.session_lock, op.lock_get_lock_surface, .{ o.lock_surface, o.surface, out });
    return o; // not waited for: its configure comes through `wait`
}

fn hasLockSurface(w: *const Window, out: u32) bool {
    // An ended one too, until it's destroyed: never two on an output.
    for (w.others.items) |o| if (o.lock_surface != 0 and o.lock_output == out) return true;
    return false;
}

/// Another window on the first one's connection, its surface still to
/// be made.
fn newOther(w: *Window, width: i32, height: i32) Error!*Window {
    const gpa = w.keys.gpa;
    try w.others.ensureUnusedCapacity(gpa, 1);
    const o = try gpa.create(Window);
    o.* = .{
        .conn = undefined, // the first window's (`link`)
        .registry = w.registry,
        .parent = w,
        .keys = .init(gpa),
        .clipboard = .init(gpa, .clipboard),
        .primary = .init(gpa, .primary),
        .compositor = w.compositor,
        .compositor_bound = w.compositor_bound,
        .wm_base = w.wm_base,
        .shm = w.shm,
        .fractional_manager = w.fractional_manager,
        .viewporter = w.viewporter,
        .decoration_manager = w.decoration_manager,
        .activation = w.activation,
        .seat = w.seat,
        .seat_bound = w.seat_bound,
        .restore_width = std.math.clamp(width, 1, max_pixels),
        .restore_height = std.math.clamp(height, 1, max_pixels),
    };
    w.others.appendAssumeCapacity(o);
    return o;
}

/// Closes the first window's own toplevel while windows opened from it
/// stay (#563): its popups, role, surface and buffers go; the
/// connection, the seat and the clipboard stay for the others, so any
/// window can close first. It draws and hears nothing after; `close`
/// still ends it all, once the others closed or as the app quits.
pub fn retire(w: *Window) void {
    if (w.parent != null or w.retired) return; // the first window's alone
    w.closePopups();
    w.destroyToplevel();
    w.retired = true;
    w.frame_callback = 0;
    w.configured = false;
    w.events = .{};
}

/// The first window: the one with the connection and the seat.
fn root(w: *const Window) *Window {
    return w.parent orelse @constCast(w);
}

/// The connection, the first window's.
fn link(w: *const Window) *Connection {
    return &w.root().conn;
}

/// The window whose surface, role or buffer `obj` is, this one or
/// another opened from it; null for none.
fn windowOf(w: *Window, obj: u32) ?*Window {
    if (obj == 0) return null;
    if (w.owns(obj)) return w;
    for (w.others.items) |o| if (o.owns(obj)) return o;
    return null;
}

fn owns(w: *const Window, obj: u32) bool {
    for (w.launch_pending[0..w.launch_n]) |p| if (p.obj == obj) return true;
    for ([_]u32{ w.lock_surface, w.layer_surface, w.surface, w.xdg_surface, w.toplevel, w.xdg_popup, w.fractional, w.decoration, w.frame_callback, w.buffers[0].id, w.buffers[1].id, w.exported, w.raise_token }) |id| {
        if (id == obj) return true;
    }
    return false;
}

/// `MissingGlobal` for `interface`, named in `diag` and the log.
fn missing(diag: ?*Diagnostics, interface: []const u8) error{MissingGlobal} {
    // warn, not err: the caller gets the error and decides.
    log.warn("the compositor has no {s}, which zui needs", .{interface});
    if (diag) |d| d.missing_global = interface;
    return error.MissingGlobal;
}

/// Destroys the window's objects and closes the connection. A window
/// opened from another (`openWindow`) destroys its own and is freed; the
/// first one's closing destroys the others' too, and each still open is
/// freed by its own `close`, later.
pub fn close(w: *Window) void {
    if (w.parent) |first| {
        if (!w.orphaned) {
            // Its popups first: the compositor wants the topmost
            // destroyed before the one it opens from.
            w.closePopups();
            w.destroyToplevel();
            for (first.others.items, 0..) |o, i| if (o == w) {
                _ = first.others.orderedRemove(i); // kept in order: popups after what they open from
                break;
            };
            if (first.pointer_on == w) first.pointer_on = null;
            if (first.input_on == w) first.input_on = null;
            if (first.keyboard_on == w) first.keyboard_on = null;
            if (first.drag_on == w) first.drag_on = null;
            if (first.drag_from == w) first.drag_from = null;
            for (&first.touches) |*t| if (t.on == w) {
                t.on = null;
            };
            if (first.gesture_on == w) first.gesture_on = null;
            for (&first.tools) |*t| {
                if (t.left == w) t.left = null;
                if (t.on == w) {
                    t.on = null;
                    t.pending = .{};
                }
            }
            // Its drops untaken go with it: a window opened later at
            // the same address mustn't get them.
            while (first.clipboard.dropData(&w.events) != null) first.clipboard.takeDrop(&w.events);
            if (first.pointer_leaving == w) first.pointer_leaving = null;
            if (first.keyboard_leaving == w) first.keyboard_leaving = null;
        }
        const gpa = w.keys.gpa;
        w.keys.deinit();
        w.* = undefined;
        gpa.destroy(w);
        return;
    }
    // An unlock just sent must reach the compositor before we hang up
    // (ext-session-lock-v1's unlock_and_destroy): a sync answered says
    // so. First, while every window is whole: events are read meanwhile.
    // Bounded: a compositor that never answers doesn't hold us.
    if (w.lock_withdrawn) w.answerWithdrawn();
    if (w.unlock_unsynced) w.syncBeforeExit();
    // Every popup first, the newest first (a submenu before its menu,
    // a toplevel's before it): closing one takes it out of `others`.
    var i = w.others.items.len;
    while (i > 0) {
        i -= 1;
        if (i < w.others.items.len and w.others.items[i].role != null) w.others.items[i].close();
    }
    for (w.others.items) |o| {
        o.destroyToplevel();
        o.orphaned = true;
    }
    w.others.deinit(w.keys.gpa);
    w.others = .empty;
    const c = w.link();
    w.destroyPool();
    // Best effort: the compositor may already be gone.
    w.clipboard.deinit(c);
    w.primary.deinit(c);
    w.text_input.deinit(c, w.keys.gpa);
    w.foreign.deinit(w.keys.gpa);
    if (w.cursor_device != 0) c.request(w.cursor_device, op.cursor_shape_device_destroy, .{}) catch {};
    if (w.cursor_buffer != 0) c.request(w.cursor_buffer, op.buffer_destroy, .{}) catch {};
    if (w.cursor_surface != 0) c.request(w.cursor_surface, op.surface_destroy, .{}) catch {};
    w.dropCursorImages();
    w.keys.gpa.free(w.cursor_env_mem);
    if (w.zone_env) |*m| m.deinit();
    w.wall.deinit();
    if (w.cursor_shape_manager != 0) c.request(w.cursor_shape_manager, op.cursor_shape_manager_destroy, .{}) catch {};
    for (w.tools) |t| if (t.id != 0) c.request(t.id, op.tool_destroy, .{}) catch {};
    for (w.tablets) |t| if (t != 0) c.request(t, op.tablet_destroy, .{}) catch {};
    if (w.tablet_seat != 0) c.request(w.tablet_seat, op.tablet_seat_destroy, .{}) catch {};
    if (w.tablet_manager != 0) c.request(w.tablet_manager, op.tablet_manager_destroy, .{}) catch {};
    w.dropGestures();
    if (w.gestures != 0 and w.gestures_bound >= 2) c.request(w.gestures, op.gestures_release, .{}) catch {};
    if (w.pointer != 0 and w.seat_bound >= 3) c.request(w.pointer, op.pointer_release, .{}) catch {};
    if (w.keyboard != 0 and w.seat_bound >= 3) c.request(w.keyboard, op.keyboard_release, .{}) catch {};
    if (w.touch != 0 and w.seat_bound >= 3) c.request(w.touch, op.touch_release, .{}) catch {};
    w.keys.deinit();
    if (w.seat != 0 and w.seat_bound >= 5) c.request(w.seat, op.seat_release, .{}) catch {};
    if (w.viewport != 0) c.request(w.viewport, op.viewport_destroy, .{}) catch {};
    if (w.fractional != 0) c.request(w.fractional, op.fractional_destroy, .{}) catch {};
    if (w.viewporter != 0) c.request(w.viewporter, op.viewporter_destroy, .{}) catch {};
    if (w.fractional_manager != 0) c.request(w.fractional_manager, op.fractional_manager_destroy, .{}) catch {};
    if (w.decoration != 0) c.request(w.decoration, op.decoration_destroy, .{}) catch {};
    if (w.decoration_manager != 0) c.request(w.decoration_manager, op.decoration_manager_destroy, .{}) catch {};
    if (w.activation != 0) c.request(w.activation, op.activation_destroy, .{}) catch {};
    if (w.exported != 0) c.request(w.exported, op.exported_destroy, .{}) catch {};
    if (w.exporter != 0) c.request(w.exporter, op.exporter_destroy, .{}) catch {};
    if (w.dialog != 0) c.request(w.dialog, op.dialog_destroy, .{}) catch {};
    if (w.wm_dialog != 0) c.request(w.wm_dialog, op.wm_dialog_destroy, .{}) catch {};
    if (w.toplevel != 0) c.request(w.toplevel, op.toplevel_destroy, .{}) catch {};
    if (w.xdg_surface != 0) c.request(w.xdg_surface, op.xdg_surface_destroy, .{}) catch {};
    if (w.surface != 0) c.request(w.surface, op.surface_destroy, .{}) catch {};
    if (w.wm_base != 0) c.request(w.wm_base, op.wm_base_destroy, .{}) catch {};
    c.close();
}

/// Returns a free buffer at the current window size to draw into.
/// Blocks (dispatching events) while the compositor holds both buffers.
/// Contents are whatever was drawn into that buffer last time.
pub fn frame(w: *Window) Error!Buffer {
    const pw = w.pixelSize(w.width);
    const ph = w.pixelSize(w.height);
    if (w.pool.width != pw or w.pool.height != ph) try w.createPool(pw, ph);
    while (true) {
        for (&w.buffers, 0..) |*b, i| {
            if (b.busy) continue;
            const stride: usize = @intCast(pw);
            const len = stride * @as(usize, @intCast(ph));
            const words: [*]u32 = @ptrCast(@alignCast(w.pool.mem.ptr + b.offset));
            return .{
                .pixels = words[0..len],
                .width = pw,
                .height = ph,
                .scale = @as(f32, @floatFromInt(w.scale120)) / 120.0,
                .stride = stride,
                .buffer = @intCast(i),
            };
        }
        try w.dispatch();
    }
}

/// Logical length to pixels at the current scale, rounded half away from
/// zero as fractional-scale-v1 specifies.
fn pixelSize(w: *const Window, logical: i32) i32 {
    return @intCast(@min(max_pixels, (@as(u64, @intCast(logical)) * w.scale120 + 60) / 120));
}

/// Shows `c` while the pointer is over the window (now, if it is, and on
/// every enter after). Without cursor-shape-v1 it's drawn from the
/// cursor theme (`setCursorEnv`) on a cursor surface; with no theme
/// file for it, the compositor keeps whatever cursor it had.
// ponytail: an animated cursor (wait, progress) shows its first frame.
pub fn setCursor(w: *Window, c: Cursor) Error!void {
    w.cursor = c;
    // The pointer is one: shown for the window it is over.
    const first = w.root();
    if ((first.pointer_on orelse first) == w) try first.applyCursor();
}

/// Puts `text` on the clipboard (the seat's selection), as of the latest
/// key or button press.
pub fn setClipboard(w: *Window, text: []const u8) Error!bool {
    const first = w.root(); // the seat's, every window's
    return copyText(&first.clipboard, first, text);
}

/// The clipboard's text, in a new allocation; null when it holds none,
/// and while another client's text is read in the background (the first
/// call starts it; a `paste` event says it is in, then this returns it).
pub fn readClipboard(w: *Window, gpa: std.mem.Allocator) Error!?[]u8 {
    return if (try w.root().clipboard.paste(w.link(), gpa, &.{formats.text}, now())) |d| d.data else null;
}

/// `text` as `cb`'s only format: plain text, never invalid.
fn copyText(cb: *Clipboard, w: *Window, text: []const u8) Error!bool {
    return cb.copy(w.link(), &.{.{ .mime = formats.text, .data = text }}, w.input_serial) catch |err| switch (err) {
        error.InvalidFormat => unreachable, // formats.text is valid
        else => |e| e,
    };
}

/// Puts the same thing on the clipboard in several formats (`items`:
/// HTML and plain text, a PNG and its name), as of the latest key or
/// button press; true when other clients see it. Each client pasting
/// takes the format it likes best. `InvalidFormat`: a type
/// `formats.valid` refuses, none, or more than `formats.max_items`.
pub fn setClipboardData(w: *Window, items: []const formats.Item) (Error || formats.Error)!bool {
    return w.root().clipboard.copy(w.link(), items, w.root().input_serial);
}

/// The clipboard's data in the first of `wanted` (best first; plain
/// text's three names stand for each other) it has, in a new allocation;
/// null when it has none of them, and while another client's data is
/// read in the background (the first call starts it; a `paste` event
/// says it is in, then this returns it). Asking for another type while
/// one is read gives null until that read is in (its `paste` event):
/// ask again then.
pub fn readClipboardData(w: *Window, gpa: std.mem.Allocator, wanted: []const []const u8) Error!?formats.Data {
    return w.root().clipboard.paste(w.link(), gpa, wanted, now());
}

/// Tells the app dragging over the window whether its drop would be
/// taken, and as what kind (`text/uri-list` or `text/plain`); null for
/// not here. Sent only when it changes. Only the window the drag is
/// over says: the others' frames leave it as it is.
pub fn acceptDrag(w: *Window, kind: ?[]const u8) Error!void {
    const first = w.root();
    if ((first.drag_on orelse first.focusWindow()) != w) return;
    return first.clipboard.acceptDrag(w.link(), kind);
}

/// The oldest drop on the window by another app the app hasn't taken
/// (`takeDrop`), once its `drop` event came.
pub fn dropData(w: *const Window) ?event.Dropped {
    return w.root().clipboard.dropData(&w.events);
}

/// Forgets the oldest drop: the app has it.
pub fn takeDrop(w: *Window) void {
    w.root().clipboard.takeDrop(&w.events);
}

/// Hands a drag to other apps (`wl_data_device.start_drag`, from the
/// latest button press: the compositor takes the pointer from then on):
/// `items` its formats, `actions` what they may do with it, `icon` a
/// picture under the pointer. How it ends comes as a `drag_end` event;
/// brought back over the window it comes as a drag here (`drag_enter`,
/// `drag_motion`, `drop` with no data: the app has it). False, with
/// nothing sent, without a data device of version 3 (no drag results
/// before it) or before any press. A drag out still going is cancelled.
pub fn startDrag(w: *Window, items: []const formats.Item, actions: Event.DragActions, icon: ?Bitmap) (Error || formats.Error)!bool {
    const first = w.root(); // the seat's; the drag starts from this window
    const cb = &first.clipboard;
    const owned = try formats.Items.init(w.keys.gpa, items);
    if (cb.manager == 0 or cb.device_version < 3 or first.press_serial == 0) {
        owned.deinit(w.keys.gpa);
        log.info("drag and drop: no data device of version 3, or no press yet: the drag stays in the window", .{});
        return false;
    }
    const pic = if (icon) |b| w.dragIcon(b) catch |err| {
        owned.deinit(w.keys.gpa);
        return err;
    } else null;
    // It owns `owned` and the icon from here, failing or not.
    try cb.startDrag(w.link(), owned, actions, w.surface, if (pic) |i| i.surface else 0, if (pic) |i| i.buffer else 0, first.press_serial);
    first.drag_from = w;
    return true;
}

/// A surface showing `b`, for a drag's icon (buffer scale 1, its corner
/// at the pointer); null when its pixels can't be put in a memfd.
fn dragIcon(w: *Window, b: Bitmap) Error!?struct { surface: u32, buffer: u32 } {
    if (b.width <= 0 or b.height <= 0) return null;
    const width: usize = @intCast(b.width);
    const height: usize = @intCast(b.height);
    const tight = try w.keys.gpa.alloc(u32, width * height);
    defer w.keys.gpa.free(tight);
    for (0..height) |y| @memcpy(tight[y * width ..][0..width], b.pixels[y * b.stride ..][0..width]);
    const fd = cursorMemfd(std.mem.sliceAsBytes(tight)) orelse {
        log.info("drag and drop: no memory for the drag's icon: the cursor alone shows it", .{});
        return null;
    };
    defer _ = linux.close(fd);
    const c = w.link();
    const surface = try c.newObject(.wl_surface);
    try c.request(w.compositor, op.compositor_create_surface, .{surface});
    const pool_id = try c.newObject(.wl_shm_pool);
    const buffer = try c.newObject(.wl_buffer);
    const wi: i32 = b.width;
    const hi: i32 = b.height;
    try c.request(w.shm, op.shm_create_pool, .{ pool_id, Connection.Fd{ .fd = fd }, @as(i32, @intCast(tight.len * 4)) });
    try c.request(pool_id, op.shm_pool_create_buffer, .{ buffer, @as(i32, 0), wi, hi, wi * 4, @as(u32, 0) });
    try c.request(pool_id, op.shm_pool_destroy, .{});
    try c.request(surface, op.surface_attach, .{ buffer, @as(i32, 0), @as(i32, 0) });
    try c.request(surface, op.surface_damage, .{ @as(i32, 0), @as(i32, 0), wi, hi });
    try c.request(surface, op.surface_commit, .{});
    return .{ .surface = surface, .buffer = buffer };
}

/// Cancels the drag out, if one is going (Escape): no `drag_end` comes.
pub fn cancelDrag(w: *Window) void {
    w.root().clipboard.endOut(w.link());
}

/// Makes `text` the primary selection (selected text, pasted elsewhere
/// by a middle click), as of the latest key or button press; true when
/// other clients see it. Without primary-selection-unstable-v1 it stays
/// in this window: false.
pub fn setPrimary(w: *Window, text: []const u8) Error!bool {
    const first = w.root();
    return copyText(&first.primary, first, text);
}

/// The primary selection's text, in a new allocation; null when there is
/// none, and while another client's is read in the background (a `paste`
/// event says it is in, as for the clipboard).
pub fn readPrimary(w: *Window, gpa: std.mem.Allocator) Error!?[]u8 {
    return if (try w.root().primary.paste(w.link(), gpa, &.{formats.text}, now())) |d| d.data else null;
}

/// Says which environment variables pick the Compose file
/// (`XCOMPOSEFILE`, `HOME`, `LC_ALL`, `LC_CTYPE`, `LANG`); the strings
/// must outlive the window. Without it, the en_US one is read.
pub fn setComposeEnv(w: *Window, env: @import("compose.zig").Env) void {
    w.root().keys.compose_env = env;
}

/// Says where the app's caret is (pixels), for input methods, or null
/// when nothing takes text. Of the app's windows, only the one with the
/// keyboard focus is heard (input methods follow it).
pub fn setTextInput(w: *Window, area: ?Event.Area) Error!void {
    const first = w.root();
    if ((first.keyboard_on orelse first) != w) return;
    try first.text_input.set(w.link(), area, @as(f32, @floatFromInt(w.scale120)) / 120.0);
}

/// Says who should draw the title bar and borders: `.server` asks the
/// compositor (xdg-decoration), `.client` keeps them the app's (an app
/// drawing its own title bar). The answer arrives as `decorations` with
/// a configure; without xdg-decoration they stay the app's.
pub fn setDecorations(w: *Window, d: WindowFrame.Decorations) Error!void {
    if (w.decoration == 0) return;
    const mode: u32 = if (d == .server) op.decoration_server_side else op.decoration_client_side;
    try w.link().request(w.decoration, op.decoration_set_mode, .{mode});
}

/// Asks the compositor for what the window's title bar or borders were
/// used for: move and resize follow the pointer while the button that
/// pressed stays held (they quote that press's serial), the window menu
/// opens at the pointer. `close` queues a `close` event, as the
/// compositor's close button does. Without a seat, the requests that
/// need one are dropped.
pub fn request(w: *Window, r: WindowFrame.Request) Error!void {
    const c = w.link();
    if (w.lock_surface != 0) return; // not the app's to close: `unlock` ends it
    if (w.toplevel == 0 and r != .close) return; // a layer surface, or retired
    switch (r) {
        .minimize => try c.request(w.toplevel, op.toplevel_set_minimized, .{}),
        .maximize => try c.request(w.toplevel, op.toplevel_set_maximized, .{}),
        .unmaximize => try c.request(w.toplevel, op.toplevel_unset_maximized, .{}),
        // ponytail: no output picked (null: the compositor's choice);
        // apps list outputs now (#924), so an output on the request
        // (`Request.fullscreen` naming one) when an app asks.
        .fullscreen => try c.request(w.toplevel, op.toplevel_set_fullscreen, .{@as(u32, 0)}),
        .unfullscreen => try c.request(w.toplevel, op.toplevel_unset_fullscreen, .{}),
        .close => w.events.push(.close),
        .move => if (w.seat != 0) try c.request(w.toplevel, op.toplevel_move, .{ w.seat, w.root().input_serial }),
        .resize => |edges| if (w.seat != 0) {
            try c.request(w.toplevel, op.toplevel_resize, .{ w.seat, w.root().input_serial, @as(u32, @as(u4, @bitCast(edges))) });
        },
        .window_menu => |p| if (w.seat != 0) {
            const scale = @as(f32, @floatFromInt(w.scale120)) / 120;
            const x: i32 = @intFromFloat(@round(p.x / scale));
            const y: i32 = @intFromFloat(@round(p.y / scale));
            try c.request(w.toplevel, op.toplevel_show_window_menu, .{ w.seat, w.root().input_serial, x, y });
        },
    }
}

/// Sets the smallest and largest size the user may resize the window to
/// (logical pixels, 0 for none; made valid by `Limits.sane`). The
/// compositor enforces them from the next frame shown; a size zui picks
/// (`setSize`, a configure of 0) is kept within them too.
pub fn setLimits(w: *Window, limits: WindowFrame.Limits) Error!void {
    w.limits = limits.sane();
    if (w.toplevel == 0) return w.pickSize();
    try w.link().request(w.toplevel, op.toplevel_set_min_size, .{ w.limits.min_width, w.limits.min_height });
    try w.link().request(w.toplevel, op.toplevel_set_max_size, .{ w.limits.max_width, w.limits.max_height });
    w.pickSize();
}

/// Sets the size the window has when the compositor leaves it to the app
/// (logical pixels): call it after `open`, before the first frame, for an
/// initial size. Kept within `limits` and 1 .. `max_pixels`. A
/// maximized, fullscreen or tiled window keeps the compositor's size
/// and comes back to this one. Wayland has no way to place a window:
/// where it opens is the compositor's choice.
pub fn setSize(w: *Window, width: i32, height: i32) Error!void {
    w.restore_width = std.math.clamp(width, 1, max_pixels);
    w.restore_height = std.math.clamp(height, 1, max_pixels);
    w.pickSize();
}

/// Applies the size the last configure left to the app (0 on a side):
/// the restore size, within the limits; a resize event if it changed.
fn pickSize(w: *Window) void {
    const size = w.limits.clamp(w.restore_width, w.restore_height);
    if (w.pending_width <= 0) w.width = size[0];
    if (w.pending_height <= 0) w.height = size[1];
    w.noteSize();
}

/// Sets the window's title (xdg_toplevel.set_title), cut to
/// `max_title` bytes at a UTF-8 boundary: one message holds 4 KiB.
// ponytail: xdg-shell wants UTF-8; a title that isn't (a file name with
// stray bytes) is sent as is.
pub fn setTitle(w: *Window, title: []const u8) Error!void {
    var n = @min(title.len, max_title);
    while (n > 0 and n < title.len and title[n] & 0xc0 == 0x80) n -= 1;
    if (w.toplevel == 0) return; // a layer surface, or retired
    try w.link().request(w.toplevel, op.toplevel_set_title, .{title[0..n]});
}

/// Asks the compositor to bring the window to the front and focus it
/// (xdg_activation_v1.activate) with `token`, one the compositor gave
/// another client: the launcher's, passed on by a second launch
/// (`Ui.singleInstance`). The compositor decides; without
/// xdg-activation nothing is sent.
pub fn activate(w: *Window, token: []const u8) Error!void {
    // No surface (retired, or `connect`'s, #925): none to name.
    if (w.activation == 0 or w.surface == 0) return;
    try w.link().request(w.activation, op.activation_activate, .{ token, w.surface });
}

/// Whether the compositor lists other clients' windows (#810): wlr's
/// foreign toplevel manager or ext's list. GNOME offers neither.
pub fn canListForeign(w: *const Window) bool {
    const first = w.root();
    return first.foreign_manager != null or first.foreign_list != null;
}

/// Whether listed windows can be focused (`activateForeign`): wlr's
/// manager and a seat.
pub fn canActivateForeign(w: *const Window) bool {
    const first = w.root();
    return first.foreign_manager != null and first.seat != 0;
}

/// Starts the window list (#810): binds wlr's manager where offered,
/// else ext's list; again, nothing. No roundtrip: windows come as the
/// compositor sends them (`foreignChanges`).
// ponytail: once watched, the list isn't stopped when frames stop asking.
pub fn watchForeign(w: *Window) Error!void {
    const first = w.root();
    if (first.foreign.kind != .none) return;
    if (first.foreign_manager) |g| {
        first.foreign.watch(.wlr, try first.bind(g, "zwlr_foreign_toplevel_manager_v1", 3));
    } else if (first.foreign_list) |g| {
        first.foreign.watch(.ext, try first.bind(g, "ext_foreign_toplevel_list_v1", 1));
    }
}

/// The windows the compositor lists (`watchForeign`), in `arena`.
pub fn foreignWindows(w: *const Window, arena: std.mem.Allocator) error{OutOfMemory}![]const ForeignWindow {
    return w.root().foreign.list(arena);
}

/// Counts changes to the window list: a frame shows each.
pub fn foreignChanges(w: *const Window) u32 {
    return w.root().foreign.changes;
}

/// Asks the compositor to focus listed window `id` (wlr's activate, with
/// our seat): false when it can't (ext's list only, no seat, not listed).
pub fn activateForeign(w: *Window, id: ForeignWindow.Id) Error!bool {
    const first = w.root();
    return first.foreign.activate(w.link(), id, first.seat);
}

/// Whether the outputs can be listed (#924): wl_output is core, so always.
pub fn canListOutputs(w: *const Window) bool {
    _ = w;
    return true;
}

/// Starts listing the outputs (#924, `Frame.outputs`): binds each, and
/// xdg-output's manager where offered for their logical sizes; again,
/// nothing. No roundtrip: they come as the compositor sends them
/// (`outputChanges`).
pub fn watchOutputs(w: *Window) Error!void {
    const first = w.root();
    if (first.outputs.watching) return;
    const max = @import("outputs.zig").xdg_version;
    const manager = if (first.xdg_output_global) |g| try first.bind(g, "zxdg_output_manager_v1", max) else 0;
    const version = if (first.xdg_output_global) |g| @min(g.version, max) else 0;
    try first.outputs.watch(first.link(), first.registry, manager, version);
}

/// The outputs listed (`watchOutputs`), in `arena`.
pub fn outputList(w: *const Window, arena: std.mem.Allocator) error{OutOfMemory}![]const WindowFrame.Output {
    return w.root().outputs.list(arena);
}

/// Counts changes to the outputs: a frame shows each.
pub fn outputChanges(w: *const Window) u32 {
    return w.root().outputs.changes;
}

/// Asks the compositor to bring this window to the front (#564): a
/// token of our own (xdg_activation_v1.get_activation_token, with the
/// latest input's serial and the surface that had it), then, when it
/// comes, `activate` with it on this window. Without a recent input
/// the compositor may only mark the window as wanting attention; it
/// decides. Without xdg-activation nothing is sent.
pub fn raise(w: *Window) Error!void {
    if (w.activation == 0 or w.surface == 0 or w.raise_token != 0) return;
    const first = w.root();
    const c = w.link();
    const t = try c.newObject(.xdg_activation_token_v1);
    try c.request(w.activation, op.activation_get_token, .{t});
    w.raise_token = t;
    if (first.input_serial != 0 and first.seat != 0) try c.request(t, op.token_set_serial, .{ first.input_serial, first.seat });
    const had = first.input_on orelse first;
    if (had.surface != 0) try c.request(t, op.token_set_surface, .{had.surface});
    try c.request(t, op.token_commit, .{});
}

/// #1040: asks a token for another process the app starts (its window
/// then comes to the front): xdg_activation_v1.get_activation_token
/// with the latest input's serial, the surface that had it and the app
/// id; answered as `takeLaunchToken` gives, by `req`. False without
/// xdg-activation; past `launch.max_pending` waiting, answered none.
pub fn launchToken(w: *Window, req: u32) Error!bool {
    const first = w.root();
    if (first.activation == 0) return false;
    if (first.launch_n == launch.max_pending) return first.launch_answers.push(.{ .request = req, .token = null });
    const c = w.link();
    const t = try c.newObject(.xdg_activation_token_v1);
    try c.request(first.activation, op.activation_get_token, .{t});
    first.launch_pending[first.launch_n] = .{ .obj = t, .request = req };
    first.launch_n += 1;
    if (first.input_serial != 0 and first.seat != 0) try c.request(t, op.token_set_serial, .{ first.input_serial, first.seat });
    if (first.app_id_len > 0) try c.request(t, op.token_set_app_id, .{first.app_id_buf[0..first.app_id_len]});
    const had = first.input_on orelse first;
    if (had.surface != 0) try c.request(t, op.token_set_surface, .{had.surface});
    try c.request(t, op.token_commit, .{});
    return true;
}

/// The oldest launch token answered (`launchToken`), null for none.
pub fn takeLaunchToken(w: *Window) ?launch.Answer {
    return w.root().launch_answers.pop();
}

/// Longest title sent.
pub const max_title = 1024;

/// Makes the window a dialog of `parent` (another of the app's windows;
/// null: none): `xdg_toplevel.set_parent`, so the compositor keeps it
/// above its parent; `modal` marks it modal to it (xdg-dialog-v1:
/// GNOME attaches it and dims the parent). Without xdg-dialog the
/// parent is still set and `modal` does nothing.
pub fn setDialog(w: *Window, parent: ?*Window, modal: bool) Error!void {
    if (w.toplevel == 0) return;
    const c = w.link();
    try c.request(w.toplevel, op.toplevel_set_parent, .{if (parent) |p| p.toplevel else 0});
    const manager = w.root().wm_dialog;
    if (manager == 0) return;
    if (w.dialog == 0) {
        if (!modal) return; // nothing to unset
        w.dialog = try c.newObject(.xdg_dialog_v1);
        try c.request(manager, op.wm_dialog_get_xdg_dialog, .{ w.dialog, w.toplevel });
    }
    try c.request(w.dialog, if (modal) op.dialog_set_modal else op.dialog_unset_modal, .{});
}

/// Longest export handle kept; a longer one is refused (logged).
pub const max_handle = 255;

/// The window's handle for other clients (xdg-foreign-unstable-v2): what a
/// portal dialog takes as its parent (`wayland:<handle>`), so it opens
/// over this window, modal to it. The toplevel is exported once, as it
/// is made, so the handle is in by its first configure; null until it
/// comes, and always without zxdg_exporter_v2.
pub fn exportHandle(w: *Window) Error!?[]const u8 {
    if (w.handle_len > 0) return w.handle_buf[0..w.handle_len];
    const exporter = w.root().exporter;
    if (exporter == 0 or w.exported != 0 or w.toplevel == 0) return null;
    const c = w.link();
    w.exported = try c.newObject(.zxdg_exported_v2);
    try c.request(exporter, op.exporter_export_toplevel, .{ w.exported, w.surface });
    return null;
}

/// Says which app the window belongs to (xdg_toplevel.set_app_id):
/// desktops show the name and icon of the `.desktop` file named
/// `<id>.desktop`, and group the window with its launcher. A reverse DNS
/// name (`io.github.forinda.swala`); anything else is
/// `error.InvalidAppId` and isn't sent (`app_id.valid`). Set it before
/// the first frame is shown, so it's there when the window maps; it can
/// change later too (it needs no commit).
pub fn setAppId(w: *Window, id: []const u8) (Error || error{InvalidAppId})!void {
    if (!app_id.valid(id)) return error.InvalidAppId;
    // Kept for the windows opened later (`openWindow`).
    const first = w.root();
    @memcpy(first.app_id_buf[0..id.len], id);
    first.app_id_len = id.len;
    if (w.toplevel == 0) return;
    try w.link().request(w.toplevel, op.toplevel_set_app_id, .{id});
}

/// Says where the cursor theme is, for compositors without
/// cursor-shape-v1 (`openFromEnv` passes the environment's); the
/// strings are copied. Images already loaded are dropped.
pub fn setCursorEnv(self: *Window, env: xcursor.Env) error{OutOfMemory}!void {
    const w = self.root(); // one pointer, one cursor
    const copy = try xcursor.dupeEnv(w.keys.gpa, env);
    w.keys.gpa.free(w.cursor_env_mem);
    w.cursor_env_mem = copy.mem;
    w.cursor_env = copy.env;
    w.dropCursorImages();
    w.cursor_sent = 0;
}

fn dropCursorImages(w: *Window) void {
    for (&w.cursor_images.values) |*slot| {
        if (slot.* == .image) slot.image.deinit(w.keys.gpa);
        slot.* = .untried;
    }
}

/// Sends the wanted cursor, if the pointer is inside: a shape when the
/// compositor takes them (shapes newer than the bound version become
/// `default`), else the theme's image.
fn applyCursor(w: *Window) Error!void {
    if (!w.pointer_inside) return;
    if (w.cursor_device == 0) return w.applyThemedCursor();
    const v2_shapes = @backingInt(Cursor.dnd_ask);
    const wanted = (w.pointer_on orelse w).cursor; // the window under the pointer's
    const shape: Cursor = if (@backingInt(wanted) >= v2_shapes and w.cursor_shape_bound < 2) .default else wanted;
    if (@backingInt(shape) == w.cursor_sent) return;
    try w.link().request(w.cursor_device, op.cursor_shape_device_set_shape, .{ w.enter_serial, @backingInt(shape) });
    w.cursor_sent = @backingInt(shape);
}

/// The theme's image of the wanted cursor on the cursor surface, made
/// the pointer's (`wl_pointer.set_cursor`). Sized for the window's scale
/// (rounded up), drawn at that buffer scale when it divides evenly.
fn applyThemedCursor(w: *Window) Error!void {
    if (w.pointer == 0) return;
    const under = w.pointer_on orelse w; // the window under the pointer
    const scale = @max(1, (under.scale120 + 119) / 120);
    if (scale != w.cursor_scale) {
        w.dropCursorImages();
        w.cursor_scale = scale;
        w.cursor_sent = 0;
    }
    const shape = under.cursor;
    if (@backingInt(shape) == w.cursor_sent) return;
    const slot = w.cursor_images.getPtr(shape);
    if (slot.* == .untried) {
        const px = xcursor.size(w.cursor_env) * scale;
        // A cursor is cosmetic: failing to load one keeps the
        // compositor's, it never stops the window.
        const loaded = xcursor.load(w.keys.gpa, w.cursor_env, shape, px) catch null;
        slot.* = if (loaded) |l| .{ .image = l } else .missing;
        if (slot.* == .missing) log.info("no themed cursor for {t}: the compositor's stays", .{shape});
    }
    const im = switch (slot.*) {
        .image => |*l| l,
        else => return,
    };
    const c = w.link();
    if (w.cursor_surface == 0) {
        w.cursor_surface = try c.newObject(.wl_surface);
        try c.request(w.compositor, op.compositor_create_surface, .{w.cursor_surface});
    }
    // The pixels in a memfd of their own, a pool just for this buffer;
    // ids only once it's written (a skipped id kills the connection).
    // No memory now: the cursor there stays, and the next apply tries
    // again (nothing was sent).
    const b = cursorBuffer(w.keys.gpa, im, scale, w.compositor_bound >= 3) catch {
        log.warn("no memory for the {t} cursor's buffer: the current one stays", .{shape});
        return;
    };
    defer w.keys.gpa.free(b.pixels);
    const width: i32 = @intCast(b.width);
    const height: i32 = @intCast(b.height);
    const fd = cursorMemfd(b.pixels) orelse {
        log.warn("no memory for the {t} cursor: the compositor's stays", .{shape});
        slot.image.deinit(w.keys.gpa);
        slot.* = .missing;
        return;
    };
    defer _ = linux.close(fd);
    const pool_id = try c.newObject(.wl_shm_pool);
    const buffer = try c.newObject(.wl_buffer);
    try c.request(w.shm, op.shm_create_pool, .{ pool_id, Connection.Fd{ .fd = fd }, @as(i32, @intCast(b.pixels.len)) });
    try c.request(pool_id, op.shm_pool_create_buffer, .{ buffer, @as(i32, 0), width, height, width * 4, @as(u32, 0) });
    try c.request(pool_id, op.shm_pool_destroy, .{});
    const bs = b.scale;
    if (w.compositor_bound >= 3) try c.request(w.cursor_surface, op.surface_set_buffer_scale, .{@as(i32, @intCast(bs))});
    try c.request(w.cursor_surface, op.surface_attach, .{ buffer, @as(i32, 0), @as(i32, 0) });
    try c.request(w.cursor_surface, op.surface_damage, .{ @as(i32, 0), @as(i32, 0), width, height });
    try c.request(w.cursor_surface, op.surface_commit, .{});
    if (w.cursor_buffer != 0) try c.request(w.cursor_buffer, op.buffer_destroy, .{});
    w.cursor_buffer = buffer;
    try c.request(w.pointer, op.pointer_set_cursor, .{ w.enter_serial, w.cursor_surface, @as(i32, @intCast(im.xhot / bs)), @as(i32, @intCast(im.yhot / bs)) });
    w.cursor_sent = @backingInt(shape);
}

/// A cursor image as a buffer: drawn at buffer scale `scale` when the
/// surface can take one (`can_scale`), padded with clear pixels to a
/// size `scale` divides (a buffer scale must divide the buffer's size);
/// else as it is, at 1. The pixels are the caller's.
fn cursorBuffer(gpa: std.mem.Allocator, im: *const xcursor.Loaded, scale: u32, can_scale: bool) error{OutOfMemory}!struct { pixels: []u8, width: u32, height: u32, scale: u32 } {
    if (!can_scale or scale <= 1) return .{ .pixels = try gpa.dupe(u8, im.pixels), .width = im.width, .height = im.height, .scale = 1 };
    const w = std.mem.alignForwardAnyAlign(u32, im.width, scale);
    const h = std.mem.alignForwardAnyAlign(u32, im.height, scale);
    const pixels = try gpa.alloc(u8, @as(usize, w) * h * 4);
    @memset(pixels, 0);
    for (0..im.height) |y| {
        const row = im.pixels[y * im.width * 4 ..][0 .. im.width * 4];
        @memcpy(pixels[y * w * 4 ..][0..row.len], row);
    }
    return .{ .pixels = pixels, .width = w, .height = h, .scale = scale };
}

/// A memfd holding `pixels`, or null when one can't be made or filled.
fn cursorMemfd(pixels: []const u8) ?linux.fd_t {
    const rc = linux.memfd_create("z-ui-cursor", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    var done: usize = 0;
    while (done < pixels.len) {
        const n = linux.write(fd, pixels[done..].ptr, pixels.len - done);
        switch (linux.errno(n)) {
            .SUCCESS => done += n,
            .INTR => {},
            else => {
                _ = linux.close(fd);
                return null;
            },
        }
    }
    return fd;
}

/// Queues `e` as if the compositor had sent it: tests and the debug
/// server drive the UI this way, through the same path as real input.
pub fn inject(w: *Window, e: Event) void {
    w.events.push(e);
}

/// Takes the oldest event that hasn't been handled yet.
pub fn nextEvent(w: *Window) ?Event {
    if (w.retired) {
        w.events = .{}; // routed to it with no surface of its own: nobody's
        return null;
    }
    return w.events.pop();
}

/// A finger down: its id, the window it touched (null: a free slot),
/// where it last was in that window and where the surface it touched
/// is there (logical: motion comes relative to that surface).
const TouchPoint = struct { id: i32 = 0, on: ?*Window = null, x: f32 = 0, y: f32 = 0, origin: [2]f32 = .{ 0, 0 } };

/// The most fingers followed at once; more are left out.
const max_touches = 10;

/// zwp_pointer_gestures_v1 version: 1 has swipes and pinches.
pub const gestures_version = 1;

/// Gets the seat's touchscreen when it has one, drops it when it goes:
/// the fingers down are cancelled (the compositor needn't say so).
fn seatTouch(w: *Window, has: bool) Error!void {
    if (has and w.touch == 0) {
        w.touch = try w.link().newObject(.wl_touch);
        try w.link().request(w.seat, op.seat_get_touch, .{w.touch});
    } else if (!has and w.touch != 0) {
        if (w.seat_bound >= 3) try w.link().request(w.touch, op.touch_release, .{});
        w.touch = 0;
        w.cancelTouches();
    }
}

/// Tells each window its fingers down are cancelled, and forgets them.
fn cancelTouches(w: *Window) void {
    for (&w.touches) |*t| if (t.on) |to| {
        const s = to.pixelScale();
        to.events.push(.{ .touch = .{ .id = t.id, .phase = .cancel, .x = t.x * s, .y = t.y * s } });
        t.on = null;
    };
}

/// Destroys the pointer's swipe and pinch gestures, cancelling one that
/// goes on in the window it began on (as `cancelTouches` does fingers).
fn dropGestures(w: *Window) void {
    if (w.gesture_on) |to| to.events.push(.{ .gesture = .{ .kind = w.gesture_kind, .phase = .cancel, .fingers = w.gesture_fingers, .scale = w.gesture_scale } });
    const c = w.link();
    if (w.swipe != 0) c.request(w.swipe, op.gesture_destroy, .{}) catch {};
    if (w.pinch != 0) c.request(w.pinch, op.gesture_destroy, .{}) catch {};
    w.swipe = 0;
    w.pinch = 0;
    w.gesture_on = null;
}

/// Turns a wl_touch event into a `touch` event of the window the finger
/// touched, in its pixels. Frames, shapes and orientations are left out.
fn handleTouch(w: *Window, opcode: u16, r: *wire.Reader) Error!void {
    switch (opcode) {
        op.touch_down => {
            // The latest input's serial: a copy, a popup's grab or a drag
            // out from a tap goes through.
            const serial = try r.uint();
            w.input_serial = serial;
            w.press_serial = serial;
            const time = try r.uint();
            const surface = try r.uint();
            const id = try r.int();
            const over = w.windowOf(surface) orelse w;
            const at = over.surfaceOrigin();
            const x: f32 = @as(f32, @floatCast((try r.fixed()).toFloat())) + at[0];
            const y: f32 = @as(f32, @floatCast((try r.fixed()).toFloat())) + at[1];
            const to = over.inputWindow();
            w.input_on = to;
            // A finger down twice (a compositor's mistake) is the latest.
            const slot = for (&w.touches) |*t| {
                if (t.on != null and t.id == id) break t;
            } else for (&w.touches) |*t| {
                if (t.on == null) break t;
            } else return; // ponytail: an 11th finger is left out
            slot.* = .{ .id = id, .on = to, .x = x, .y = y, .origin = at };
            const s = to.pixelScale();
            to.events.push(.{ .touch = .{ .id = id, .phase = .down, .x = x * s, .y = y * s, .time = time } });
        },
        op.touch_up, op.touch_motion => {
            if (opcode == op.touch_up) _ = try r.uint(); // serial
            const time = try r.uint();
            const id = try r.int();
            const t = for (&w.touches) |*t| {
                if (t.on != null and t.id == id) break t;
            } else return; // not a finger we follow
            const to = t.on.?;
            if (opcode == op.touch_motion) {
                t.x = @as(f32, @floatCast((try r.fixed()).toFloat())) + t.origin[0];
                t.y = @as(f32, @floatCast((try r.fixed()).toFloat())) + t.origin[1];
            }
            const s = to.pixelScale();
            to.events.push(.{ .touch = .{ .id = id, .phase = if (opcode == op.touch_up) .up else .motion, .x = t.x * s, .y = t.y * s, .time = time } });
            if (opcode == op.touch_up) t.on = null;
        },
        op.touch_cancel => w.cancelTouches(),
        else => {},
    }
}

/// Turns a swipe or pinch event into a `gesture` event of the window it
/// began on, in its pixels.
fn handleGesture(w: *Window, kind: Event.Gesture.Kind, opcode: u16, r: *wire.Reader) Error!void {
    switch (opcode) {
        op.gesture_begin => {
            _ = try r.uint(); // serial
            _ = try r.uint(); // time
            const over = w.windowOf(try r.uint()) orelse w;
            w.gesture_on = over.inputWindow();
            w.gesture_kind = kind;
            w.gesture_fingers = try r.uint();
            w.gesture_scale = 1;
            w.gesture_on.?.events.push(.{ .gesture = .{ .kind = kind, .phase = .begin, .fingers = w.gesture_fingers } });
        },
        op.gesture_update => {
            _ = try r.uint(); // time
            const to = w.gesture_on orelse return;
            const s = to.pixelScale();
            var g: Event.Gesture = .{ .kind = kind, .phase = .update, .fingers = w.gesture_fingers };
            g.dx = @as(f32, @floatCast((try r.fixed()).toFloat())) * s;
            g.dy = @as(f32, @floatCast((try r.fixed()).toFloat())) * s;
            if (kind == .pinch) {
                const scale: f32 = @floatCast((try r.fixed()).toFloat());
                // Untrusted: a scale that isn't a size keeps the last.
                if (std.math.isFinite(scale) and scale > 0) w.gesture_scale = scale;
                g.rotation = @floatCast((try r.fixed()).toFloat());
            }
            g.scale = w.gesture_scale;
            to.events.push(.{ .gesture = g });
        },
        op.gesture_end => {
            _ = try r.uint(); // serial
            _ = try r.uint(); // time
            const cancelled = try r.int() != 0;
            const to = w.gesture_on orelse return;
            to.events.push(.{ .gesture = .{ .kind = kind, .phase = if (cancelled) .cancel else .end, .fingers = w.gesture_fingers, .scale = w.gesture_scale } });
            w.gesture_on = null;
        },
        else => {},
    }
}

/// A tablet tool the tablet seat announced: its kind, the window it is
/// near (null: none) and where the surface it came in on is there, its
/// state as last said, and what its frame has to tell.
const PenTool = struct {
    id: u32 = 0,
    on: ?*Window = null,
    /// The window it went from to another within this frame, told
    /// `leave` at `left_at` (logical, there) before the new one's enter.
    left: ?*Window = null,
    left_at: [2]f32 = .{ 0, 0 },
    origin: [2]f32 = .{ 0, 0 },
    /// Logical, in its window.
    x: f32 = 0,
    y: f32 = 0,
    state: Event.Pen = .{ .tool = .pen, .phase = .motion },
    pending: Pending = .{},
    buttons: [max_pen_buttons]struct { code: u32, pressed: bool } = undefined,
    button_count: usize = 0,

    const Pending = packed struct { enter: bool = false, moved: bool = false, changed: bool = false, down: bool = false, up: bool = false, leave: bool = false };
};

/// The most tablets and tools followed; more are left out.
const max_tablets = 8;
const max_tools = 16;
/// The most button changes a tool's frame tells (more are left out).
const max_pen_buttons = 4;

/// The tool with id `obj`, null for none.
fn toolOf(w: *Window, obj: u32) ?*PenTool {
    if (obj == 0) return null;
    for (&w.tools) |*t| if (t.id == obj) return t;
    return null;
}

/// Forgets tablet `obj`; false when it isn't one.
fn forgetTablet(w: *Window, obj: u32) bool {
    if (obj == 0) return false;
    for (&w.tablets) |*t| if (t.* == obj) {
        t.* = 0;
        return true;
    };
    return false;
}

/// The tablet seat's news: a tablet or a tool added, kept for their
/// events; a pad (buttons, rings and strips) destroyed at once.
// ponytail: tablet pads left out; tablets' names and ids unread.
fn handleTabletSeat(w: *Window, opcode: u16, r: *wire.Reader) Error!void {
    const id = try r.uint();
    const c = w.link();
    switch (opcode) {
        op.tablet_seat_tablet_added => {
            c.objects.put(id, .zwp_tablet_v2);
            for (&w.tablets) |*t| if (t.* == 0) {
                t.* = id;
                return;
            };
            try c.request(id, op.tablet_destroy, .{}); // too many
        },
        op.tablet_seat_tool_added => {
            c.objects.put(id, .zwp_tablet_tool_v2);
            for (&w.tools) |*t| if (t.id == 0) {
                t.* = .{ .id = id };
                return;
            };
            try c.request(id, op.tool_destroy, .{}); // too many
        },
        op.tablet_seat_pad_added => {
            c.objects.put(id, .zwp_tablet_pad_v2);
            try c.request(id, op.pad_destroy, .{});
        },
        else => {},
    }
}

/// A tablet tool's event: its state changes, told as `pen` events of the
/// window it is near at the tool's frame.
fn handleTool(w: *Window, t: *PenTool, opcode: u16, r: *wire.Reader) Error!void {
    const st = &t.state;
    switch (opcode) {
        op.tool_type => {
            const kind = try r.uint();
            st.tool = if (kind >= 0x140 and kind <= 0x147) @fromBackingInt(@intCast(kind - 0x140)) else .pen;
        },
        op.tool_proximity_in => {
            _ = try r.uint(); // serial
            _ = try r.uint(); // tablet
            const over = w.windowOf(try r.uint()) orelse w;
            // From another window with no out between: that one hears
            // its leave (tablet-v2 lets a tool move without one).
            if (t.on) |was| if (was != over.inputWindow() and t.left == null) {
                t.left = was;
                t.left_at = .{ t.x, t.y };
            };
            t.on = over.inputWindow();
            t.origin = over.surfaceOrigin();
            t.pending.enter = true;
            t.pending.leave = false;
        },
        op.tool_proximity_out => t.pending.leave = true,
        op.tool_down => {
            // The latest input's serial, as a tap's: compositors take a
            // tool's down for a copy or a popup's grab (wlroots registers
            // it as a seat serial; Mutter grabs from a tablet).
            const serial = try r.uint();
            w.input_serial = serial;
            w.input_on = t.on;
            w.press_serial = serial;
            st.down = true;
            t.pending.down = true;
        },
        op.tool_up => {
            st.down = false;
            t.pending.up = true;
        },
        op.tool_motion => {
            t.x = @as(f32, @floatCast((try r.fixed()).toFloat())) + t.origin[0];
            t.y = @as(f32, @floatCast((try r.fixed()).toFloat())) + t.origin[1];
            t.pending.moved = true;
        },
        op.tool_pressure, op.tool_distance => {
            const v: f32 = @as(f32, @floatFromInt(@min(try r.uint(), 65535))) / 65535;
            if (opcode == op.tool_pressure) st.pressure = v else st.distance = v;
            t.pending.changed = true;
        },
        op.tool_tilt => {
            st.tilt_x = @floatCast((try r.fixed()).toFloat());
            st.tilt_y = @floatCast((try r.fixed()).toFloat());
            t.pending.changed = true;
        },
        op.tool_rotation => {
            st.rotation = @floatCast((try r.fixed()).toFloat());
            t.pending.changed = true;
        },
        op.tool_slider => {
            st.slider = @as(f32, @floatFromInt(std.math.clamp(try r.int(), -65535, 65535))) / 65535;
            t.pending.changed = true;
        },
        op.tool_button => {
            _ = try r.uint(); // serial
            const code = try r.uint();
            const pressed = try r.uint() == 1;
            if (t.button_count < max_pen_buttons) {
                t.buttons[t.button_count] = .{ .code = code, .pressed = pressed };
                t.button_count += 1;
            }
        },
        op.tool_frame => w.penFrame(t, try r.uint()),
        op.tool_removed => {
            if (t.on != null) {
                t.pending = .{ .leave = true };
                t.button_count = 0;
                w.penFrame(t, st.time);
            }
            try w.link().request(t.id, op.tool_destroy, .{});
            t.* = .{};
        },
        else => {},
    }
}

/// Tells a tool's frame: entering, touching, moving, its buttons,
/// lifting, leaving, in that order, each with its state at the frame's
/// end (in the window's pixels).
fn penFrame(w: *Window, t: *PenTool, time: u32) void {
    defer {
        t.pending = .{};
        t.button_count = 0;
        t.left = null;
    }
    if (t.left) |was| {
        var e = t.state;
        e.phase = .leave;
        e.x = t.left_at[0] * was.pixelScale();
        e.y = t.left_at[1] * was.pixelScale();
        e.time = time;
        e.mods = w.keys.currentMods();
        was.events.push(.{ .pen = e });
    }
    const to = t.on orelse return; // not near a window of ours
    const s = to.pixelScale();
    var p = t.state;
    p.x = t.x * s;
    p.y = t.y * s;
    p.time = time;
    p.mods = w.keys.currentMods();
    t.state.time = time;
    const n = t.pending;
    const tell = struct {
        fn f(win: *Window, base: Event.Pen, phase: Event.Pen.Phase) void {
            var e = base;
            e.phase = phase;
            win.events.push(.{ .pen = e });
        }
    }.f;
    if (n.enter) tell(to, p, .enter);
    if (n.down) tell(to, p, .down);
    const other = n.enter or n.down or n.up or n.leave or t.button_count > 0;
    if ((n.moved and !n.enter and !n.down) or (n.changed and !other)) tell(to, p, .motion);
    for (t.buttons[0..t.button_count]) |b| {
        var e = p;
        e.button = b.code;
        e.pressed = b.pressed;
        tell(to, e, .button);
    }
    if (n.up) tell(to, p, .up);
    if (n.leave) {
        tell(to, p, .leave);
        t.on = null;
    }
}

/// Gets the seat's keyboard when it has one, drops it when it goes.
fn seatKeyboard(w: *Window, has: bool) Error!void {
    if (has and w.keyboard == 0) {
        w.keyboard = try w.link().newObject(.wl_keyboard);
        try w.link().request(w.seat, op.seat_get_keyboard, .{w.keyboard});
    } else if (!has and w.keyboard != 0) {
        if (w.seat_bound >= 3) try w.link().request(w.keyboard, op.keyboard_release, .{});
        w.dropped_keyboard = w.keyboard;
        w.keyboard = 0;
        w.flushKeyboardLeave();
        if (w.keyboard_focus) w.keys.leave(&w.focusWindow().events);
        // A layer or lock surface is active only while it has the keys.
        if (w.keyboard_focus and (w.focusWindow().layer_surface != 0 or w.focusWindow().lock_surface != 0)) w.focusWindow().activated = false;
        w.keyboard_focus = false;
        w.keyboard_on = null;
    }
}

fn handleKeyboard(w: *Window, opcode: u16, r: *wire.Reader) Error!void {
    switch (opcode) {
        op.keyboard_keymap => {
            const format = try r.uint();
            const size = try r.uint();
            // The fd comes with the message whatever its format: take it.
            const fd = w.link().takeFd() orelse return error.ProtocolError;
            defer _ = linux.close(fd);
            if (format != 1) return; // 1: xkb_v1; 0: no keymap
            w.readKeymap(fd, size);
        },
        op.keyboard_enter => {
            _ = try r.uint(); // serial
            // Which of the app's windows: keys go there until a leave.
            // A popup's (a menu's grab takes the focus) are its window's.
            const surface = try r.uint();
            w.keyboard_on = (w.windowOf(surface) orelse w).inputWindow();
            w.keyboard_focus = true;
            // A layer surface has no configure states: the keyboard is it.
            if (w.keyboard_on.?.layer_surface != 0 or w.keyboard_on.?.lock_surface != 0) w.keyboard_on.?.activated = true;
            if (w.keyboard_leaving == w.keyboard_on and w.keyboard_left != surface) {
                w.keyboard_leaving = null; // back to the window it left: nothing to tell
                return;
            }
            w.flushKeyboardLeave();
            // The keys already held come along; they get no events (they
            // were pressed elsewhere).
            w.keys.enter(&w.focusWindow().events);
        },
        op.keyboard_leave => {
            // Told at the end of this batch of events, unless an enter
            // to the same window (its popup) comes first.
            w.flushKeyboardLeave();
            w.keyboard_leaving = w.focusWindow();
            if (w.focusWindow().layer_surface != 0 or w.focusWindow().lock_surface != 0) w.focusWindow().activated = false;
            _ = try r.uint(); // serial
            w.keyboard_left = try r.uint();
            w.keyboard_focus = false;
            w.keyboard_on = null;
        },
        op.keyboard_key => {
            const serial = try r.uint();
            _ = try r.uint(); // time
            const code = try r.uint();
            const state = try r.uint();
            if (state == 1) {
                w.input_serial = serial;
                w.input_on = w.keyboard_on;
            }
            // 1 pressed; 0 released (2, repeated, only from v10).
            w.keys.key(&w.focusWindow().events, code, state == 1, now());
        },
        op.keyboard_modifiers => {
            _ = try r.uint(); // serial
            const depressed = try r.uint();
            const latched = try r.uint();
            const locked = try r.uint();
            w.keys.modifiers(depressed, latched, locked, try r.uint());
        },
        op.keyboard_repeat_info => {
            const rate = try r.int();
            w.keys.repeatInfo(rate, try r.int());
        },
        else => {},
    }
}

/// Reads the keymap from the compositor's fd: mapped read-only, private
/// (compositors may share one sealed memfd with every client).
fn readKeymap(w: *Window, fd: linux.fd_t, size: u32) void {
    if (size == 0 or size > keyboard_max_keymap) {
        std.log.scoped(.wayland).warn("keymap of {d} bytes ignored", .{size});
        return;
    }
    // Map no more than the file holds: pages past its end fault (SIGBUS)
    // when read, and the size is the compositor's word.
    const end = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(end) != .SUCCESS or end == 0) {
        std.log.scoped(.wayland).warn("keymap fd has no size", .{});
        return;
    }
    const len: usize = @intCast(@min(size, end));
    const addr = linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(addr) != .SUCCESS) {
        std.log.scoped(.wayland).warn("keymap not mapped: {t}", .{linux.errno(addr)});
        return;
    }
    const bytes: [*]const u8 = @ptrFromInt(addr);
    defer _ = linux.munmap(bytes, len);
    w.keys.setKeymap(bytes[0..len]);
}

const keyboard_max_keymap = @import("keyboard.zig").max_keymap_size;

/// Monotonic milliseconds, for key repeat.
fn now() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

/// Turns a wl_pointer event into `Event`s. Coordinates arrive in
/// surface-local logical units and leave in pixels.
/// The pointer is the first window's; its events go to the window it
/// entered (`pointer_on`), in that window's pixels.
fn handlePointer(w: *Window, opcode: u16, r: *wire.Reader) Error!void {
    var crossed = false; // back on the window it just left: no leave, no enter
    if (opcode == op.pointer_enter) {
        w.enter_serial = try r.uint();
        const surface = try r.uint();
        const over = w.windowOf(surface) orelse w;
        // A popup's input is its window's, at the popup's place there.
        w.pointer_on = over.inputWindow();
        const at = over.surfaceOrigin();
        w.pointer_dx = at[0];
        w.pointer_dy = at[1];
        crossed = w.pointer_leaving == w.pointer_on and w.pointer_left != surface;
        if (crossed) w.pointer_leaving = null else w.flushLeave();
    }
    const to = w.pointer_on orelse w;
    const scale = to.pixelScale();
    switch (opcode) {
        op.pointer_enter, op.pointer_motion => {
            if (opcode == op.pointer_motion) _ = try r.uint(); // time
            w.pointer_x = @floatCast((try r.fixed()).toFloat());
            w.pointer_y = @floatCast((try r.fixed()).toFloat());
            const at: Event.Point = .{ .x = (w.pointer_x + w.pointer_dx) * scale, .y = (w.pointer_y + w.pointer_dy) * scale };
            to.events.push(if (opcode == op.pointer_enter and !crossed) .{ .pointer_enter = at } else .{ .pointer_motion = at });
            if (opcode == op.pointer_enter) {
                w.pointer_inside = true;
                w.cursor_sent = 0;
                try w.applyCursor(); // each enter needs the shape again
            }
        },
        op.pointer_leave => {
            _ = try r.uint(); // serial
            w.flushScroll();
            w.pointer_inside = false;
            // Told at the frame, unless an enter to the same window
            // (its popup) comes first.
            w.flushLeave();
            w.pointer_leaving = to;
            w.pointer_left = try r.uint();
            w.pointer_on = null;
        },
        op.pointer_button => {
            const serial = try r.uint();
            const time = try r.uint();
            const code = try r.uint();
            const pressed = (try r.uint()) == 1;
            if (pressed) {
                w.input_serial = serial;
                w.input_on = w.pointer_on;
                w.press_serial = serial;
            }
            to.events.push(.{ .pointer_button = .{ .button = mouseButton(code), .pressed = pressed, .x = (w.pointer_x + w.pointer_dx) * scale, .y = (w.pointer_y + w.pointer_dy) * scale, .time = time, .mods = w.keys.currentMods() } });
        },
        op.pointer_axis => {
            _ = try r.uint(); // time
            const axis = try r.uint();
            const px = @as(f32, @floatCast((try r.fixed()).toFloat())) * scale;
            switch (axis) {
                0 => w.scroll.y += px,
                1 => w.scroll.x += px,
                else => return, // not an axis wl_pointer has
            }
            w.scroll_pending = true;
            // Before v5 there are no frames: each axis event stands alone.
            if (w.seat_bound < 5) w.flushScroll();
        },
        op.pointer_axis_source => w.scroll.source = switch (try r.uint()) {
            0 => .wheel,
            1 => .finger,
            2 => .continuous,
            3 => .wheel_tilt,
            else => .unknown,
        },
        op.pointer_axis_discrete, op.pointer_axis_value120 => {
            const axis = try r.uint();
            var steps: f32 = @floatFromInt(try r.int());
            if (opcode == op.pointer_axis_value120) steps /= 120;
            switch (axis) {
                0 => w.scroll.steps_y += steps,
                1 => w.scroll.steps_x += steps,
                else => {},
            }
        },
        op.pointer_frame => {
            w.flushScroll();
            w.flushLeave();
        },
        else => {}, // axis_stop, axis_relative_direction: not needed yet
    }
}

/// Tells the window the pointer or keyboard left that it is gone, if
/// it hasn't come back.
fn flushLeave(w: *Window) void {
    if (w.pointer_leaving) |l| l.events.push(.pointer_leave);
    w.pointer_leaving = null;
}

fn flushKeyboardLeave(w: *Window) void {
    if (w.keyboard_leaving) |l| w.keys.leave(&l.events);
    w.keyboard_leaving = null;
}

/// The window whose frames hear this one's input: a popup's owner, else
/// itself.
fn inputWindow(w: *Window) *Window {
    return if (w.role) |r| r.owner else w;
}

/// Where this surface's top left corner is in the window it belongs
/// to, in logical pixels: a popup's place less its margin; 0 for a
/// toplevel.
fn surfaceOrigin(w: *const Window) [2]f32 {
    const r = w.role orelse return .{ 0, 0 };
    const at = boxOrigin(w);
    return .{ @floatFromInt(at[0] - r.sent.margin), @floatFromInt(at[1] - r.sent.margin) };
}

/// Where a popup's box is in its window, logical: the boxes it opens
/// from added up; 0 for a toplevel.
fn boxOrigin(w: *const Window) [2]i32 {
    const r = w.role orelse return .{ 0, 0 };
    const at = if (r.over) |o| boxOrigin(o) else [2]i32{ 0, 0 };
    return .{ at[0] + r.box[0], at[1] + r.box[1] };
}

/// Queues the gathered scroll, if any axis moved, and starts over.
fn flushScroll(w: *Window) void {
    if (w.scroll_pending) {
        var sc = w.scroll;
        sc.mods = w.keys.currentMods();
        (w.pointer_on orelse w).events.push(.{ .scroll = sc });
    }
    w.scroll = .{ .x = 0, .y = 0 };
    w.scroll_pending = false;
}

/// Linux input event codes (linux/input-event-codes.h) to buttons.
fn mouseButton(code: u32) Event.MouseButton {
    return switch (code) {
        0x110 => .left, // BTN_LEFT
        0x111 => .right,
        0x112 => .middle,
        0x113, 0x116 => .back, // BTN_SIDE, BTN_BACK
        0x114, 0x115 => .forward, // BTN_EXTRA, BTN_FORWARD
        else => .other,
    };
}

/// Queues a resize event when the pixel size or scale changed since the
/// last one. Nothing before the first configure: the size isn't known.
fn noteSize(w: *Window) void {
    if (!w.configured) return;
    const size: Event.Size = .{
        .width = w.pixelSize(w.width),
        .height = w.pixelSize(w.height),
        .scale = @as(f32, @floatFromInt(w.scale120)) / 120.0,
    };
    if (std.meta.eql(size, w.reported_size)) return;
    w.reported_size = size;
    w.events.push(.{ .resize = size });
}

/// True when the compositor is ready for a new frame: the frame callback
/// of the last `present` has fired. Drawing earlier wastes work on frames
/// nobody sees.
pub fn canDraw(w: *const Window) bool {
    // A lock surface draws nothing before its first configure is acked.
    return w.frame_callback == 0 and !w.gone and (w.lock_surface == 0 or w.configured);
}

/// Waits up to `timeout_ms` (null = forever) for compositor events and
/// handles them. Returns false on timeout. Sleeps in poll(2), so an idle
/// app uses no CPU; pass the time until the next timer (caret blink,
/// animation) as the timeout.
/// Also wakes for `watch_fds`, `wake_fd`, `app_fds` and the wall-clock
/// timer (`setWallTimer`).
pub fn wait(self: *Window, timeout_ms: ?i32) Error!bool {
    const w = self.root(); // one connection waited on for every window
    const timer = 2 + max_watched; // the wall-clock timer's
    const clip = timer + 1; // where the clipboard's fds start
    const prim = clip + data_device.poll_len; // the primary selection's
    const app = prim + data_device.poll_len; // where the app's start
    var all: [app + max_app_fds]linux.pollfd = undefined;
    const fds = all[0 .. app + @min(w.app_fds_len, max_app_fds)];
    @memcpy(fds[app..], w.app_fds[0 .. fds.len - app]);
    fds[0] = .{ .fd = w.link().fd, .events = linux.POLL.IN, .revents = 0 };
    fds[1] = .{ .fd = w.wake_fd, .events = linux.POLL.IN, .revents = 0 };
    for (fds[2..timer], w.watch_fds) |*p, fd| p.* = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }; // -1: ignored by poll
    fds[timer] = .{ .fd = w.wall.fd, .events = linux.POLL.IN, .revents = 0 };
    fds[clip..prim].* = w.clipboard.pollFds(); // pastes and drops being read, pastes written
    fds[prim..app].* = w.primary.pollFds();
    // A held key's next repeat, or a paste's source given up on, cuts
    // the wait short.
    var timeout: i32 = timeout_ms orelse -1;
    const t = now();
    for ([_]?i64{ w.keys.timeout(t), w.clipboard.timeout(t), w.primary.timeout(t) }) |due| if (due) |ms| {
        const soon: i32 = @intCast(std.math.clamp(ms, 0, std.math.maxInt(i32)));
        timeout = if (timeout < 0) soon else @min(timeout, soon);
    };
    while (true) {
        const rc = linux.poll(fds.ptr, fds.len, timeout);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
    // Compositor events first: a release already waiting cancels a repeat
    // that came due while the app was busy.
    const readable = fds[0].revents != 0;
    if (readable) try w.dispatch();
    const repeated = w.keys.tick(&w.focusWindow().events, now());
    // A drop's data goes to the window it was dropped on; pastes to the
    // focused one.
    const paste_to = &w.focusWindow().events;
    const pasted = w.clipboard.pump(fds[clip..prim], now(), paste_to, &(w.drag_on orelse w.focusWindow()).events);
    const primary_pasted = w.primary.pump(fds[prim..app], now(), paste_to, paste_to);
    var woken = false;
    for (fds[1..clip]) |p| woken = woken or p.revents != 0;
    for (fds[app..]) |p| woken = woken or p.revents != 0;
    return readable or repeated or pasted or primary_pasted or woken;
}

/// How many fds `watch_fds` holds.
pub const max_watched = 4;
/// How many of the app's fds `app_fds` holds (`Sources.max_polled`).
pub const max_app_fds = 80;

/// Part of a buffer, in pixels.
pub const Area = struct { x: i32, y: i32, width: i32, height: i32 };

/// Shows `f` in the window: attach its buffer, report `damage` (the
/// areas changed since the frame shown before; null for all of it), ask
/// for a frame callback, commit. The buffer stays busy until the compositor
/// releases it; `canDraw` is false until the frame callback fires.
pub fn present(w: *Window, f: Buffer, damage: ?[]const Area) Error!void {
    const b = &w.buffers[f.buffer];
    const c = w.link();
    // A popup is shown with its window's frames, paced by that one's.
    if (w.role == null) try w.askFrame();
    // Scale state is double-buffered: it applies with this commit.
    if (w.viewport != 0) {
        if (w.committed_width != w.width or w.committed_height != w.height) {
            try c.request(w.viewport, op.viewport_set_destination, .{ w.width, w.height });
        }
    } else if (w.committed_scale120 != w.scale120 and w.compositor_bound >= 3) {
        try c.request(w.surface, op.surface_set_buffer_scale, .{@as(i32, @intCast(w.scale120 / 120))});
    }
    w.committed_scale120 = w.scale120;
    w.committed_width = w.width;
    w.committed_height = w.height;
    try c.request(w.surface, op.surface_attach, .{ b.id, @as(i32, 0), @as(i32, 0) });
    if (w.compositor_bound >= 4) {
        const all = [_]Area{.{ .x = 0, .y = 0, .width = f.width, .height = f.height }};
        for (damage orelse &all) |d| try c.request(w.surface, op.surface_damage_buffer, .{ d.x, d.y, d.width, d.height });
    } else {
        // wl_surface.damage is in logical units; just damage everything.
        try c.request(w.surface, op.surface_damage, .{ @as(i32, 0), @as(i32, 0), f.width, f.height });
    }
    try c.request(w.surface, op.surface_commit, .{});
    w.configure_uncommitted = false;
    b.busy = true;
}

/// Whether the window has state only a `present` sends: a configure
/// acked but not committed yet, or a scale or size the compositor hasn't
/// been told. Then the next frame should be presented even when it draws
/// the same.
pub fn needsCommit(w: *const Window) bool {
    return w.configure_uncommitted or w.committed_scale120 != w.scale120 or
        w.committed_width != w.width or w.committed_height != w.height;
}

/// Waits for the next frame without showing anything new: asks for a
/// frame callback and commits. For frames that changed nothing, so an
/// animating app is still paced by the display. `canDraw` is false until
/// the callback fires.
pub fn requestFrame(w: *Window) Error!void {
    if (w.frame_callback != 0 or w.retired or w.gone) return;
    try w.askFrame();
    try w.link().request(w.surface, op.surface_commit, .{});
}

/// Asks for a frame callback with the next commit, unless one is pending.
fn askFrame(w: *Window) Error!void {
    if (w.frame_callback != 0) return;
    w.frame_callback = try w.link().newObject(.wl_callback);
    try w.link().request(w.surface, op.surface_frame, .{w.frame_callback});
}

/// (Re)creates the shared memory pool and both buffers at the window size.
fn createPool(w: *Window, width: i32, height: i32) Error!void {
    w.destroyPool();
    const stride = @as(usize, @intCast(width)) * 4;
    const buffer_size = stride * @as(usize, @intCast(height));
    const size = buffer_size * w.buffers.len;

    // The id first: nothing to undo if ids have run out.
    const pool_id = try w.link().newObject(.wl_shm_pool);
    // An anonymous in-memory file both sides can map.
    const fd: linux.fd_t = @intCast(try sys(linux.memfd_create("z-ui-shm", linux.MFD.CLOEXEC)));
    defer _ = linux.close(fd); // the compositor gets its own copy over the socket
    _ = try sys(linux.ftruncate(fd, @intCast(size)));
    const addr = try sys(linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0));
    w.pool = .{
        .id = pool_id,
        .mem = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(addr))[0..size],
        .width = width,
        .height = height,
    };
    try w.link().request(w.shm, op.shm_create_pool, .{ w.pool.id, Connection.Fd{ .fd = fd }, @as(i32, @intCast(size)) });
    for (&w.buffers, 0..) |*b, i| {
        b.* = .{ .id = try w.link().newObject(.wl_buffer), .offset = buffer_size * i };
        try w.link().request(w.pool.id, op.shm_pool_create_buffer, .{
            b.id, @as(i32, @intCast(b.offset)), width, height,
            @as(i32, @intCast(stride)), @as(u32, 0), // format 0 = argb8888, always supported
        });
    }
}

fn destroyPool(w: *Window) void {
    if (w.pool.id == 0) return;
    // Destroying buffers the compositor still holds is allowed: it keeps
    // its own mapping of the memory until it is done.
    for (&w.buffers) |*b| {
        w.link().request(b.id, op.buffer_destroy, .{}) catch {};
        b.* = .{};
    }
    w.link().request(w.pool.id, op.shm_pool_destroy, .{}) catch {};
    _ = linux.munmap(w.pool.mem.ptr, w.pool.mem.len);
    w.pool = .{};
}

/// Raw syscall result (memfd_create, ftruncate, mmap) to value: ENOMEM
/// is out of memory, any other failure (EMFILE...) a system resource.
fn sys(rc: usize) error{ OutOfMemory, SystemResources }!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .NOMEM => error.OutOfMemory,
        else => error.SystemResources,
    };
}

/// Blocks until the compositor sends something, then handles every
/// complete message received.
pub fn dispatch(w: *Window) Error!void {
    var globals: Globals = .{};
    try w.root().dispatchWith(&globals);
}

/// Registry names of the globals we need, filled in by global events.
const Globals = struct {
    compositor: ?Global = null,
    wm_base: ?Global = null,
    shm: ?Global = null,
    fractional_manager: ?Global = null,
    viewporter: ?Global = null,
    seat: ?Global = null,
    cursor_shape_manager: ?Global = null,
    pointer_gestures: ?Global = null,
    tablet_manager: ?Global = null,
    data_device_manager: ?Global = null,
    primary_manager: ?Global = null,
    text_input_manager: ?Global = null,
    decoration_manager: ?Global = null,
    activation: ?Global = null,
    exporter: ?Global = null,
    wm_dialog: ?Global = null,
    foreign_list: ?Global = null,
    foreign_manager: ?Global = null,
    xdg_output_manager: ?Global = null,
    layer_shell: ?Global = null,
    lock_manager: ?Global = null,
};

const Global = struct { name: u32, version: u32 };

fn bind(w: *Window, g: Global, interface: []const u8, max_version: u32) Error!u32 {
    const id = if (std.meta.stringToEnum(trace.Interface, interface)) |i| try w.link().newObject(i) else try w.link().newId();
    try w.link().request(w.registry, op.registry_bind, .{ g.name, interface, @min(g.version, max_version), id });
    return id;
}

/// A sync and its answer, waiting `exit_sync_ms` at most, events read
/// meanwhile dropped: the app is going.
fn syncBeforeExit(w: *Window) void {
    w.unlock_unsynced = false;
    w.sync_callback = w.link().newObject(.wl_callback) catch return;
    w.link().request(display_id, op.display_sync, .{w.sync_callback}) catch return;
    const deadline = now() + exit_sync_ms;
    while (w.sync_callback != 0) if (!w.exitStep(deadline)) return;
}

/// At exit: waits for the compositor alone (not the app's fds or wakes,
/// which could end the wait early or spin it) until `deadline`, then
/// handles what came, events dropped. False once the time's up or the
/// connection failed.
fn exitStep(w: *Window, deadline: i64) bool {
    const left = deadline - now();
    if (left <= 0) return false;
    var fds = [1]linux.pollfd{.{ .fd = w.link().fd, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&fds, 1, @intCast(left));
    if (linux.errno(rc) == .INTR) return true;
    if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
    w.dispatch() catch return false;
    while (w.nextEvent()) |_| {}
    return true;
}

const exit_sync_ms = 500;

/// A lock withdrawn and not yet answered when the app goes: waits
/// `exit_sync_ms` at most for its `locked` (unlocked then) or `finished`,
/// so an app that unlocked and quit doesn't leave the session locked.
fn answerWithdrawn(w: *Window) void {
    const deadline = now() + exit_sync_ms;
    while (w.session_lock != 0) if (!w.exitStep(deadline)) return;
}

/// Sends wl_display.sync and handles events until its callback fires:
/// everything the compositor sent before that is then processed.
fn roundtrip(w: *Window, globals: *Globals) Error!void {
    w.sync_callback = try w.link().newObject(.wl_callback);
    try w.link().request(display_id, op.display_sync, .{w.sync_callback});
    while (w.sync_callback != 0) try w.dispatchWith(globals);
}

fn dispatchWith(w: *Window, globals: *Globals) Error!void {
    try w.link().receive();
    while (try w.link().nextMessage()) |m| try w.handle(m, globals);
    // A leave not followed by an enter to the same window is one.
    w.flushLeave();
    w.flushKeyboardLeave();
}

fn handle(w: *Window, m: Connection.Message, globals: *Globals) Error!void {
    var r = wire.Reader.init(m.bytes);
    const obj = m.header.object;
    const opcode = m.header.opcode;
    const clip_to = w.clipboardTarget(obj, opcode, r);

    if (obj == display_id and opcode == op.display_error) {
        const object = try r.uint();
        const code = try r.uint();
        const msg = (try r.string()) orelse "";
        // warn, not err: the caller gets error.ProtocolError and decides.
        std.log.scoped(.wayland).warn("protocol error on object {d}, code {d}: {s}", .{ object, code, msg });
        return error.ProtocolError;
    } else if (obj == w.registry and opcode == op.registry_global) {
        const name = try r.uint();
        const interface = (try r.string()) orelse return;
        const version = try r.uint();
        const g: Global = .{ .name = name, .version = version };
        if (std.mem.eql(u8, interface, "wl_compositor")) globals.compositor = g;
        if (std.mem.eql(u8, interface, "xdg_wm_base")) globals.wm_base = g;
        if (std.mem.eql(u8, interface, "wl_shm")) globals.shm = g;
        if (std.mem.eql(u8, interface, "wp_fractional_scale_manager_v1")) globals.fractional_manager = g;
        if (std.mem.eql(u8, interface, "wp_viewporter")) globals.viewporter = g;
        if (std.mem.eql(u8, interface, "wl_seat") and globals.seat == null) globals.seat = g;
        if (std.mem.eql(u8, interface, "wp_cursor_shape_manager_v1")) globals.cursor_shape_manager = g;
        if (std.mem.eql(u8, interface, "zwp_pointer_gestures_v1")) globals.pointer_gestures = g;
        if (std.mem.eql(u8, interface, "zwp_tablet_manager_v2")) globals.tablet_manager = g;
        if (std.mem.eql(u8, interface, "wl_data_device_manager")) globals.data_device_manager = g;
        if (std.mem.eql(u8, interface, "zwp_primary_selection_device_manager_v1")) globals.primary_manager = g;
        if (std.mem.eql(u8, interface, "zwp_text_input_manager_v3")) globals.text_input_manager = g;
        if (std.mem.eql(u8, interface, "zxdg_decoration_manager_v1")) globals.decoration_manager = g;
        if (std.mem.eql(u8, interface, "xdg_activation_v1")) globals.activation = g;
        if (std.mem.eql(u8, interface, "zxdg_exporter_v2")) globals.exporter = g;
        if (std.mem.eql(u8, interface, "xdg_wm_dialog_v1")) globals.wm_dialog = g;
        if (std.mem.eql(u8, interface, "ext_foreign_toplevel_list_v1")) globals.foreign_list = g;
        if (std.mem.eql(u8, interface, "zwlr_foreign_toplevel_manager_v1")) globals.foreign_manager = g;
        if (std.mem.eql(u8, interface, "zxdg_output_manager_v1")) globals.xdg_output_manager = g;
        if (std.mem.eql(u8, interface, "zwlr_layer_shell_v1")) globals.layer_shell = g;
        if (std.mem.eql(u8, interface, "ext_session_lock_manager_v1")) globals.lock_manager = g;
        if (std.mem.eql(u8, interface, "wl_output")) try w.root().outputs.add(w.link(), w.registry, name, version);
    } else if (obj == w.registry and opcode == op.registry_global_remove) {
        // A lock surface's output gone: so is the surface.
        if (try w.root().outputs.remove(w.link(), try r.uint())) |out| if (out != 0) {
            for (w.root().others.items) |o| if (o.lock_surface != 0 and o.lock_output == out) o.endSurface();
        };
    } else if (obj == w.session_lock and obj != 0 and opcode == op.lock_locked) {
        w.lock_state = .locked;
        if (w.lock_withdrawn) try w.unlock();
    } else if (obj == w.session_lock and obj != 0 and opcode == op.lock_finished) {
        // Refused, or ended by the compositor: the lock object goes, by
        // the request its state allows.
        log.info("the session lock ended ({t})", .{w.lock_state});
        try w.link().request(obj, if (w.lock_state == .locked) op.lock_unlock_and_destroy else op.lock_destroy, .{});
        w.endLock();
    } else if (obj == w.sync_callback and opcode == op.callback_done) {
        w.sync_callback = 0;
    } else if (obj == w.wm_base and opcode == op.wm_base_ping) {
        // Unanswered pings make the compositor mark us "not responding".
        try w.link().request(w.wm_base, op.wm_base_pong, .{try r.uint()});
    } else if (w.windowOf(obj)) |t| {
        try t.handleSurface(obj, opcode, &r);
    } else if (try w.clipboard.handle(w.link(), obj, opcode, &r, &clip_to.events, clip_to.pixelScale(), now())) {
        // a clipboard object's event: handled
    } else if (try w.primary.handle(w.link(), obj, opcode, &r, &w.focusWindow().events, 1, now())) {
        // the primary selection's: handled
    } else if (try w.root().outputs.handle(obj, opcode, &r)) {
        // an output's or its xdg_output's (outputs.zig)
    } else if (try w.root().foreign.handle(w.link(), w.keys.gpa, obj, opcode, &r)) {
        // a window listed, changed or gone (foreign.zig)
    } else if (try w.text_input.handle(w.link(), w.keys.gpa, obj, opcode, &r, &w.focusWindow().events)) {
        // the input method's: handled
    } else if (obj == w.seat and opcode == op.seat_capabilities) {
        const caps = try r.uint();
        try w.seatKeyboard(caps & 2 != 0);
        try w.seatTouch(caps & 4 != 0);
        const has_pointer = caps & 1 != 0;
        if (has_pointer and w.pointer == 0) {
            w.pointer = try w.link().newObject(.wl_pointer);
            try w.link().request(w.seat, op.seat_get_pointer, .{w.pointer});
            if (w.gestures != 0) {
                w.swipe = try w.link().newObject(.zwp_pointer_gesture_swipe_v1);
                try w.link().request(w.gestures, op.gestures_get_swipe, .{ w.swipe, w.pointer });
                w.pinch = try w.link().newObject(.zwp_pointer_gesture_pinch_v1);
                try w.link().request(w.gestures, op.gestures_get_pinch, .{ w.pinch, w.pointer });
            }
            if (w.cursor_shape_manager != 0) {
                w.cursor_device = try w.link().newObject(.wp_cursor_shape_device_v1);
                try w.link().request(w.cursor_shape_manager, op.cursor_shape_manager_get_pointer, .{ w.cursor_device, w.pointer });
            }
        } else if (!has_pointer and w.pointer != 0) {
            w.dropGestures();
            if (w.cursor_device != 0) try w.link().request(w.cursor_device, op.cursor_shape_device_destroy, .{});
            w.cursor_device = 0;
            if (w.seat_bound >= 3) try w.link().request(w.pointer, op.pointer_release, .{});
            w.pointer = 0;
            // The compositor needn't send leave first; the app still
            // needs to hear the pointer is gone.
            w.flushLeave();
            if (w.pointer_inside) (w.pointer_on orelse w).events.push(.pointer_leave);
            w.pointer_inside = false;
            w.pointer_on = null;
            w.scroll = .{ .x = 0, .y = 0 };
            w.scroll_pending = false;
        }
    } else if (obj == w.pointer and obj != 0) {
        try w.handlePointer(opcode, &r);
    } else if (obj == w.tablet_seat and obj != 0) {
        try w.handleTabletSeat(opcode, &r);
    } else if (w.toolOf(obj)) |t| {
        try w.handleTool(t, opcode, &r);
    } else if (opcode == op.tablet_removed and w.forgetTablet(obj)) {
        try w.link().request(obj, op.tablet_destroy, .{});
    } else if (obj == w.touch and obj != 0) {
        try w.handleTouch(opcode, &r);
    } else if ((obj == w.swipe or obj == w.pinch) and obj != 0) {
        try w.handleGesture(if (obj == w.swipe) .swipe else .pinch, opcode, &r);
    } else if (obj == w.keyboard and obj != 0) {
        try w.handleKeyboard(opcode, &r);
    } else if (obj == w.dropped_keyboard and obj != 0 and opcode == op.keyboard_keymap) {
        // Sent before the compositor saw the release: its fd must still
        // be taken, or the next keymap would get it.
        if (w.link().takeFd()) |fd| _ = linux.close(fd);
    }
    // Everything else (wl_display.delete_id, surface enter/leave, ...) is
    // not needed yet and ignored.
}

/// Handles an event for this window's surface, role, frame callback or
/// buffer (`windowOf`): every window's come through the first's
/// connection.
fn handleSurface(w: *Window, obj: u32, opcode: u16, r: *wire.Reader) Error!void {
    for (w.launch_pending[0..w.launch_n], 0..) |p, k| if (p.obj == obj and opcode == op.token_done) {
        const token = (try r.string()) orelse "";
        const c = w.link();
        try c.request(obj, op.token_destroy, .{});
        std.mem.copyForwards(@TypeOf(p), w.launch_pending[k .. w.launch_n - 1], w.launch_pending[k + 1 .. w.launch_n]);
        w.launch_n -= 1;
        _ = w.launch_answers.push(.{ .request = p.request, .token = launch.Token.of(p.request, .xdg_activation, token) });
        return;
    };
    if (obj == w.raise_token and opcode == op.token_done) {
        const token = (try r.string()) orelse "";
        const c = w.link();
        try c.request(obj, op.token_destroy, .{});
        w.raise_token = 0;
        if (token.len > 0) try w.activate(token);
    } else if (obj == w.exported and opcode == op.exported_handle) {
        const h = (try r.string()) orelse "";
        // Into a D-Bus string and a portal's parent: printable ASCII only.
        const printable = for (h) |ch| {
            if (ch < 0x21 or ch > 0x7e) break false;
        } else true;
        if (h.len == 0 or h.len > max_handle or !printable) {
            log.info("xdg-foreign: a handle of {d} bytes refused", .{h.len});
            return;
        }
        @memcpy(w.handle_buf[0..h.len], h);
        w.handle_len = h.len;
    } else if (obj == w.fractional and opcode == op.fractional_preferred_scale) {
        w.scale120 = clampScale(try r.uint());
        w.noteSize();
        try w.root().applyCursor(); // a themed cursor at the new size
    } else if (obj == w.surface and opcode == op.surface_preferred_buffer_scale) {
        // Integer fallback; fractional scale wins when available. The
        // event is v6; from an older wl_compositor, and with no
        // set_buffer_scale (v3) to answer it, it is ignored.
        if (w.fractional == 0 and w.compositor_bound >= 6) w.scale120 = clampScale(@as(u64, @intCast(@max(1, try r.int()))) * 120);
        w.noteSize();
        try w.root().applyCursor();
    } else if (obj == w.frame_callback and opcode == op.callback_done) {
        w.frame_callback = 0;
    } else if (obj == w.toplevel and opcode == op.toplevel_configure) {
        // Applied when the matching xdg_surface.configure arrives.
        w.pending_width = try r.int();
        w.pending_height = try r.int();
        // states: an array of u32 (native order); a stray tail is ignored.
        const states = try r.array();
        w.pending_activated = false;
        w.pending_state = .{};
        const s = &w.pending_state;
        var i: usize = 0;
        while (i + 4 <= states.len) : (i += 4) switch (std.mem.readInt(u32, states[i..][0..4], builtin.cpu.arch.endian())) {
            op.state_activated => w.pending_activated = true,
            op.state_maximized => s.maximized = true,
            op.state_fullscreen => s.fullscreen = true,
            op.state_tiled_left => s.tiled.left = true,
            op.state_tiled_right => s.tiled.right = true,
            op.state_tiled_top => s.tiled.top = true,
            op.state_tiled_bottom => s.tiled.bottom = true,
            else => {}, // resizing, suspended, constrained_*: not used
        };
    } else if (obj == w.toplevel and opcode == op.toplevel_wm_capabilities) {
        // Only what is listed is supported; unknown values are ignored.
        const caps = try r.array();
        w.capabilities = .{ .window_menu = false, .maximize = false, .fullscreen = false, .minimize = false };
        var i: usize = 0;
        while (i + 4 <= caps.len) : (i += 4) switch (std.mem.readInt(u32, caps[i..][0..4], builtin.cpu.arch.endian())) {
            op.capability_window_menu => w.capabilities.window_menu = true,
            op.capability_maximize => w.capabilities.maximize = true,
            op.capability_fullscreen => w.capabilities.fullscreen = true,
            op.capability_minimize => w.capabilities.minimize = true,
            else => {},
        };
    } else if (obj == w.layer_surface and obj != 0 and opcode == op.layer_surface_configure) {
        const serial = try r.uint();
        // 0 is the app's to pick: the size asked. Nonsense kept sane.
        w.pending_width = @intCast(@min(try r.uint(), max_pixels));
        w.pending_height = @intCast(@min(try r.uint(), max_pixels));
        if (w.pending_width > 0) w.width = w.pending_width;
        if (w.pending_height > 0) w.height = w.pending_height;
        w.pickSize();
        try w.link().request(w.layer_surface, op.layer_surface_ack_configure, .{serial});
        w.configure_uncommitted = true;
        w.configured = true;
        w.noteSize(); // the first resize event, now that it's configured
    } else if (obj == w.layer_surface and obj != 0 and opcode == op.layer_surface_closed) {
        // Ended by the compositor (its output gone): nothing more on it.
        w.endSurface();
    } else if (obj == w.lock_surface and obj != 0 and opcode == op.lock_surface_configure) {
        const serial = try r.uint();
        // The size it must be drawn at; nonsense kept sane.
        w.pending_width = @intCast(std.math.clamp(try r.uint(), 1, max_pixels));
        w.pending_height = @intCast(std.math.clamp(try r.uint(), 1, max_pixels));
        w.width = w.pending_width;
        w.height = w.pending_height;
        try w.link().request(w.lock_surface, op.lock_surface_ack_configure, .{serial});
        w.configure_uncommitted = true;
        w.configured = true;
        w.noteSize();
    } else if (obj == w.decoration and obj != 0 and opcode == op.decoration_configure) {
        // Applied with the xdg_surface.configure that follows.
        w.pending_decorations = if (try r.uint() == op.decoration_server_side) .server else .client;
    } else if (obj == w.toplevel and opcode == op.toplevel_close) {
        w.events.push(.close);
    } else if (obj == w.xdg_popup and opcode == op.popup_configure) {
        // Applied when the matching xdg_surface.configure arrives.
        w.role.?.pending = .{ try r.int(), try r.int(), try r.int(), try r.int() };
    } else if (obj == w.xdg_popup and opcode == op.popup_done) {
        const role = &w.role.?;
        role.done = true;
        role.owner.popup_changes +%= 1;
    } else if (obj == w.xdg_surface and w.role != null and opcode == op.xdg_surface_configure) {
        const role = &w.role.?;
        // A compositor's nonsense size is kept sane: at least a pixel,
        // the buffer within `max_pixels`.
        const m = role.sent.margin;
        role.box = role.pending;
        role.box[2] = std.math.clamp(role.box[2], 1, max_pixels - 2 * m);
        role.box[3] = std.math.clamp(role.box[3], 1, max_pixels - 2 * m);
        w.width = role.box[2] + 2 * m;
        w.height = role.box[3] + 2 * m;
        // The box is where it was placed; the margin (a shadow) outside.
        try w.link().request(w.xdg_surface, op.xdg_surface_set_window_geometry, .{ m, m, role.box[2], role.box[3] });
        try w.link().request(w.xdg_surface, op.xdg_surface_ack_configure, .{try r.uint()});
        w.configure_uncommitted = true;
        w.configured = true;
        role.owner.popup_changes +%= 1;
    } else if (obj == w.xdg_surface and opcode == op.xdg_surface_configure) {
        w.activated = w.pending_activated;
        w.state = w.pending_state;
        w.decorations = w.pending_decorations;
        if (w.pending_width > 0) w.width = @min(w.pending_width, max_pixels);
        if (w.pending_height > 0) w.height = @min(w.pending_height, max_pixels);
        // A floating window's size is the one to come back to.
        const st = w.state;
        if (!st.maximized and !st.fullscreen and !st.tiled.any()) {
            if (w.pending_width > 0) w.restore_width = w.width;
            if (w.pending_height > 0) w.restore_height = w.height;
        }
        // 0 means "you choose": the restore size, the default at first.
        w.pickSize();
        try w.link().request(w.xdg_surface, op.xdg_surface_ack_configure, .{try r.uint()});
        w.configure_uncommitted = true;
        w.configured = true;
        w.noteSize();
    } else if (opcode == op.buffer_release) {
        for (&w.buffers) |*b| {
            if (b.id == obj and obj != 0) b.busy = false;
        }
    }
}

/// The window with the keyboard focus, or the first: where keys, text,
/// input methods' and pastes' events go.
fn focusWindow(w: *Window) *Window {
    return w.keyboard_on orelse w;
}

/// Pixels per logical unit.
fn pixelScale(w: *const Window) f32 {
    return @as(f32, @floatFromInt(w.scale120)) / 120;
}

/// Where a clipboard object's event goes: a drag from another app goes
/// to the window it entered (`wl_data_device.enter` names its surface),
/// kept while its drop is read (a later enter waits); our drag out's
/// end to the window it started from; the rest to the focused one.
fn clipboardTarget(w: *Window, obj: u32, opcode: u16, r: wire.Reader) *Window {
    if (obj != 0 and obj == w.clipboard.out.source) return w.drag_from orelse w.focusWindow();
    if (obj == 0 or obj != w.clipboard.device) return w.focusWindow();
    if (opcode == data_device.device_enter_opcode and !w.clipboard.drag.dropped) {
        var peek = r;
        _ = peek.uint() catch return w.focusWindow(); // serial
        const surface = peek.uint() catch return w.focusWindow();
        // ponytail: a drag over a popup goes to its window at the
        // popup's surface coordinates, not its place in the window.
        w.drag_on = (w.windowOf(surface) orelse w).inputWindow();
    }
    return w.drag_on orelse w.focusWindow();
}

/// Whether this window shows popups on surfaces of their own
/// (`syncPopups`): the compositor has xdg_wm_base v3 (reposition) and
/// a seat. Otherwise popups stay in the window.
pub fn canPopup(w: *const Window) bool {
    // ponytail: a layer surface's popups stay in it (no
    // zwlr_layer_surface_v1.get_popup yet).
    if (w.layer_surface != 0 or w.lock_surface != 0) return false;
    const first = w.root();
    return first.wm_base_bound >= 3 and first.seat != 0;
}

/// Most popups a window has open at once; more asked for are left out
/// (logged).
pub const max_popups = 16;

// ponytail: a popup draws at its toplevel's scale, not one of its own
// (wp_fractional_scale_v1 per popup); a popup on another output at
// another scale is drawn at the window's and scaled by the compositor.
// ponytail: input methods (zwp_text_input_v3) follow the keyboard
// focus's surface: while a menu's grab holds it, the window's text
// field gets no preedit; a combobox typed into with an IME would want
// its popup to take no grab.

/// Makes this window's popups on surfaces of their own what `asks`
/// says (`canPopup` first): each new one an xdg_popup placed by an
/// xdg_positioner (`WindowFrame.Popup`: next to its anchor on its side,
/// flipped, slid or shrunk by the compositor to stay on screen),
/// grabbing the pointer and keyboard with the latest press's serial
/// when it asks to and there was one; one whose anchor, size or side
/// changed repositioned; the rest destroyed, the topmost first. A
/// popup opening from another (`parent`) is made once that one shows
/// (`presentPopup`): call this again after presenting. A grabbing popup
/// the compositor closed (`Place.done`) stays closed until it is no
/// longer asked for; a tooltip's is made again. Where each went comes
/// back in `popupPlaces`, after a configure (`popup_changes` counts
/// them). Input on a popup comes as the window's, at its place there.
pub fn syncPopups(w: *Window, asks: []const WindowFrame.Popup) Error!void {
    const first = w.root();
    // Those not asked for, or asked differently: the newest first, so a
    // submenu goes before its menu (`close` takes a popup's own first).
    var i = first.others.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= first.others.items.len) continue;
        const p = first.others.items[i];
        const role = p.role orelse continue;
        if (role.owner != w) continue;
        const keep = for (asks) |a| {
            if (a.key != role.ask.key) continue;
            // One whose anchor left the popup it opens from is opened
            // again from the window (xdg-shell's anchor rule).
            const inside = if (role.over) |o| w.anchorWithin(o, a) else true;
            break a.parent == role.ask.parent and a.grab == role.ask.grab and !(role.done and !a.grab) and inside;
        } else false;
        if (!keep) p.close();
    }
    var count: usize = 0;
    for (first.others.items) |p| if (p.role) |role| if (role.owner == w) {
        count += 1;
    };
    for (asks) |a| {
        if (a.key == 0) continue;
        if (w.popupOf(a.key)) |p| {
            try p.reposition(a);
            continue;
        }
        var over: ?*Window = if (a.parent == 0) null else w.popupOf(a.parent) orelse continue;
        // The one it opens from must show first; the caller syncs again.
        if (over) |o| if (!o.role.?.mapped) continue;
        // xdg-shell: the anchor may not leave the parent's geometry. One
        // that does opens from the window, where it was asked (and, the
        // grab chain's end elsewhere, without a grab).
        if (over) |o| if (!w.anchorWithin(o, a)) {
            over = null;
        };
        if (count == max_popups) {
            log.warn("more than {d} popups open: one left out", .{max_popups});
            continue;
        }
        try w.openPopup(over, a);
        count += 1;
    }
}

/// This window's newest grabbing popup but `skip`, where its grab chain
/// ends; null for none (the window itself).
fn grabTop(w: *Window, skip: *const Window) ?*Window {
    const first = w.root();
    var i = first.others.items.len;
    while (i > 0) {
        i -= 1;
        const p = first.others.items[i];
        if (p == skip) continue;
        const role = p.role orelse continue;
        if (role.owner == w and role.grabbed and !role.done) return p;
    }
    return null;
}

/// This window's popup `key`; null for none.
fn popupOf(w: *Window, key: u64) ?*Window {
    for (w.root().others.items) |p| if (p.role) |role| if (role.owner == w and role.ask.key == key) return p;
    return null;
}

/// Closes this window's popups (a toplevel's) or those opening from it
/// (a popup's), the newest first.
fn closePopups(w: *Window) void {
    const first = w.root();
    var i = first.others.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= first.others.items.len) continue;
        const p = first.others.items[i];
        const role = p.role orelse continue;
        if (role.over == w or (role.over == null and role.owner == w)) p.close();
    }
}

/// Whether `a`'s anchor lies within `o`'s box, as xdg_positioner's
/// anchor rectangle must within its parent's window geometry.
fn anchorWithin(w: *const Window, o: *const Window, a: WindowFrame.Popup) bool {
    const r = w.positioned(o, a).anchor;
    const box = o.role.?.box;
    return r[0] >= 0 and r[1] >= 0 and r[0] + r[2] <= box[2] and r[1] + r[3] <= box[3];
}

/// `a` as the compositor gets it: logical pixels, the anchor relative
/// to the box of the popup it opens from (`over`), sizes at least 1.
fn positioned(w: *const Window, over: ?*const Window, a: WindowFrame.Popup) Positioned {
    const s = w.pixelScale();
    const at = if (over) |o| boxOrigin(o) else [2]i32{ 0, 0 };
    const x = toLogical(a.anchor.x, s);
    const y = toLogical(a.anchor.y, s);
    return .{
        .anchor = .{ x - at[0], y - at[1], @max(1, toLogical(a.anchor.x + a.anchor.w, s) - x), @max(1, toLogical(a.anchor.y + a.anchor.h, s) - y) },
        .size = .{ std.math.clamp(toLogical(a.width, s), 1, max_pixels), std.math.clamp(toLogical(a.height, s), 1, max_pixels) },
        .side = a.side,
        .gap = std.math.clamp(toLogical(a.gap, s), -max_pixels, max_pixels),
        .margin = std.math.clamp(toLogical(a.margin, s), 0, max_margin),
        .end = a.end,
    };
}

/// Widest margin around a popup's box (logical pixels): a shadow's.
const max_margin = 256;

/// Pixels to logical pixels, rounded; NaN is 0 and the rest kept within
/// `max_pixels` either way.
fn toLogical(px: f32, scale: f32) i32 {
    const v = px / scale;
    if (!(v == v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -max_pixels, max_pixels));
}

/// Sends an xdg_positioner for `p` and returns its id (destroy it once
/// used).
fn positioner(w: *Window, p: Positioned) Error!u32 {
    const c = w.link();
    const id = try c.newObject(.xdg_positioner);
    try c.request(w.root().wm_base, op.wm_base_create_positioner, .{id});
    // Aligned with the anchor's start, on its side; flipped to the other
    // side, then slid along it or shrunk, where it doesn't fit: what
    // `widgets.popup.place` does in a window.
    // Aligned with its end: the anchor's right corner, growing left.
    const anchor: u32, const gravity: u32, const constraint: u32, const dx: i32, const dy: i32 = switch (p.side) {
        .below => if (p.end) .{ 8, 6, 1 | 8 | 16 | 32, 0, p.gap } else .{ 6, 8, 1 | 8 | 16 | 32, 0, p.gap }, // bottom_left, bottom_right; slide_x, flip_y, resize
        .above => if (p.end) .{ 7, 5, 1 | 8 | 16 | 32, 0, -p.gap } else .{ 5, 7, 1 | 8 | 16 | 32, 0, -p.gap }, // top_left, top_right
        .right => .{ 7, 8, 2 | 4 | 16 | 32, p.gap, 0 }, // top_right, bottom_right; slide_y, flip_x, resize
        .left => .{ 5, 6, 2 | 4 | 16 | 32, -p.gap, 0 }, // top_left, bottom_left
    };
    try c.request(id, op.positioner_set_size, .{ p.size[0], p.size[1] });
    try c.request(id, op.positioner_set_anchor_rect, .{ p.anchor[0], p.anchor[1], p.anchor[2], p.anchor[3] });
    try c.request(id, op.positioner_set_anchor, .{anchor});
    try c.request(id, op.positioner_set_gravity, .{gravity});
    try c.request(id, op.positioner_set_constraint_adjustment, .{constraint});
    try c.request(id, op.positioner_set_offset, .{ dx, dy });
    // Placed again when its window moves or resizes.
    try c.request(id, op.positioner_set_reactive, .{});
    return id;
}

/// Opens a popup of this toplevel from `over` (or the window itself):
/// a surface with the xdg_popup role, committed with no buffer, so the
/// compositor answers with where it goes.
fn openPopup(w: *Window, over: ?*Window, a: WindowFrame.Popup) Error!void {
    const first = w.root();
    const gpa = first.keys.gpa;
    try first.others.ensureUnusedCapacity(gpa, 1);
    const p = try gpa.create(Window);
    const sent = w.positioned(over, a);
    p.* = .{
        .conn = undefined, // the first window's (`link`)
        .registry = first.registry,
        .parent = first,
        .keys = .init(gpa),
        .clipboard = .init(gpa, .clipboard),
        .primary = .init(gpa, .primary),
        .compositor = first.compositor,
        .compositor_bound = first.compositor_bound,
        .wm_base = first.wm_base,
        .shm = first.shm,
        .viewporter = first.viewporter,
        .seat = first.seat,
        .seat_bound = first.seat_bound,
        .scale120 = w.scale120,
        .role = .{ .owner = w, .over = over, .ask = a, .sent = sent },
    };
    first.others.appendAssumeCapacity(p);
    errdefer p.close();
    const c = first.link();
    p.surface = try c.newObject(.wl_surface);
    try c.request(p.compositor, op.compositor_create_surface, .{p.surface});
    // Drawn at its window's scale: with a viewport at a fractional one.
    if (p.viewporter != 0) {
        p.viewport = try c.newObject(.wp_viewport);
        try c.request(p.viewporter, op.viewporter_get_viewport, .{ p.viewport, p.surface });
    }
    p.xdg_surface = try c.newObject(.xdg_surface);
    try c.request(p.wm_base, op.wm_base_get_xdg_surface, .{ p.xdg_surface, p.surface });
    const pos = try p.positioner(sent);
    p.xdg_popup = try c.newObject(.xdg_popup);
    try c.request(p.xdg_surface, op.xdg_surface_get_popup, .{ p.xdg_popup, if (over) |o| o.xdg_surface else w.xdg_surface, pos });
    try c.request(pos, op.positioner_destroy, .{});
    // A grab needs the serial of the press that opened it; without one
    // (opened from code) the compositor would refuse and close it. It
    // must open from the end of the grab chain, else the compositor ends
    // the connection (not_the_topmost_popup, #921): elsewhere, no grab.
    if (a.grab and first.input_serial != 0 and w.grabTop(p) == over) {
        try c.request(p.xdg_popup, op.popup_grab, .{ p.seat, first.input_serial });
        p.role.?.grabbed = true;
    }
    try c.request(p.surface, op.surface_commit, .{});
}

/// Places the popup again when its anchor, size, side, gap or margin
/// changed (xdg_popup.reposition: the compositor answers with a
/// configure).
fn reposition(p: *Window, a: WindowFrame.Popup) Error!void {
    const role = &p.role.?;
    role.ask = a;
    const sent = role.owner.positioned(role.over, a);
    if (std.meta.eql(sent, role.sent)) return;
    const c = p.link();
    const pos = try p.positioner(sent);
    role.token +%= 1;
    try c.request(p.xdg_popup, op.popup_reposition, .{ pos, role.token });
    try c.request(pos, op.positioner_destroy, .{});
    role.sent = sent;
}

/// Where each of this window's popups is (`syncPopups`), in the
/// window's pixels; allocated with `gpa`.
pub fn popupPlaces(w: *Window, gpa: std.mem.Allocator) error{OutOfMemory}![]WindowFrame.Place {
    var out: std.ArrayList(WindowFrame.Place) = .empty;
    errdefer out.deinit(gpa);
    const s = w.pixelScale();
    for (w.root().others.items) |p| if (p.role) |role| if (role.owner == w) {
        const at = boxOrigin(p);
        try out.append(gpa, .{ .key = role.ask.key, .done = role.done, .box = if (!p.configured) null else .{
            .x = @as(f32, @floatFromInt(at[0])) * s,
            .y = @as(f32, @floatFromInt(at[1])) * s,
            .w = @as(f32, @floatFromInt(role.box[2])) * s,
            .h = @as(f32, @floatFromInt(role.box[3])) * s,
        } });
    };
    return out.toOwnedSlice(gpa);
}

/// A popup's buffer (`popupFrame`): `frame` to draw into, its top left
/// corner at `x`, `y` in the window's pixels (the box's place less the
/// margin), and whether it must be drawn whole and shown (`fresh`: new
/// buffers, a configure not committed yet).
pub const PopupFrame = struct { frame: Buffer, x: i32, y: i32, fresh: bool };

/// A buffer to draw popup `key` into, at its window's scale; null until
/// the compositor placed it, and once it closed it.
pub fn popupFrame(w: *Window, key: u64) Error!?PopupFrame {
    const p = w.popupOf(key) orelse return null;
    if (!p.configured or p.role.?.done) return null;
    p.scale120 = w.scale120;
    const at = p.surfaceOrigin();
    const s = w.pixelScale();
    return .{
        .frame = try p.frame(),
        .x = @intFromFloat(@round(at[0] * s)),
        .y = @intFromFloat(@round(at[1] * s)),
        .fresh = p.needsCommit() or p.pool.id == 0,
    };
}

/// Shows popup `key`'s frame (`popupFrame`), `damage` as `present`'s.
/// Popups opening from it can be made after this (`syncPopups`).
pub fn presentPopup(w: *Window, key: u64, f: Buffer, damage: ?[]const Area) Error!void {
    const p = w.popupOf(key) orelse return;
    try p.present(f, damage);
    p.role.?.mapped = true;
}

const testing = std.testing;

/// Test helper: a scripted compositor on the other end of a socket pair,
/// running on its own thread. It answers like a real compositor (only
/// after the client's request), learns object ids from the requests that
/// create them, and records every request it receives.
const Fake = struct {
    server: Connection,
    client: Connection,
    thread: std.Thread = undefined,
    with_wm_base: bool = true,
    error_on_registry: bool = false,
    /// Advertise wp_fractional_scale_manager_v1 + wp_viewporter and send
    /// this preferred scale (120ths) once asked. 0 = not advertised.
    fractional_scale: u32 = 0,
    /// Send wl_surface.preferred_buffer_scale with this value. 0 = don't.
    buffer_scale: i32 = 0,
    /// Size in the first configure; 0 lets the client choose.
    configure_size: [2]i32 = .{ 64, 32 },
    /// Advertise wl_seat and send these capabilities when the client
    /// binds it (1 pointer, 2 keyboard, 4 touch). 0 = no seat.
    seat_caps: u32 = 0,
    seat: u32 = 0,
    /// Advertise wp_cursor_shape_manager_v1 at this version. 0 = don't.
    cursor_shape: u32 = 0,
    /// Advertise zwp_pointer_gestures_v1.
    gestures: bool = false,
    /// Advertise zwp_tablet_manager_v2; the tablet seat the client got.
    tablet: bool = false,
    tablet_manager: u32 = 0,
    tablet_seat: u32 = 0,
    /// The wl_compositor version advertised.
    compositor_version: u32 = 7,
    /// Advertise wl_data_device_manager (v3).
    data_device: bool = false,
    /// Advertise zwp_primary_selection_device_manager_v1. Its offers are
    /// the ids from 0xff80_0000 the tests announce: a request with
    /// opcode 0 to one is `receive`, answered as a wl_data_offer's.
    primary: bool = false,
    primary_manager: u32 = 0,
    primary_device: u32 = 0,
    /// The client's latest zwp_primary_selection_source_v1.
    primary_source: u32 = 0,
    /// Advertise zxdg_decoration_manager_v1, and answer set_mode with
    /// this mode (1 client-side, 2 server-side); 0 = what was asked.
    decoration: bool = false,
    decoration_answer: u32 = 0,
    decoration_manager: u32 = 0,
    decoration_id: u32 = 0,
    /// The mode last asked for or answered; 0 = none yet.
    decoration_mode: u32 = 0,
    /// Send xdg_toplevel.wm_capabilities with these before the first
    /// configure. null = don't (an xdg_wm_base before v5).
    wm_capabilities: ?[]const u32 = null,
    /// Advertise xdg_activation_v1.
    activation: bool = false,
    activation_id: u32 = 0,
    /// The last xdg_activation_token_v1 made; its commit is answered
    /// with "fake-token-N".
    token_id: u32 = 0,
    tokens: u32 = 0,
    /// Advertise zxdg_exporter_v2; each export answered with a handle.
    exporter: bool = false,
    exporter_id: u32 = 0,
    exports: u32 = 0,
    /// The handle sent instead of "fake-handle-N".
    handle_text: ?[]const u8 = null,
    /// Advertise ext_foreign_toplevel_list_v1 and
    /// zwlr_foreign_toplevel_manager_v1 (v3); the ids the client bound.
    foreign_list: bool = false,
    foreign_manager: bool = false,
    /// zwlr_layer_shell_v1's version advertised; 0 none.
    layer_shell: u32 = 0,
    layer_shell_id: u32 = 0,
    /// What a layer surface's first configure says (0 the app's).
    layer_size: [2]u32 = .{ 0, 0 },
    /// Answer a layer surface's first commit with closed, no configure.
    layer_close_first: bool = false,
    /// ext_session_lock_manager_v1 offered; a lock refused (finished at
    /// once, never locked); the size lock surfaces are configured at.
    session_lock: bool = false,
    lock_refuse: bool = false,
    lock_manager_id: u32 = 0,
    lock_id: u32 = 0,
    lock_size: [2]u32 = .{ 1920, 1080 },
    /// A second output (global 22, "HDMI-1"), and its bound id.
    output2: bool = false,
    output2_id: u32 = 0,
    /// The name the wl_output (global 2) is given; null sends none.
    output_name: ?[]const u8 = "DP-1",
    output_id: u32 = 0,
    /// zxdg_output_manager_v1's version advertised (global 23); 0 none.
    /// Its id, and each get_xdg_output's new id and output, in order.
    xdg_output: u32 = 0,
    xdg_output_manager_id: u32 = 0,
    xdg_outputs: [32][2]u32 = undefined,
    xdg_outputs_len: u32 = 0,
    foreign_list_id: u32 = 0,
    foreign_manager_id: u32 = 0,
    /// Advertise xdg_wm_dialog_v1.
    wm_dialog: bool = false,
    wm_dialog_id: u32 = 0,
    /// Advertise zwp_text_input_manager_v3.
    text_input: bool = false,
    text_input_manager: u32 = 0,
    text_input_id: u32 = 0,
    /// What a paste from another client gives (wl_data_offer.receive).
    paste_text: []const u8 = "",
    /// Keep a receive's fd instead of writing it (a slow source).
    hold_receive: bool = false,
    held_fd: linux.fd_t = -1,
    data_device_manager: u32 = 0,
    data_device_id: u32 = 0,
    /// The client's latest wl_data_source.
    source: u32 = 0,
    /// A paster's fd to send the latest source when the client destroys
    /// it, as a compositor that sent `send` before it saw the destroy:
    /// the event arrives after the destroy, before the sync behind it.
    late_send_fd: linux.fd_t = -1,
    log: [256][64]u8 = undefined,
    log_len: usize = 0,
    // Ids learned from the client's requests.
    compositor: u32 = 0,
    wm_base: u32 = 0,
    shm: u32 = 0,
    fractional_manager: u32 = 0,
    viewporter: u32 = 0,
    viewport: u32 = 0,
    surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    /// The shm pool's fd, kept open so a test can read the client's pixels.
    pool_fd: linux.fd_t = -1,
    pool_size: usize = 0,
    configure_sent: bool = false,
    /// Toplevels after the first (`openWindow`): configured on their
    /// first commit with `others_size`.
    others: [8]Other = undefined,
    others_len: usize = 0,
    others_size: [2]i32 = .{ 0, 0 },
    /// The xdg_wm_base version advertised (popups' reposition is v3).
    wm_base_version: u32 = 7,
    /// The latest xdg_positioner and what it was set to.
    positioner: Positioner = .{},
    /// Added to where a popup goes, as a compositor's constraint
    /// adjustment (a slide) would.
    popup_shift: [2]i32 = .{ 0, 0 },
    /// Serial of the xdg_surface.configure sent for a popup.
    popup_serial: u32 = 70,
    /// Answer wl_surface.frame at once, and release a surface's buffer
    /// when the next is attached, as a compositor showing every frame.
    answer_frames: bool = false,
    /// Per surface, the buffer attached last (for `answer_frames`).
    attached: [16][2]u32 = @splat(.{ 0, 0 }),

    const Other = struct {
        surface: u32,
        xdg_surface: u32,
        toplevel: u32 = 0,
        configured: bool = false,
        /// Its xdg_popup, and the xdg_surface it opens from.
        popup: u32 = 0,
        over: u32 = 0,
        /// Where the compositor put it: x, y, width, height.
        place: [4]i32 = @splat(0),
        /// Its zwlr_layer_surface_v1, if it is one.
        layer: u32 = 0,
        /// Its ext_session_lock_surface_v1 and output, if it is one.
        lock: u32 = 0,
        lock_output: u32 = 0,
    };

    const Positioner = struct {
        id: u32 = 0,
        size: [2]i32 = @splat(0),
        rect: [4]i32 = @splat(0),
        anchor: u32 = 0,
        gravity: u32 = 0,
        constraint: u32 = 0,
        offset: [2]i32 = @splat(0),
        reactive: bool = false,

        /// Where a popup goes: at the anchor's point, towards the
        /// gravity, moved by the offset (no constraints).
        fn place(p: Positioner, shift: [2]i32) [4]i32 {
            const r = p.rect;
            const ax = switch (p.anchor) {
                4, 7, 8 => r[0] + r[2],
                3, 5, 6 => r[0],
                else => r[0] + @divTrunc(r[2], 2),
            };
            const ay = switch (p.anchor) {
                2, 6, 8 => r[1] + r[3],
                1, 5, 7 => r[1],
                else => r[1] + @divTrunc(r[3], 2),
            };
            const x = switch (p.gravity) {
                3, 5, 6 => ax - p.size[0],
                4, 7, 8 => ax,
                else => ax - @divTrunc(p.size[0], 2),
            };
            const y = switch (p.gravity) {
                1, 5, 7 => ay - p.size[1],
                2, 6, 8 => ay,
                else => ay - @divTrunc(p.size[1], 2),
            };
            return .{ x + p.offset[0] + shift[0], y + p.offset[1] + shift[1], p.size[0], p.size[1] };
        }
    };

    /// Sends xdg_popup.configure (where it went) and xdg_surface.configure.
    fn configurePopup(f: *Fake, o: *Other) !void {
        try f.server.request(o.popup, 0, .{ o.place[0], o.place[1], o.place[2], o.place[3] });
        try f.server.request(o.xdg_surface, 0, .{f.popup_serial});
    }

    fn init(f: *Fake) !void {
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
        f.client = .fromFd(sp[0]);
        f.server = .fromFd(sp[1]);
        f.thread = try std.Thread.spawn(.{}, run, .{f});
    }

    /// Waits for the client to disconnect, then closes the server end.
    fn join(f: *Fake) void {
        f.thread.join();
        f.server.close();
    }

    fn closePool(f: *Fake) void {
        if (f.pool_fd >= 0) _ = linux.close(f.pool_fd);
    }

    fn run(f: *Fake) void {
        f.serve() catch {};
    }

    fn serve(f: *Fake) !void {
        while (true) {
            const m = while (true) {
                if (try f.server.nextMessage()) |m| break m;
                try f.server.receive(); // ends with error.Disconnected
            };
            if (f.log_len == f.log.len) return error.TestLogFull;
            const n = @min(m.bytes.len, 64);
            @memcpy(f.log[f.log_len][0..n], m.bytes[0..n]);
            f.log_len += 1;
            var r = wire.Reader.init(m.bytes);
            const obj = m.header.object;
            const opcode = m.header.opcode;
            if (obj == 1 and opcode == 1) { // get_registry
                const registry = try r.uint();
                if (f.error_on_registry) {
                    try f.server.request(1, 0, .{ registry, @as(u32, 1), "bad thing" });
                    continue;
                }
                try f.server.request(registry, 0, .{ @as(u32, 1), "wl_compositor", f.compositor_version });
                try f.server.request(registry, 0, .{ @as(u32, 2), "wl_output", 4 }); // ignored
                if (f.seat_caps != 0) try f.server.request(registry, 0, .{ @as(u32, 7), "wl_seat", 9 });
                if (f.cursor_shape != 0) try f.server.request(registry, 0, .{ @as(u32, 8), "wp_cursor_shape_manager_v1", f.cursor_shape });
                if (f.gestures) try f.server.request(registry, 0, .{ @as(u32, 16), "zwp_pointer_gestures_v1", 3 });
                if (f.tablet) try f.server.request(registry, 0, .{ @as(u32, 17), "zwp_tablet_manager_v2", 1 });
                if (f.data_device) try f.server.request(registry, 0, .{ @as(u32, 9), "wl_data_device_manager", 3 });
                if (f.text_input) try f.server.request(registry, 0, .{ @as(u32, 10), "zwp_text_input_manager_v3", 1 });
                if (f.decoration) try f.server.request(registry, 0, .{ @as(u32, 11), "zxdg_decoration_manager_v1", 1 });
                if (f.activation) try f.server.request(registry, 0, .{ @as(u32, 12), "xdg_activation_v1", 1 });
                if (f.exporter) try f.server.request(registry, 0, .{ @as(u32, 14), "zxdg_exporter_v2", 1 });
                if (f.wm_dialog) try f.server.request(registry, 0, .{ @as(u32, 15), "xdg_wm_dialog_v1", 1 });
                if (f.foreign_list) try f.server.request(registry, 0, .{ @as(u32, 18), "ext_foreign_toplevel_list_v1", 1 });
                if (f.foreign_manager) try f.server.request(registry, 0, .{ @as(u32, 19), "zwlr_foreign_toplevel_manager_v1", 3 });
                if (f.layer_shell != 0) try f.server.request(registry, 0, .{ @as(u32, 20), "zwlr_layer_shell_v1", f.layer_shell });
                if (f.session_lock) try f.server.request(registry, 0, .{ @as(u32, 21), "ext_session_lock_manager_v1", @as(u32, 1) });
                if (f.output2) try f.server.request(registry, 0, .{ @as(u32, 22), "wl_output", @as(u32, 4) });
                if (f.xdg_output != 0) try f.server.request(registry, 0, .{ @as(u32, 23), "zxdg_output_manager_v1", f.xdg_output });
                if (f.primary) try f.server.request(registry, 0, .{ @as(u32, 13), "zwp_primary_selection_device_manager_v1", 1 });
                if (f.with_wm_base) try f.server.request(registry, 0, .{ @as(u32, 3), "xdg_wm_base", f.wm_base_version });
                try f.server.request(registry, 0, .{ @as(u32, 4), "wl_shm", 2 });
                if (f.fractional_scale != 0) {
                    try f.server.request(registry, 0, .{ @as(u32, 5), "wp_fractional_scale_manager_v1", 1 });
                    try f.server.request(registry, 0, .{ @as(u32, 6), "wp_viewporter", 1 });
                }
            } else if (obj == 1 and opcode == 0) { // sync
                try f.server.request(try r.uint(), 0, .{@as(u32, 0)});
            } else if (obj == 2 and opcode == 0) { // registry.bind(name, interface, version, id)
                const global = try r.uint();
                const interface = (try r.string()).?;
                const bound_version = try r.uint();
                const id = try r.uint();
                if (std.mem.eql(u8, interface, "wl_compositor")) f.compositor = id;
                if (std.mem.eql(u8, interface, "xdg_wm_base")) f.wm_base = id;
                if (std.mem.eql(u8, interface, "wl_shm")) f.shm = id;
                if (std.mem.eql(u8, interface, "wp_fractional_scale_manager_v1")) f.fractional_manager = id;
                if (std.mem.eql(u8, interface, "wp_viewporter")) f.viewporter = id;
                if (std.mem.eql(u8, interface, "wl_data_device_manager")) f.data_device_manager = id;
                if (std.mem.eql(u8, interface, "zwp_text_input_manager_v3")) f.text_input_manager = id;
                if (std.mem.eql(u8, interface, "zxdg_decoration_manager_v1")) f.decoration_manager = id;
                if (std.mem.eql(u8, interface, "xdg_activation_v1")) f.activation_id = id;
                if (std.mem.eql(u8, interface, "zxdg_exporter_v2")) f.exporter_id = id;
                if (std.mem.eql(u8, interface, "xdg_wm_dialog_v1")) f.wm_dialog_id = id;
                if (std.mem.eql(u8, interface, "ext_foreign_toplevel_list_v1")) @atomicStore(u32, &f.foreign_list_id, id, .release);
                if (std.mem.eql(u8, interface, "zwlr_foreign_toplevel_manager_v1")) @atomicStore(u32, &f.foreign_manager_id, id, .release);
                if (std.mem.eql(u8, interface, "zwp_tablet_manager_v2")) f.tablet_manager = id;
                if (std.mem.eql(u8, interface, "zwlr_layer_shell_v1")) f.layer_shell_id = id;
                if (std.mem.eql(u8, interface, "ext_session_lock_manager_v1")) f.lock_manager_id = id;
                if (std.mem.eql(u8, interface, "zxdg_output_manager_v1")) f.xdg_output_manager_id = id;
                if (std.mem.eql(u8, interface, "wl_output") and global == 22) {
                    f.output2_id = id;
                    try f.server.request(id, 4, .{"HDMI-1"}); // name
                } else if (std.mem.eql(u8, interface, "wl_output")) {
                    // As its version has them: name from v4, done from v2.
                    if (global == 2) f.output_id = id;
                    if (f.output_name) |name_| if (bound_version >= 4) try f.server.request(id, 4, .{name_}); // name
                    if (bound_version >= 2) try f.server.request(id, 2, .{}); // done
                }
                if (std.mem.eql(u8, interface, "zwp_primary_selection_device_manager_v1")) f.primary_manager = id;
                if (std.mem.eql(u8, interface, "wl_seat")) {
                    f.seat = id;
                    if (f.seat_caps != 0) try f.server.request(id, 0, .{f.seat_caps}); // capabilities
                }
            } else if (obj == f.xdg_output_manager_id and obj != 0 and opcode == 1) { // get_xdg_output(id, output)
                const id = try r.uint();
                f.xdg_outputs[f.xdg_outputs_len] = .{ id, try r.uint() };
                f.xdg_outputs_len += 1;
            } else if (obj == f.tablet_manager and obj != 0 and opcode == 0) { // get_tablet_seat(id, seat)
                @atomicStore(u32, &f.tablet_seat, try r.uint(), .release);
            } else if (obj == f.compositor and opcode == 0) { // create_surface
                f.surface = try r.uint();
                if (f.buffer_scale != 0) try f.server.request(f.surface, 2, .{f.buffer_scale}); // preferred_buffer_scale
            } else if (obj == f.activation_id and obj != 0 and opcode == 1) { // get_activation_token(id)
                f.token_id = try r.uint();
            } else if (obj == f.token_id and obj != 0 and opcode == 3) { // commit
                f.tokens += 1;
                var buf: [32]u8 = undefined;
                try f.server.request(obj, 0, .{try std.fmt.bufPrint(&buf, "fake-token-{d}", .{f.tokens})}); // done
            } else if (obj == f.exporter_id and obj != 0 and opcode == 1) { // export_toplevel(id, surface)
                f.exports += 1;
                var buf: [32]u8 = undefined;
                try f.server.request(try r.uint(), 0, .{f.handle_text orelse try std.fmt.bufPrint(&buf, "fake-handle-{d}", .{f.exports})}); // handle
            } else if (obj == f.fractional_manager and opcode == 1) { // get_fractional_scale(id, surface)
                try f.server.request(try r.uint(), 0, .{f.fractional_scale}); // preferred_scale
            } else if (obj == f.viewporter and opcode == 1) { // get_viewport(id, surface)
                f.viewport = try r.uint();
            } else if (opcode == 2 and obj == f.wm_base) { // get_xdg_surface(id, surface)
                const id = try r.uint();
                if (f.xdg_surface == 0) {
                    f.xdg_surface = id;
                } else {
                    f.others[f.others_len] = .{ .xdg_surface = id, .surface = try r.uint() };
                    f.others_len += 1;
                }
            } else if (opcode == 1 and obj == f.xdg_surface) { // get_toplevel
                f.toplevel = try r.uint();
            } else if (opcode == 1 and f.other(obj, .xdg_surface) != null) { // another's get_toplevel
                f.other(obj, .xdg_surface).?.toplevel = try r.uint();
            } else if (obj == f.lock_manager_id and obj != 0 and opcode == 1) { // lock(id)
                f.lock_id = try r.uint();
                try f.server.request(f.lock_id, if (f.lock_refuse) 1 else 0, .{}); // finished, or locked
            } else if (obj == f.lock_id and obj != 0 and opcode == 1) { // get_lock_surface(id, surface, output)
                const id = try r.uint();
                const surface = try r.uint();
                f.others[f.others_len] = .{ .xdg_surface = 0, .surface = surface, .lock = id, .lock_output = try r.uint(), .configured = true };
                f.others_len += 1;
                try f.server.request(id, 0, .{ @as(u32, 80), f.lock_size[0], f.lock_size[1] }); // configure
            } else if (obj == f.layer_shell_id and obj != 0 and opcode == 0) { // get_layer_surface(id, surface, output, layer, namespace)
                const id = try r.uint();
                f.others[f.others_len] = .{ .xdg_surface = 0, .surface = try r.uint(), .layer = id };
                f.others_len += 1;
            } else if (opcode == 6 and f.other(obj, .surface) != null and !f.other(obj, .surface).?.configured) { // another's first commit
                const o = f.other(obj, .surface).?;
                o.configured = true;
                if (o.layer != 0) {
                    if (f.layer_close_first) {
                        try f.server.request(o.layer, 1, .{}); // closed
                        continue;
                    }
                    try f.server.request(o.layer, 0, .{ @as(u32, 70), f.layer_size[0], f.layer_size[1] }); // configure
                    continue;
                }
                if (o.popup != 0) {
                    try f.configurePopup(o);
                    continue;
                }
                try f.server.request(o.toplevel, 0, .{ f.others_size[0], f.others_size[1], Connection.Array{ .bytes = &.{} } });
                try f.server.request(o.xdg_surface, 0, .{@as(u32, 60)});
            } else if (f.answer_frames and opcode == 3 and f.isSurface(obj)) { // wl_surface.frame(callback)
                try f.server.request(try r.uint(), 0, .{@as(u32, 0)}); // done
            } else if (f.answer_frames and opcode == 1 and f.isSurface(obj)) { // wl_surface.attach(buffer, x, y)
                const buffer = try r.uint();
                const slot = for (&f.attached) |*a| {
                    if (a[0] == obj or a[0] == 0) break a;
                } else return error.TestTooManySurfaces;
                if (slot[0] == obj and slot[1] != 0 and slot[1] != buffer) try f.server.request(slot[1], 0, .{}); // release
                slot.* = .{ obj, buffer };
            } else if (opcode == 1 and obj == f.wm_base) { // create_positioner(id)
                f.positioner = .{ .id = try r.uint() };
            } else if (obj == f.positioner.id and obj != 0) {
                const p = &f.positioner;
                switch (opcode) {
                    1 => p.size = .{ try r.int(), try r.int() },
                    2 => p.rect = .{ try r.int(), try r.int(), try r.int(), try r.int() },
                    3 => p.anchor = try r.uint(),
                    4 => p.gravity = try r.uint(),
                    5 => p.constraint = try r.uint(),
                    6 => p.offset = .{ try r.int(), try r.int() },
                    7 => p.reactive = true,
                    else => {},
                }
            } else if (opcode == 2 and f.other(obj, .xdg_surface) != null) { // get_popup(id, parent, positioner)
                const o = f.other(obj, .xdg_surface).?;
                o.popup = try r.uint();
                o.over = try r.uint();
                o.place = f.positioner.place(f.popup_shift);
            } else if (opcode == 2 and f.otherPopup(obj) != null) { // reposition(positioner, token)
                const o = f.otherPopup(obj).?;
                _ = try r.uint();
                const token = try r.uint();
                o.place = f.positioner.place(f.popup_shift);
                try f.server.request(o.popup, 2, .{token}); // repositioned
                try f.configurePopup(o);
            } else if (opcode == 0 and obj == f.shm) { // wl_shm.create_pool(id, fd, size)
                _ = try r.uint();
                f.pool_size = @intCast(try r.int());
                if (f.pool_fd >= 0) _ = linux.close(f.pool_fd); // keep only the latest pool
                f.pool_fd = f.server.takeFd().?;
            } else if (obj == f.decoration_manager and opcode == 1) { // get_toplevel_decoration(id, toplevel)
                f.decoration_id = try r.uint();
            } else if (obj == f.decoration_id and obj != 0 and opcode == 1) { // set_mode(mode)
                const asked = try r.uint();
                f.decoration_mode = if (f.decoration_answer != 0) f.decoration_answer else asked;
                if (f.configure_sent) try f.configure(f.configure_size[0], f.configure_size[1], &.{}, 50);
            } else if (obj == f.text_input_manager and opcode == 1) { // get_text_input(id, seat)
                f.text_input_id = try r.uint();
            } else if (obj == f.source and opcode == 1 and f.late_send_fd >= 0) { // wl_data_source.destroy
                try f.server.request(obj, 1, .{ "text/plain", Connection.Fd{ .fd = f.late_send_fd } }); // send
                _ = linux.close(f.late_send_fd);
                f.late_send_fd = -1;
            } else if (obj == f.data_device_manager and opcode == 0) { // create_data_source(id)
                f.source = try r.uint();
            } else if (obj == f.data_device_manager and opcode == 1) { // get_data_device(id, seat)
                f.data_device_id = try r.uint();
            } else if (obj == f.primary_manager and obj != 0 and opcode == 0) { // create_source(id)
                f.primary_source = try r.uint();
            } else if (obj == f.primary_manager and obj != 0 and opcode == 1) { // get_device(id, seat)
                f.primary_device = try r.uint();
            } else if ((obj >= 0xff80_0000 and opcode == 0) or (obj >= 0xff00_0000 and obj < 0xff80_0000 and opcode == 1)) { // receive(mime, fd)
                const fd = f.server.takeFd() orelse continue; // another server object's request (a tablet tool's destroy)
                if (f.hold_receive) {
                    f.held_fd = fd;
                } else {
                    _ = data_device.Clipboard.writeNoSignal(fd, f.paste_text); // we may have closed our end
                    _ = linux.close(fd);
                }
            } else if (opcode == 6 and obj == f.surface and !f.configure_sent) { // first commit
                f.configure_sent = true;
                if (f.wm_capabilities) |caps| try f.server.request(f.toplevel, 3, .{Connection.Array{ .bytes = std.mem.sliceAsBytes(caps) }});
                try f.configure(f.configure_size[0], f.configure_size[1], &.{}, 42);
            }
        }
    }

    /// Sends xdg_toplevel.configure (size, states) and xdg_surface.configure
    /// (serial), after the decoration's configure when there is one.
    fn configure(f: *Fake, width: i32, height: i32, states: []const u32, serial: u32) !void {
        if (f.decoration_id != 0 and f.decoration_mode != 0) try f.server.request(f.decoration_id, 0, .{f.decoration_mode});
        try f.server.request(f.toplevel, 0, .{ width, height, Connection.Array{ .bytes = std.mem.sliceAsBytes(states) } });
        try f.server.request(f.xdg_surface, 0, .{serial});
    }

    /// The toplevel after the first whose `field` is `id`.
    fn other(f: *Fake, id: u32, comptime field: enum { surface, xdg_surface }) ?*Other {
        for (f.others[0..f.others_len]) |*o| if (@field(o, @tagName(field)) == id) return o;
        return null;
    }

    /// Whether `id` is one of the client's wl_surfaces.
    fn isSurface(f: *Fake, id: u32) bool {
        return id != 0 and (id == f.surface or f.other(id, .surface) != null);
    }

    /// The popup whose xdg_popup is `id`.
    fn otherPopup(f: *Fake, id: u32) ?*Other {
        if (id == 0) return null;
        for (f.others[0..f.others_len]) |*o| if (o.popup == id) return o;
        return null;
    }

    /// Reader over the i-th recorded request, checking its target.
    fn logged(f: *Fake, i: usize, object: u32, opcode: u16) !wire.Reader {
        try testing.expect(i < f.log_len);
        const bytes: []const u8 = &f.log[i];
        const word = std.mem.readInt(u32, bytes[4..8], .native);
        try testing.expectEqual(object, std.mem.readInt(u32, bytes[0..4], .native));
        try testing.expectEqual(opcode, @as(u16, @truncate(word)));
        return wire.Reader.init(bytes[0..@min(word >> 16, 64)]);
    }

    /// Index of the first recorded request to (object, opcode) at or after `from`.
    fn find(f: *Fake, from: usize, object: u32, opcode: u16) ?usize {
        for (from..f.log_len) |i| {
            const word = std.mem.readInt(u32, f.log[i][4..8], .native);
            if (std.mem.readInt(u32, f.log[i][0..4], .native) == object and @as(u16, @truncate(word)) == opcode) return i;
        }
        return null;
    }
};

test "openFromEnv finds the compositor's socket in the environment, or says why not" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    // No WAYLAND_DISPLAY and nothing at "wayland-0": no Wayland session (an X11 one, a TTY, SSH).
    try testing.expectError(error.NoDisplay, openFromEnv(testing.allocator, &env, "t", null));
    try env.put("XDG_RUNTIME_DIR", "/nonexistent-zui-test");
    try testing.expectError(error.NoDisplay, openFromEnv(testing.allocator, &env, "t", null));
    // A relative name with nowhere to look for it.
    _ = env.swapRemove("XDG_RUNTIME_DIR");
    try env.put("WAYLAND_DISPLAY", "wayland-0");
    try testing.expectError(error.NoDisplay, openFromEnv(testing.allocator, &env, "t", null));
    // No socket there: nothing to connect to.
    try env.put("XDG_RUNTIME_DIR", "/nonexistent-zui-test");
    try testing.expectError(error.ConnectionRefused, openFromEnv(testing.allocator, &env, "t", null));
    try env.put("WAYLAND_DISPLAY", "/nonexistent-zui-test/wayland-1");
    try testing.expectError(error.ConnectionRefused, openFromEnv(testing.allocator, &env, "t", null));
    // A display name too long for a socket path.
    const long: [200]u8 = @splat('w');
    try env.put("WAYLAND_DISPLAY", &long);
    try testing.expectError(error.NameTooLong, openFromEnv(testing.allocator, &env, "t", null));
}

test "#632: openFromEnv on a socket the app may not open says AccessDenied, logging no error" {
    if (linux.geteuid() == 0) return error.SkipZigTest; // root opens it anyway
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/zui-wayland-test-{d}-denied", .{linux.getpid()}, 0);
    _ = linux.unlink(path);
    defer _ = linux.unlink(path);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const listener: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(listener);
    try testing.expectEqual(0, linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)));
    try testing.expectEqual(0, linux.listen(listener, 1));
    // Another user's session: a socket it may not write to.
    try testing.expectEqual(.SUCCESS, linux.errno(linux.chmod(path, 0)));
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("WAYLAND_DISPLAY", path);
    try testing.expectError(error.AccessDenied, openFromEnv(testing.allocator, &env, "t", null));
}

test "open binds globals, assigns roles and acks the first configure" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "hello", null);
    try testing.expectEqual(64, w.width);
    try testing.expectEqual(32, w.height);
    w.close();
    f.join();

    // Client ids: registry 2, sync callback 3, wl_compositor 4,
    // xdg_wm_base 5, wl_shm 6, wl_surface 7, xdg_surface 8, xdg_toplevel 9.
    _ = try f.logged(0, 1, 1); // wl_display.get_registry
    _ = try f.logged(1, 1, 0); // wl_display.sync
    var r = try f.logged(2, 2, 0); // wl_registry.bind compositor
    try testing.expectEqual(1, try r.uint());
    try testing.expectEqualStrings("wl_compositor", (try r.string()).?);
    try testing.expectEqual(Window.compositor_version, try r.uint());
    try testing.expectEqual(4, try r.uint());
    r = try f.logged(3, 2, 0); // wl_registry.bind xdg_wm_base
    try testing.expectEqual(3, try r.uint());
    try testing.expectEqualStrings("xdg_wm_base", (try r.string()).?);
    r = try f.logged(4, 2, 0); // wl_registry.bind wl_shm
    try testing.expectEqual(4, try r.uint());
    try testing.expectEqualStrings("wl_shm", (try r.string()).?);
    _ = try f.logged(5, 4, 0); // wl_compositor.create_surface
    _ = try f.logged(6, 5, 2); // xdg_wm_base.get_xdg_surface
    _ = try f.logged(7, 8, 1); // xdg_surface.get_toplevel
    r = try f.logged(8, 9, 2); // xdg_toplevel.set_title
    try testing.expectEqualStrings("hello", (try r.string()).?);
    _ = try f.logged(9, 7, 6); // wl_surface.commit (no buffer: asks for configure)
    r = try f.logged(10, 8, 4); // xdg_surface.ack_configure
    try testing.expectEqual(42, try r.uint());
}

test "ping is answered with pong" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try f.server.request(5, 0, .{@as(u32, 99)}); // xdg_wm_base.ping
    try w.dispatch();
    w.close();
    f.join();
    var r = try f.logged(11, 5, 3); // xdg_wm_base.pong, right after ack_configure
    try testing.expectEqual(99, try r.uint());
}

test "toplevel close is an event; the window stays open" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(w.nextEvent().? == .resize);
    try f.server.request(w.toplevel, 1, .{}); // xdg_toplevel.close
    try w.dispatch();
    try testing.expectEqual(Event.close, w.nextEvent().?);
    w.close();
    f.join();
}

test "missing xdg_wm_base is an error naming it" {
    testing.log_level = .err; // its warnings are expected (#606)
    var f: Fake = .{ .server = undefined, .client = undefined, .with_wm_base = false };
    try f.init();
    var diag: Diagnostics = .{};
    try testing.expectError(error.MissingGlobal, Window.open(testing.allocator, f.client, "t", &diag));
    f.join();
    try testing.expectEqualStrings("xdg_wm_base", diag.missing_global orelse return error.TestNoName);
}

test "wl_display.error becomes ProtocolError" {
    testing.log_level = .err; // its warnings are expected (#606)
    var f: Fake = .{ .server = undefined, .client = undefined, .error_on_registry = true };
    try f.init();
    try testing.expectError(error.ProtocolError, Window.open(testing.allocator, f.client, "t", null));
    f.join();
}

test "present shares the frame's pixels and commits them" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const fr = try w.frame();
    try testing.expectEqual(64, fr.width);
    try testing.expectEqual(32, fr.height);
    @memset(fr.pixels, 0xff112233);
    fr.pixels[fr.stride + 1] = 0xffabcdef; // pixel (1, 1)
    try w.present(fr, null);
    const buffer_id = w.buffers[fr.buffer].id;
    const first_buffer_id = w.buffers[0].id;
    const offset = w.buffers[fr.buffer].offset;
    const pool_id = w.pool.id;
    w.close();
    f.join();

    // Pool + buffer created, then attach, damage, commit on the surface.
    const pool_at = f.find(0, 6, 0).?; // wl_shm.create_pool
    var r = try f.logged(f.find(pool_at, pool_id, 0).?, pool_id, 0); // wl_shm_pool.create_buffer
    try testing.expectEqual(first_buffer_id, try r.uint());
    const attach = f.find(0, f.surface, 1).?;
    r = try f.logged(attach, f.surface, 1);
    try testing.expectEqual(buffer_id, try r.uint());
    _ = try f.logged(attach + 1, f.surface, 9); // damage_buffer
    _ = try f.logged(attach + 2, f.surface, 6); // commit

    // The compositor sees our pixels through the shared memory.
    const rc = linux.mmap(null, f.pool_size, .{ .READ = true }, .{ .TYPE = .SHARED }, f.pool_fd, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(rc));
    const mem: [*]const u8 = @ptrFromInt(rc);
    defer _ = linux.munmap(mem, f.pool_size);
    const px: [*]align(1) const u32 = @ptrCast(mem + offset);
    try testing.expectEqual(0xff112233, px[0]);
    try testing.expectEqual(0xffabcdef, px[64 + 1]);
}

test "frames alternate buffers and reuse one once released" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    defer {
        w.close();
        f.join();
        f.closePool();
    }
    const a = try w.frame();
    try w.present(a, null);
    const b = try w.frame();
    try testing.expect(b.buffer != a.buffer); // a is still held by the compositor
    try w.present(b, null);
    try f.server.request(w.buffers[a.buffer].id, 0, .{}); // wl_buffer.release
    const c = try w.frame(); // waits for the release
    try testing.expectEqual(a.buffer, c.buffer);
}

test "present asks for a frame callback; canDraw waits for it" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(w.canDraw());
    const fr = try w.frame();
    try w.present(fr, null);
    try testing.expect(!w.canDraw());
    const callback = w.frame_callback;
    try f.server.request(callback, 0, .{@as(u32, 16)}); // wl_callback.done(time)
    try testing.expect(try w.wait(1000));
    try testing.expect(w.canDraw());
    w.close();
    f.join();
    f.closePool();

    // wl_surface.frame(callback) comes before the commit it applies to.
    const at = f.find(0, f.surface, 3).?;
    var r = try f.logged(at, f.surface, 3);
    try testing.expectEqual(callback, try r.uint());
    try testing.expect(f.find(at, f.surface, 6) != null);
}

test "wait times out when the compositor is quiet" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(!try w.wait(10));
    try f.server.request(w.toplevel, 1, .{}); // xdg_toplevel.close
    try testing.expect(try w.wait(1000));
    try testing.expect(w.nextEvent().? == .resize);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    w.close();
    f.join();
}

test "fractional scale draws a larger buffer and maps it back with a viewport" {
    var f: Fake = .{ .server = undefined, .client = undefined, .fractional_scale = 180 }; // 1.5x
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(64, w.width); // logical size is unchanged
    const fr = try w.frame();
    try testing.expectEqual(96, fr.width);
    try testing.expectEqual(48, fr.height);
    try testing.expectEqual(1.5, fr.scale);
    try w.present(fr, null);
    w.close();
    f.join();

    // set_destination(logical size) on the viewport before the commit.
    const at = f.find(0, f.viewport, 2).?;
    var r = try f.logged(at, f.viewport, 2);
    try testing.expectEqual(64, try r.int());
    try testing.expectEqual(32, try r.int());
    try testing.expect(f.find(at, f.surface, 6) != null);
}

test "integer buffer scale doubles the buffer and sets buffer scale" {
    var f: Fake = .{ .server = undefined, .client = undefined, .buffer_scale = 2 };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const fr = try w.frame();
    try testing.expectEqual(128, fr.width);
    try testing.expectEqual(64, fr.height);
    try testing.expectEqual(2.0, fr.scale);
    try w.present(fr, null);
    w.close();
    f.join();
    const at = f.find(0, f.surface, 8).?; // set_buffer_scale
    var r = try f.logged(at, f.surface, 8);
    try testing.expectEqual(2, try r.int());
}

test "an old compositor gets no buffer scale it can't take" {
    // v2 has no set_buffer_scale (v3) nor preferred_buffer_scale (v6); a
    // preferred_buffer_scale sent anyway is ignored.
    var f: Fake = .{ .server = undefined, .client = undefined, .buffer_scale = 2, .compositor_version = 2 };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const fr = try w.frame();
    try testing.expectEqual(64, fr.width);
    try testing.expectEqual(1.0, fr.scale);
    try w.present(fr, null);
    w.close();
    f.join();
    try testing.expectEqual(null, f.find(0, f.surface, 8)); // no set_buffer_scale
    try testing.expect(f.find(0, f.surface, 2) != null); // wl_surface.damage (v4 damage_buffer neither)
}

test "syscall failures: ENOMEM is out of memory, others are system resources" {
    try testing.expectEqual(5, try sys(5));
    try testing.expectError(error.OutOfMemory, sys(@bitCast(@as(isize, -@as(isize, @backingInt(linux.E.NOMEM))))));
    try testing.expectError(error.SystemResources, sys(@bitCast(@as(isize, -@as(isize, @backingInt(linux.E.MFILE))))));
}

test "a new configure size resizes the next frame" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.present(try w.frame(), null);
    try f.configure(100, 50, &.{}, 43);
    while (w.width != 100) _ = try w.wait(1000);
    const fr = try w.frame();
    try testing.expectEqual(100, fr.width);
    try testing.expectEqual(50, fr.height);
    try testing.expectEqual(100 * 50, fr.pixels.len);
    w.close();
    f.join();
}

test "the first configure, a resize and close arrive as events" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(Event.Size{ .width = 64, .height = 32, .scale = 1 }, w.nextEvent().?.resize);
    try testing.expectEqual(null, w.nextEvent());
    try f.configure(100, 50, &.{}, 43);
    try f.server.request(f.toplevel, 1, .{}); // xdg_toplevel.close
    while (w.events.len < 2) _ = try w.wait(1000);
    try testing.expectEqual(Event.Size{ .width = 100, .height = 50, .scale = 1 }, w.nextEvent().?.resize);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    w.close();
    f.join();
}

test "configure states: activated while the compositor says so" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(!w.activated); // the first configure has no states
    try f.configure(100, 50, &.{ 1, 4 }, 43); // maximized, activated
    while (w.events.len < 2) _ = try w.wait(1000);
    try testing.expect(w.activated);
    try f.configure(100, 50, &.{}, 44);
    while (w.activated) _ = try w.wait(1000);
    w.close();
    f.join();
}

test "configure states: maximized, fullscreen and tiled sides" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(WindowFrame.State{}, w.state);
    try f.configure(100, 50, &.{ 1, 5, 8 }, 43); // maximized, tiled left and bottom
    while (!w.state.maximized) _ = try w.wait(1000);
    try testing.expectEqual(WindowFrame.State{ .maximized = true, .tiled = .{ .left = true, .bottom = true } }, w.state);
    try f.configure(100, 50, &.{ 2, 6, 7 }, 44); // fullscreen, tiled right and top
    while (!w.state.fullscreen) _ = try w.wait(1000);
    try testing.expectEqual(WindowFrame.State{ .fullscreen = true, .tiled = .{ .right = true, .top = true } }, w.state);
    w.close();
    f.join();
}

test "wm_capabilities hides the controls the compositor lacks" {
    var f: Fake = .{ .server = undefined, .client = undefined, .wm_capabilities = &.{ 1, 4, 99 } };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(WindowFrame.Capabilities{ .window_menu = true, .minimize = true, .maximize = false, .fullscreen = false }, w.capabilities);
    w.close();
    f.join();
}

test "without wm_capabilities every control is there" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(WindowFrame.Capabilities{}, w.capabilities);
    w.close();
    f.join();
}

test "server-side decorations are asked for when offered" {
    var f: Fake = .{ .server = undefined, .client = undefined, .decoration = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(.server, w.decorations);
    // Asked before the first commit, as xdg-decoration requires.
    const set_mode = f.find(0, f.decoration_id, 1).?;
    try testing.expect(set_mode < f.find(0, f.surface, op.surface_commit).?);
    var r = try f.logged(set_mode, f.decoration_id, 1);
    try testing.expectEqual(2, try r.uint());
    w.close();
    f.join();
    try testing.expect(f.find(0, f.decoration_id, 0) != null); // destroyed
}

test "a compositor that answers client-side gets zui's decorations" {
    var f: Fake = .{ .server = undefined, .client = undefined, .decoration = true, .decoration_answer = 1 };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(.client, w.decorations);
    w.close();
    f.join();
}

test "an app that draws its own title bar asks for client-side" {
    var f: Fake = .{ .server = undefined, .client = undefined, .decoration = true };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.setDecorations(.client);
    while (w.decorations != .client) _ = try w.wait(1000);
    try w.setDecorations(.server);
    while (w.decorations != .server) _ = try w.wait(1000);
    w.close();
    f.join();
}

test "without xdg-decoration the window is the app's to decorate" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(.client, w.decorations);
    try w.setDecorations(.server); // nothing to ask
    try testing.expectEqual(.client, w.decorations);
    w.close();
    f.join();
}

test "window requests go to xdg_toplevel with the seat and the press's serial" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .fractional_scale = 240 };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    w.input_serial = 77;
    try w.request(.move);
    try w.request(.{ .resize = .{ .bottom = true, .right = true } });
    try w.request(.minimize);
    try w.request(.maximize);
    try w.request(.unmaximize);
    try w.request(.{ .window_menu = .{ .x = 40, .y = 20 } }); // pixels at 2x
    w.close();
    f.join();
    var r = try f.logged(f.find(0, w.toplevel, 5).?, w.toplevel, 5); // move(seat, serial)
    try testing.expectEqual(f.seat, try r.uint());
    try testing.expectEqual(77, try r.uint());
    r = try f.logged(f.find(0, w.toplevel, 6).?, w.toplevel, 6); // resize(seat, serial, edges)
    try testing.expectEqual(f.seat, try r.uint());
    try testing.expectEqual(77, try r.uint());
    try testing.expectEqual(10, try r.uint());
    try testing.expect(f.find(0, w.toplevel, 13) != null); // set_minimized
    try testing.expect(f.find(0, w.toplevel, 9) != null); // set_maximized
    try testing.expect(f.find(0, w.toplevel, 10) != null); // unset_maximized
    r = try f.logged(f.find(0, w.toplevel, 4).?, w.toplevel, 4); // show_window_menu(seat, serial, x, y)
    try testing.expectEqual(f.seat, try r.uint());
    try testing.expectEqual(77, try r.uint());
    try testing.expectEqual(20, try r.int()); // logical
    try testing.expectEqual(10, try r.int());
}

test "a close request is a close event, as the compositor's" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    while (w.nextEvent()) |_| {} // the first configure's resize
    try w.request(.close);
    try testing.expectEqual(.close, std.meta.activeTag(w.nextEvent().?));
    w.close();
    f.join();
}

test "a fractional scale reports the size in pixels" {
    var f: Fake = .{ .server = undefined, .client = undefined, .fractional_scale = 180 };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(Event.Size{ .width = 96, .height = 48, .scale = 1.5 }, w.nextEvent().?.resize);
    try testing.expectEqual(null, w.nextEvent());
    w.close();
    f.join();
}

test "injected events queue with the compositor's, in order" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    w.inject(.{ .key = .{ .code = 30, .pressed = true } });
    try f.server.request(f.toplevel, 1, .{}); // xdg_toplevel.close
    while (w.events.len < 3) _ = try w.wait(1000);
    try testing.expect(w.nextEvent().? == .resize);
    try testing.expectEqual(30, w.nextEvent().?.key.code);
    try testing.expectEqual(Event.close, w.nextEvent().?);
    w.close();
    f.join();
}

test "size limits, fullscreen and maximize go to xdg_toplevel with their args" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.setLimits(.{ .min_width = 320, .min_height = -1, .max_width = 100, .max_height = 0 });
    try testing.expectEqual(WindowFrame.Limits{ .min_width = 320, .max_width = 320 }, w.limits);
    try w.request(.fullscreen);
    try w.request(.unfullscreen);
    try w.request(.maximize);
    w.close();
    f.join();
    var r = try f.logged(f.find(0, w.toplevel, 8) orelse return error.NotSent, w.toplevel, 8); // set_min_size
    try testing.expectEqual(320, try r.int());
    try testing.expectEqual(0, try r.int()); // -1 made valid
    r = try f.logged(f.find(0, w.toplevel, 7) orelse return error.NotSent, w.toplevel, 7); // set_max_size
    try testing.expectEqual(320, try r.int()); // raised to the min
    try testing.expectEqual(0, try r.int());
    r = try f.logged(f.find(0, w.toplevel, 11) orelse return error.NotSent, w.toplevel, 11); // set_fullscreen(output)
    try testing.expectEqual(0, try r.uint()); // null: the compositor picks the output
    try testing.expect(f.find(0, w.toplevel, 12) != null); // unset_fullscreen
    try testing.expect(f.find(0, w.toplevel, 9) != null); // set_maximized
}

test "the app's initial size is the first frame's when the compositor leaves it to the app" {
    var f: Fake = .{ .server = undefined, .client = undefined, .configure_size = .{ 0, 0 } };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.setLimits(.{ .max_height = 700 });
    try w.setSize(1024, 768);
    const fr = try w.frame();
    try testing.expectEqual(1024, fr.width);
    try testing.expectEqual(700, fr.height); // within the limits
    try testing.expectEqual(1024, w.restore_width);
    try testing.expectEqual(Event.Size{ .width = 1024, .height = 700, .scale = 1 }, w.reported_size);
    try w.setSize(0, 1 << 20); // bogus: kept within 1 .. max_pixels, then the limits
    try testing.expectEqual(1, w.width);
    try testing.expectEqual(700, w.height);
    w.close();
    f.join();
}

test "a size the compositor sets wins over the app's; the restore size is the last floating one" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(64, w.restore_width); // the first configure's, floating
    try w.setSize(500, 400); // the compositor said 64x32: it wins
    try testing.expectEqual(64, w.width);
    try testing.expectEqual(500, w.restore_width);
    try f.configure(1920, 1080, &.{1}, 43); // maximized
    while (!w.state.maximized) _ = try w.wait(1000);
    try testing.expectEqual(1920, w.width);
    try testing.expectEqual(500, w.restore_width); // not the maximized size
    try f.configure(0, 0, &.{}, 44); // unmaximized, size left to us
    while (w.state.maximized) _ = try w.wait(1000);
    try testing.expectEqual(500, w.width);
    try testing.expectEqual(400, w.height);
    w.close();
    f.join();
}

test "a 0x0 configure gets the default size, reported once" {
    var f: Fake = .{ .server = undefined, .client = undefined, .configure_size = .{ 0, 0 } };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(Event.Size{ .width = default_width, .height = default_height, .scale = 1 }, w.nextEvent().?.resize);
    try testing.expectEqual(null, w.nextEvent());
    w.close();
    f.join();
}

/// Test helper: dispatches until `want.len` events are queued (or a
/// second passes), then checks them in order.
fn expectEvents(w: *Window, want: []const Event) !void {
    var tries: usize = 0;
    while (w.events.len < want.len and tries < 50) : (tries += 1) _ = try w.wait(20);
    for (want) |e| try testing.expectEqual(e, w.nextEvent() orelse return error.TestExpectedEvent);
    try testing.expectEqual(null, w.nextEvent());
}

/// Test helper: a window whose seat has a pointer, at scale 1.5, with
/// the first resize event already taken.
fn openWithPointer(f: *Fake) !Window {
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var tries: usize = 0;
    while (w.pointer == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(w.pointer != 0);
    try testing.expect(w.nextEvent().? == .resize);
    return w;
}

const fx = wire.Fixed.fromFloat;

/// Test helper: a window whose seat has a tablet seat, at scale 1.5, a
/// pen tool `tool` added (with `kind`, a tool type), the first resize
/// taken.
fn openWithTool(f: *Fake, tool: u32, kind: u32) !Window {
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var tries: usize = 0;
    while (@atomicLoad(u32, &f.tablet_seat, .acquire) == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(f.tablet_seat != 0);
    try f.server.request(f.tablet_seat, 1, .{tool}); // tool_added
    try f.server.request(tool, 0, .{kind}); // type
    try f.server.request(tool, 3, .{@as(u32, 2)}); // capability: pressure
    try f.server.request(tool, 4, .{}); // done
    try testing.expect(w.nextEvent().? == .resize);
    return w;
}

test "a pen's events, gathered per frame: in, pressure and tilt as it moves, down, a button, up, out" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .fractional_scale = 180, .tablet = true };
    defer f.closePool();
    const tool: u32 = 0xff000001;
    var w = try openWithTool(&f, tool, 0x140);
    try f.server.request(tool, 6, .{ @as(u32, 1), @as(u32, 0), w.surface }); // proximity_in
    try f.server.request(tool, 10, .{ fx(10), fx(20) }); // motion
    try f.server.request(tool, 12, .{@as(u32, 65535)}); // distance
    try f.server.request(tool, 18, .{@as(u32, 100)}); // frame
    try f.server.request(tool, 8, .{@as(u32, 2)}); // down
    try f.server.request(tool, 11, .{@as(u32, 32768)}); // pressure
    try f.server.request(tool, 13, .{ fx(30), fx(-15) }); // tilt
    try f.server.request(tool, 18, .{@as(u32, 110)});
    try f.server.request(tool, 10, .{ fx(12), fx(20) });
    try f.server.request(tool, 17, .{ @as(u32, 3), @as(u32, 0x14b), @as(u32, 1) }); // button: stylus, pressed
    try f.server.request(tool, 18, .{@as(u32, 120)});
    try f.server.request(tool, 9, .{}); // up
    try f.server.request(tool, 11, .{@as(u32, 0)});
    try f.server.request(tool, 7, .{}); // proximity_out
    try f.server.request(tool, 18, .{@as(u32, 130)});
    const half: f32 = 32768.0 / 65535.0;
    try expectEvents(&w, &.{
        .{ .pen = .{ .tool = .pen, .phase = .enter, .x = 15, .y = 30, .distance = 1, .time = 100 } },
        .{ .pen = .{ .tool = .pen, .phase = .down, .x = 15, .y = 30, .distance = 1, .pressure = half, .tilt_x = 30, .tilt_y = -15, .down = true, .time = 110 } },
        .{ .pen = .{ .tool = .pen, .phase = .motion, .x = 18, .y = 30, .distance = 1, .pressure = half, .tilt_x = 30, .tilt_y = -15, .down = true, .time = 120 } },
        .{ .pen = .{ .tool = .pen, .phase = .button, .x = 18, .y = 30, .distance = 1, .pressure = half, .tilt_x = 30, .tilt_y = -15, .down = true, .button = 0x14b, .pressed = true, .time = 120 } },
        .{ .pen = .{ .tool = .pen, .phase = .up, .x = 18, .y = 30, .distance = 1, .tilt_x = 30, .tilt_y = -15, .time = 130 } },
        .{ .pen = .{ .tool = .pen, .phase = .leave, .x = 18, .y = 30, .distance = 1, .tilt_x = 30, .tilt_y = -15, .time = 130 } },
    });
    // The down's serial is the latest input's, as a tap's: a copy or a
    // popup's grab from a pen goes through. Its button's isn't kept.
    try testing.expectEqual(2, w.input_serial);
    try testing.expectEqual(2, w.press_serial);
    w.close();
    f.join();
}

test "a pen gone from one window to another within a frame leaves the first where it last was" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .tablet = true };
    defer f.closePool();
    const tool: u32 = 0xff000003;
    var w = try openWithTool(&f, tool, 0x140);
    const o = try w.openWindow("second", 30, 20);
    try f.server.request(tool, 6, .{ @as(u32, 1), @as(u32, 0), w.surface }); // proximity_in
    try f.server.request(tool, 10, .{ fx(4), fx(5) });
    try f.server.request(tool, 18, .{@as(u32, 10)});
    try f.server.request(tool, 6, .{ @as(u32, 2), @as(u32, 0), o.surface }); // in to the second, no out
    try f.server.request(tool, 10, .{ fx(1), fx(2) });
    try f.server.request(tool, 18, .{@as(u32, 11)});
    try settle(&w);
    var pens: [4]Event.Pen = undefined;
    var n: usize = 0;
    while (w.nextEvent()) |e| if (e == .pen and n < pens.len) {
        pens[n] = e.pen;
        n += 1;
    };
    try testing.expectEqual(2, n);
    try testing.expectEqual(.enter, pens[0].phase);
    try testing.expectEqual(.leave, pens[1].phase);
    try testing.expectEqual(4, pens[1].x);
    try testing.expectEqual(5, pens[1].y);
    const in = while (o.nextEvent()) |e| (if (e == .pen) break e.pen) else return error.TestExpectedEqual;
    try testing.expectEqual(.enter, in.phase);
    o.close();
    w.close();
    f.join();
}

test "an eraser is its own tool; a tool removed while in leaves; events of no known tool are ignored" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .tablet = true };
    defer f.closePool();
    const tool: u32 = 0xff000002;
    var w = try openWithTool(&f, tool, 0x141);
    try f.server.request(0xff000009, 6, .{ @as(u32, 1), @as(u32, 0), w.surface }); // no such tool
    try f.server.request(tool, 6, .{ @as(u32, 1), @as(u32, 0), w.surface }); // proximity_in
    try f.server.request(tool, 10, .{ fx(1), fx(2) });
    try f.server.request(tool, 18, .{@as(u32, 5)});
    try f.server.request(tool, 5, .{}); // removed
    try f.server.request(tool, 10, .{ fx(3), fx(3) }); // gone: ignored
    try f.server.request(tool, 18, .{@as(u32, 6)});
    try expectEvents(&w, &.{
        .{ .pen = .{ .tool = .eraser, .phase = .enter, .x = 1, .y = 2, .time = 5 } },
        .{ .pen = .{ .tool = .eraser, .phase = .leave, .x = 1, .y = 2, .time = 5 } },
    });
    w.close();
    f.join();
}

test "touches arrive as events in pixels, each finger by its id, up where it last was" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 4, .fractional_scale = 180 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var tries: usize = 0;
    while (w.touch == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(w.touch != 0);
    try testing.expect(w.nextEvent().? == .resize);
    const t = w.touch;
    try f.server.request(t, 0, .{ @as(u32, 1), @as(u32, 100), w.surface, @as(i32, 3), fx(10), fx(20) }); // down
    try f.server.request(t, 0, .{ @as(u32, 2), @as(u32, 101), w.surface, @as(i32, 4), fx(2), fx(2) }); // a second finger
    try f.server.request(t, 3, .{}); // frame
    try f.server.request(t, 2, .{ @as(u32, 110), @as(i32, 3), fx(30), fx(40) }); // motion
    try f.server.request(t, 1, .{ @as(u32, 3), @as(u32, 120), @as(i32, 3) }); // up
    try f.server.request(t, 2, .{ @as(u32, 121), @as(i32, 9), fx(1), fx(1) }); // motion of no finger down: ignored
    try f.server.request(t, 4, .{}); // cancel: the second finger
    try f.server.request(t, 3, .{});
    try expectEvents(&w, &.{
        .{ .touch = .{ .id = 3, .phase = .down, .x = 15, .y = 30, .time = 100 } },
        .{ .touch = .{ .id = 4, .phase = .down, .x = 3, .y = 3, .time = 101 } },
        .{ .touch = .{ .id = 3, .phase = .motion, .x = 45, .y = 60, .time = 110 } },
        .{ .touch = .{ .id = 3, .phase = .up, .x = 45, .y = 60, .time = 120 } },
        .{ .touch = .{ .id = 4, .phase = .cancel, .x = 3, .y = 3 } },
    });
    w.close();
    f.join();
}

test "a seat losing its touchscreen cancels the fingers down" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 4 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var tries: usize = 0;
    while (w.touch == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(w.nextEvent().? == .resize);
    try f.server.request(w.touch, 0, .{ @as(u32, 1), @as(u32, 5), w.surface, @as(i32, 0), fx(1), fx(2) }); // down
    try f.server.request(f.seat, 0, .{@as(u32, 0)}); // capabilities: none
    try expectEvents(&w, &.{
        .{ .touch = .{ .id = 0, .phase = .down, .x = 1, .y = 2, .time = 5 } },
        .{ .touch = .{ .id = 0, .phase = .cancel, .x = 1, .y = 2 } },
    });
    try testing.expectEqual(0, w.touch);
    w.close();
    f.join();
}

test "a touch down's serial is the latest input's: a copy or a popup's grab from a tap goes through" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 4 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var tries: usize = 0;
    while (w.touch == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(w.nextEvent().? == .resize);
    try f.server.request(w.touch, 0, .{ @as(u32, 31), @as(u32, 5), w.surface, @as(i32, 0), fx(1), fx(2) }); // down
    try expectEvents(&w, &.{.{ .touch = .{ .id = 0, .phase = .down, .x = 1, .y = 2, .time = 5 } }});
    try testing.expectEqual(31, w.input_serial);
    try testing.expectEqual(31, w.press_serial);
    w.close();
    f.join();
}

test "a gesture going on when the seat loses its pointer is cancelled" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .gestures = true };
    defer f.closePool();
    var w = try openWithPointer(&f);
    try f.server.request(w.pinch, 0, .{ @as(u32, 3), @as(u32, 20), w.surface, @as(u32, 2) }); // begin
    try f.server.request(w.pinch, 1, .{ @as(u32, 21), fx(0), fx(0), fx(2), fx(0) }); // update
    try f.server.request(f.seat, 0, .{@as(u32, 0)}); // capabilities: none
    try expectEvents(&w, &.{
        .{ .gesture = .{ .kind = .pinch, .phase = .begin, .fingers = 2 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .update, .fingers = 2, .scale = 2 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .cancel, .fingers = 2, .scale = 2 } },
    });
    try testing.expect(w.gesture_on == null);
    w.close();
    f.join();
}

test "touchpad swipes and pinches arrive as gesture steps, in pixels" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .fractional_scale = 180, .gestures = true };
    defer f.closePool();
    var w = try openWithPointer(&f);
    try testing.expect(w.swipe != 0 and w.pinch != 0);
    try f.server.request(w.swipe, 0, .{ @as(u32, 1), @as(u32, 10), w.surface, @as(u32, 3) }); // begin
    try f.server.request(w.swipe, 1, .{ @as(u32, 11), fx(4), fx(-2) }); // update
    try f.server.request(w.swipe, 2, .{ @as(u32, 2), @as(u32, 12), @as(i32, 0) }); // end
    try f.server.request(w.pinch, 0, .{ @as(u32, 3), @as(u32, 20), w.surface, @as(u32, 2) }); // begin
    try f.server.request(w.pinch, 1, .{ @as(u32, 21), fx(2), fx(0), fx(1.5), fx(10) }); // update
    try f.server.request(w.pinch, 2, .{ @as(u32, 4), @as(u32, 22), @as(i32, 1) }); // end, cancelled
    try expectEvents(&w, &.{
        .{ .gesture = .{ .kind = .swipe, .phase = .begin, .fingers = 3 } },
        .{ .gesture = .{ .kind = .swipe, .phase = .update, .fingers = 3, .dx = 6, .dy = -3 } },
        .{ .gesture = .{ .kind = .swipe, .phase = .end, .fingers = 3 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .begin, .fingers = 2 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .update, .fingers = 2, .dx = 3, .scale = 1.5, .rotation = 10 } },
        .{ .gesture = .{ .kind = .pinch, .phase = .cancel, .fingers = 2, .scale = 1.5 } },
    });
    w.close();
    f.join();
}

test "enter, motion and buttons arrive as events, in pixels" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .fractional_scale = 180 };
    defer f.closePool();
    var w = try openWithPointer(&f);
    const p = w.pointer;
    try f.server.request(p, 0, .{ @as(u32, 1), w.surface, fx(10), fx(20) }); // enter
    try f.server.request(p, 5, .{}); // frame
    try f.server.request(p, 2, .{ @as(u32, 5), fx(30), fx(40.5) }); // motion
    try f.server.request(p, 5, .{});
    try f.server.request(p, 3, .{ @as(u32, 2), @as(u32, 6), @as(u32, 0x110), @as(u32, 1) }); // button left down
    try f.server.request(p, 3, .{ @as(u32, 3), @as(u32, 7), @as(u32, 0x111), @as(u32, 0) }); // button right up
    try f.server.request(p, 3, .{ @as(u32, 4), @as(u32, 8), @as(u32, 0x116), @as(u32, 1) }); // BTN_BACK
    try f.server.request(p, 5, .{});
    try f.server.request(p, 1, .{ @as(u32, 5), w.surface }); // leave
    try f.server.request(p, 5, .{});
    try expectEvents(&w, &.{
        .{ .pointer_enter = .{ .x = 15, .y = 30 } },
        .{ .pointer_motion = .{ .x = 45, .y = 60.75 } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 45, .y = 60.75, .time = 6 } },
        .{ .pointer_button = .{ .button = .right, .pressed = false, .x = 45, .y = 60.75, .time = 7 } },
        .{ .pointer_button = .{ .button = .back, .pressed = true, .x = 45, .y = 60.75, .time = 8 } },
        .pointer_leave,
    });
    w.close();
    f.join();
}

test "scroll gathers a frame's axis events into one event" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .fractional_scale = 180 };
    defer f.closePool();
    var w = try openWithPointer(&f);
    const p = w.pointer;
    // A wheel notch down: source, high-resolution steps, distance, frame.
    try f.server.request(p, 6, .{@as(u32, 0)}); // axis_source wheel
    try f.server.request(p, 9, .{ @as(u32, 0), @as(i32, 120) }); // axis_value120 vertical
    try f.server.request(p, 4, .{ @as(u32, 9), @as(u32, 0), fx(10) }); // axis vertical
    try f.server.request(p, 5, .{});
    // A touchpad swipe, both axes at once.
    try f.server.request(p, 6, .{@as(u32, 1)}); // axis_source finger
    try f.server.request(p, 4, .{ @as(u32, 10), @as(u32, 1), fx(-2) }); // axis horizontal
    try f.server.request(p, 4, .{ @as(u32, 10), @as(u32, 0), fx(4) });
    try f.server.request(p, 5, .{});
    // A frame with only axis_stop (end of a swipe) is not a scroll.
    try f.server.request(p, 7, .{ @as(u32, 11), @as(u32, 0) });
    try f.server.request(p, 5, .{});
    try expectEvents(&w, &.{
        .{ .scroll = .{ .x = 0, .y = 15, .steps_y = 1, .source = .wheel } },
        .{ .scroll = .{ .x = -3, .y = 6, .source = .finger } },
    });
    w.close();
    f.join();
}

test "no pointer capability, no pointer" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 2 };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var globals: Globals = .{};
    try w.roundtrip(&globals); // the capabilities event has been handled
    try testing.expect(w.seat != 0);
    try testing.expectEqual(0, w.pointer);
    w.close();
    f.join();
}

test "absurd sizes and scales from the compositor are clamped" {
    var f: Fake = .{ .server = undefined, .client = undefined, .configure_size = .{ 1 << 30, 1 << 30 }, .fractional_scale = 0xffff_ffff };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(Event.Size{ .width = max_pixels, .height = max_pixels, .scale = 8 }, w.nextEvent().?.resize);
    w.close();
    f.join();

    var g: Fake = .{ .server = undefined, .client = undefined, .buffer_scale = std.math.maxInt(i32) };
    try g.init();
    var v = try Window.open(testing.allocator, g.client, "t", null);
    try testing.expectEqual(Event.Size{ .width = 64 * 8, .height = 32 * 8, .scale = 8 }, v.nextEvent().?.resize);
    v.close();
    g.join();
}

test "losing the pointer leaves, and drops half a scroll" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    var w = try openWithPointer(&f);
    const p = w.pointer;
    try f.server.request(p, 0, .{ @as(u32, 1), w.surface, fx(1), fx(2) }); // enter
    try f.server.request(p, 4, .{ @as(u32, 9), @as(u32, 0), fx(10) }); // axis, no frame yet
    try f.server.request(w.seat, 0, .{@as(u32, 0)}); // capabilities: no pointer
    try expectEvents(&w, &.{ .{ .pointer_enter = .{ .x = 1, .y = 2 } }, .pointer_leave });
    try testing.expectEqual(0, w.pointer);
    try f.server.request(w.seat, 0, .{@as(u32, 1)}); // the pointer is back
    var tries: usize = 0;
    while (w.pointer == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try f.server.request(w.pointer, 5, .{}); // frame: nothing left to send
    try f.server.request(w.pointer, 1, .{ @as(u32, 3), w.surface }); // leave, as a marker
    try expectEvents(&w, &.{.pointer_leave});
    w.close();
    f.join();
}

test "button positions follow a scale change" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .fractional_scale = 180 };
    defer f.closePool();
    var w = try openWithPointer(&f);
    const p = w.pointer;
    try f.server.request(p, 0, .{ @as(u32, 1), w.surface, fx(10), fx(20) }); // enter
    try f.server.request(w.fractional, 0, .{@as(u32, 240)}); // preferred_scale 2
    try f.server.request(p, 3, .{ @as(u32, 2), @as(u32, 6), @as(u32, 0x110), @as(u32, 1) }); // button
    try expectEvents(&w, &.{
        .{ .pointer_enter = .{ .x = 15, .y = 30 } },
        .{ .resize = .{ .width = 128, .height = 64, .scale = 2 } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 20, .y = 40, .time = 6 } },
    });
    w.close();
    f.join();
}

test "unknown scroll axes are ignored" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    var w = try openWithPointer(&f);
    try f.server.request(w.pointer, 4, .{ @as(u32, 9), @as(u32, 2), fx(10) }); // axis 2: no such axis
    try f.server.request(w.pointer, 9, .{ @as(u32, 7), @as(i32, 120) }); // axis_value120 on axis 7
    try f.server.request(w.pointer, 5, .{});
    try f.server.request(w.pointer, 1, .{ @as(u32, 3), w.surface }); // leave, as a marker
    try expectEvents(&w, &.{.pointer_leave});
    w.close();
    f.join();
}

/// Test helper: the shape of the set_shape request at log index `i`,
/// checking its serial.
fn loggedShape(f: *Fake, i: usize, device: u32, serial: u32) !u32 {
    var r = try f.logged(i, device, 1); // wp_cursor_shape_device_v1.set_shape
    try testing.expectEqual(serial, try r.uint());
    return r.uint();
}

test "the cursor shape is set on enter, and when it changes while inside" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .cursor_shape = 2 };
    var w = try openWithPointer(&f);
    const device = w.cursor_device;
    try testing.expect(device != 0);
    try w.setCursor(.text); // outside: nothing sent yet
    try f.server.request(w.pointer, 0, .{ @as(u32, 77), w.surface, fx(1), fx(1) }); // enter, serial 77
    try expectEvents(&w, &.{.{ .pointer_enter = .{ .x = 1, .y = 1 } }});
    try w.setCursor(.pointer);
    try w.setCursor(.pointer); // unchanged: nothing sent
    try w.setCursor(.all_resize); // v2 shape on a v2 manager
    w.close();
    f.join();
    const first = f.find(0, device, 1).?;
    try testing.expectEqual(@backingInt(Cursor.text), try loggedShape(&f, first, device, 77));
    const second = f.find(first + 1, device, 1).?;
    try testing.expectEqual(@backingInt(Cursor.pointer), try loggedShape(&f, second, device, 77));
    const third = f.find(second + 1, device, 1).?;
    try testing.expectEqual(@backingInt(Cursor.all_resize), try loggedShape(&f, third, device, 77));
    try testing.expectEqual(null, f.find(third + 1, device, 1));
}

test "shapes newer than the manager fall back to default" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .cursor_shape = 1 };
    var w = try openWithPointer(&f);
    const device = w.cursor_device;
    try f.server.request(w.pointer, 0, .{ @as(u32, 5), w.surface, fx(1), fx(1) }); // enter
    try expectEvents(&w, &.{.{ .pointer_enter = .{ .x = 1, .y = 1 } }});
    try w.setCursor(.dnd_ask);
    w.close();
    f.join();
    const first = f.find(0, device, 1).?; // default, on enter
    try testing.expectEqual(@backingInt(Cursor.default), try loggedShape(&f, first, device, 5));
    try testing.expectEqual(null, f.find(first + 1, device, 1)); // dnd_ask is default here: nothing new
}

test "every enter sets the shape again, with its own serial" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .cursor_shape = 2 };
    var w = try openWithPointer(&f);
    const device = w.cursor_device;
    try w.setCursor(.text);
    try f.server.request(w.pointer, 0, .{ @as(u32, 77), w.surface, fx(1), fx(1) }); // enter
    try f.server.request(w.pointer, 1, .{ @as(u32, 78), w.surface }); // leave
    try f.server.request(w.pointer, 0, .{ @as(u32, 79), w.surface, fx(2), fx(2) }); // enter again
    try expectEvents(&w, &.{ .{ .pointer_enter = .{ .x = 1, .y = 1 } }, .pointer_leave, .{ .pointer_enter = .{ .x = 2, .y = 2 } } });
    w.close();
    f.join();
    const first = f.find(0, device, 1).?;
    try testing.expectEqual(@backingInt(Cursor.text), try loggedShape(&f, first, device, 77));
    const second = f.find(first + 1, device, 1).?;
    try testing.expectEqual(@backingInt(Cursor.text), try loggedShape(&f, second, device, 79));
}

test "losing the pointer destroys its shape device first" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .cursor_shape = 2 };
    var w = try openWithPointer(&f);
    const device = w.cursor_device;
    const pointer = w.pointer;
    try f.server.request(w.seat, 0, .{@as(u32, 0)}); // capabilities: no pointer
    var tries: usize = 0;
    while (w.pointer != 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expectEqual(0, w.cursor_device);
    w.close();
    f.join();
    const destroyed = f.find(0, device, 0).?; // wp_cursor_shape_device_v1.destroy
    const released = f.find(0, pointer, 1).?; // wl_pointer.release
    try testing.expect(destroyed < released);
}

test "without cursor-shape-v1 nor a cursor theme, setting a cursor sends nothing" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    var w = try openWithPointer(&f);
    try w.setCursorEnv(.{ .path = "/nonexistent" });
    try testing.expectEqual(0, w.cursor_device);
    try f.server.request(w.pointer, 0, .{ @as(u32, 5), w.surface, fx(1), fx(1) }); // enter
    try expectEvents(&w, &.{.{ .pointer_enter = .{ .x = 1, .y = 1 } }});
    try w.setCursor(.text);
    const pointer = w.pointer;
    w.close();
    f.join();
    try testing.expectEqual(null, f.find(0, pointer, 0)); // no wl_pointer.set_cursor
}

/// An XCursor file of one `w`×`h` image with its hotspot.
fn cursorFile(w: u32, h: u32, xhot: u32, yhot: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, "Xcur");
    for ([_]u32{ 16, 0x10000, 1, 0xfffd0002, 24, 28, 36, 0xfffd0002, 24, 1, w, h, xhot, yhot, 0 }) |v| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try out.appendSlice(testing.allocator, &b);
    }
    try out.appendNTimes(testing.allocator, 0xff, 4 * w * h);
    return out.toOwnedSlice(testing.allocator);
}

test "no memory for a cursor's buffer keeps the cursor there, never fails the window; the next try sends it" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "icons/t/cursors");
    const def = try cursorFile(3, 3, 1, 1);
    defer testing.allocator.free(def);
    const text = try cursorFile(2, 4, 0, 2);
    defer testing.allocator.free(text);
    try tmp.dir.writeFile(io, .{ .sub_path = "icons/t/cursors/left_ptr", .data = def });
    try tmp.dir.writeFile(io, .{ .sub_path = "icons/t/cursors/xterm", .data = text });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/icons", .{tmp.sub_path});

    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    try f.init();
    var w = try Window.open(failing.allocator(), f.client, "t", null);
    var tries: usize = 0;
    while (w.pointer == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try w.setCursorEnv(.{ .theme = "t", .path = path });
    try f.server.request(w.pointer, 0, .{ @as(u32, 5), w.surface, fx(1), fx(1) }); // enter
    for (0..10) |_| _ = try w.wait(20);
    try w.setCursor(.text); // loaded and shown
    try w.setCursor(.default); // both loaded now
    failing.fail_index = failing.alloc_index; // the next allocation fails
    try w.setCursor(.text); // no buffer: not an error
    failing.fail_index = std.math.maxInt(usize);
    try w.setCursor(.text); // tried again
    const pointer = w.pointer;
    w.close();
    f.join();
    // set_cursor: enter (default), text, default, then text once more.
    var n: usize = 0;
    var at: usize = 0;
    while (f.find(at, pointer, 0)) |i| : (at = i + 1) n += 1;
    try testing.expectEqual(4, n);
}

test "a cursor image whose size the scale doesn't divide is padded to it, not shown unscaled" {
    var px: [3 * 3 * 4]u8 = @splat(0xff);
    const im: xcursor.Loaded = .{ .width = 3, .height = 3, .xhot = 2, .yhot = 1, .pixels = &px };
    const b = try cursorBuffer(testing.allocator, &im, 2, true);
    defer testing.allocator.free(b.pixels);
    try testing.expectEqual(4, b.width);
    try testing.expectEqual(4, b.height);
    try testing.expectEqual(2, b.scale);
    try testing.expectEqual(4 * 4 * 4, b.pixels.len);
    try testing.expectEqual(0xff, b.pixels[(2 * 4 + 2) * 4]); // inside: the image
    try testing.expectEqual(0, b.pixels[(0 * 4 + 3) * 4]); // the padding: clear
    try testing.expectEqual(0, b.pixels[(3 * 4 + 0) * 4]);
    // No buffer scale (wl_surface before v3): as it is, at 1.
    const plain = try cursorBuffer(testing.allocator, &im, 2, false);
    defer testing.allocator.free(plain.pixels);
    try testing.expectEqual(3, plain.width);
    try testing.expectEqual(1, plain.scale);
    // Scales that aren't powers of two pad too.
    var wide: [5 * 3 * 4]u8 = @splat(0xff);
    const im3: xcursor.Loaded = .{ .width = 5, .height = 3, .xhot = 0, .yhot = 0, .pixels = &wide };
    const b3 = try cursorBuffer(testing.allocator, &im3, 3, true);
    defer testing.allocator.free(b3.pixels);
    try testing.expectEqual(6, b3.width);
    try testing.expectEqual(3, b3.height);
    try testing.expectEqual(3, b3.scale);
}

test "without cursor-shape-v1 the theme's cursor goes on a cursor surface: set on enter and when it changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "icons/t/cursors");
    const def = try cursorFile(3, 3, 1, 1);
    defer testing.allocator.free(def);
    const text = try cursorFile(2, 4, 0, 2);
    defer testing.allocator.free(text);
    try tmp.dir.writeFile(io, .{ .sub_path = "icons/t/cursors/left_ptr", .data = def });
    try tmp.dir.writeFile(io, .{ .sub_path = "icons/t/cursors/xterm", .data = text });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/icons", .{tmp.sub_path});

    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    var w = try openWithPointer(&f);
    try w.setCursorEnv(.{ .theme = "t", .path = path });
    try f.server.request(w.pointer, 0, .{ @as(u32, 5), w.surface, fx(1), fx(1) }); // enter
    try expectEvents(&w, &.{.{ .pointer_enter = .{ .x = 1, .y = 1 } }});
    try w.setCursor(.text);
    try w.setCursor(.text); // unchanged: nothing sent
    const pointer = w.pointer;
    const surface = w.cursor_surface;
    try testing.expect(surface != 0);
    w.close();
    f.join();
    // wl_pointer.set_cursor(serial, surface, hotspot x, y): the default
    // on enter, then text.
    const first = f.find(0, pointer, 0).?;
    var r = try f.logged(first, pointer, 0);
    try testing.expectEqual(5, try r.uint());
    try testing.expectEqual(surface, try r.uint());
    try testing.expectEqual(1, try r.int());
    try testing.expectEqual(1, try r.int());
    const second = f.find(first + 1, pointer, 0).?;
    r = try f.logged(second, pointer, 0);
    try testing.expectEqual(5, try r.uint());
    try testing.expectEqual(surface, try r.uint());
    try testing.expectEqual(0, try r.int());
    try testing.expectEqual(2, try r.int());
    try testing.expectEqual(null, f.find(second + 1, pointer, 0));
    // The surface got buffers and commits (wl_surface.attach, commit).
    try testing.expect(f.find(0, surface, 1) != null);
    try testing.expect(f.find(0, surface, 6) != null);
}

fn openWithKeyboard(f: *Fake) !Window {
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var tries: usize = 0;
    while (w.keyboard == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(w.keyboard != 0);
    try testing.expect(w.nextEvent().? == .resize);
    return w;
}

/// Sends `text` as the keymap, in a memfd like compositors do.
fn sendKeymap(f: *Fake, keyboard: u32, format: u32, text: []const u8, size: u32) !void {
    const fd: linux.fd_t = @intCast(linux.memfd_create("keymap", linux.MFD.CLOEXEC));
    defer _ = linux.close(fd);
    try testing.expectEqual(text.len, linux.write(fd, text.ptr, text.len));
    try f.server.request(keyboard, 0, .{ format, Connection.Fd{ .fd = fd }, size });
}

fn sendKeyboardEnter(f: *Fake, keyboard: u32, surface: u32) !void {
    var buf: [64]u8 = undefined;
    var m = wire.Writer.begin(&buf, keyboard, 1); // enter(serial, surface, keys)
    m.uint(1);
    m.uint(surface);
    m.array(&.{ 30, 0, 0, 0 }); // a key held as focus arrives: no event for it
    try f.server.send(m.finish(), &.{});
}

const test_keymap = @embedFile("testdata/us_ru.xkb") ++ "\x00";

test "keys arrive named, with their text and modifiers" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try openWithKeyboard(&f);
    const k = w.keyboard;
    try sendKeymap(&f, k, 1, test_keymap, test_keymap.len);
    try f.server.request(k, 5, .{ @as(i32, 0), @as(i32, 600) }); // repeat_info: no repeat
    try sendKeyboardEnter(&f, k, w.surface);
    try f.server.request(k, 3, .{ @as(u32, 2), @as(u32, 100), @as(u32, 30), @as(u32, 1) }); // key a down
    try f.server.request(k, 4, .{ @as(u32, 3), @as(u32, 1), @as(u32, 0), @as(u32, 0), @as(u32, 0) }); // Shift
    try f.server.request(k, 3, .{ @as(u32, 4), @as(u32, 101), @as(u32, 2), @as(u32, 1) }); // key 1 down
    try f.server.request(k, 3, .{ @as(u32, 5), @as(u32, 102), @as(u32, 2), @as(u32, 0) }); // key 1 up
    try f.server.request(k, 2, .{ @as(u32, 6), w.surface }); // leave
    try expectEvents(&w, &.{
        .keyboard_enter,
        .{ .key = .{ .sym = .a, .code = 30, .pressed = true } },
        .{ .text = .init("a") },
        .{ .key = .{ .sym = .@"1", .code = 2, .mods = .{ .shift = true }, .pressed = true } },
        .{ .text = .init("!") },
        .{ .key = .{ .sym = .@"1", .code = 2, .mods = .{ .shift = true }, .pressed = false } },
        .keyboard_leave,
    });
    w.close();
    f.join();
}

test "a button comes with the modifiers held (Shift+click)" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try openWithKeyboard(&f);
    var tries: usize = 0;
    while (w.pointer == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    const k = w.keyboard;
    const p = w.pointer;
    try sendKeymap(&f, k, 1, test_keymap, test_keymap.len);
    try sendKeyboardEnter(&f, k, w.surface);
    try f.server.request(k, 4, .{ @as(u32, 3), @as(u32, 1), @as(u32, 0), @as(u32, 0), @as(u32, 0) }); // Shift
    try f.server.request(p, 0, .{ @as(u32, 4), w.surface, fx(10), fx(20) }); // enter
    try f.server.request(p, 3, .{ @as(u32, 5), @as(u32, 6), @as(u32, 0x110), @as(u32, 1) }); // left down
    try f.server.request(p, 5, .{});
    try expectEvents(&w, &.{
        .keyboard_enter,
        .{ .pointer_enter = .{ .x = 10, .y = 20 } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 10, .y = 20, .time = 6, .mods = .{ .shift = true } } },
    });
    w.close();
    f.join();
}

test "a held key repeats while the window waits" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try openWithKeyboard(&f);
    const k = w.keyboard;
    try sendKeymap(&f, k, 1, test_keymap, test_keymap.len);
    try f.server.request(k, 5, .{ @as(i32, 100), @as(i32, 30) }); // every 10 ms after 30
    try sendKeyboardEnter(&f, k, w.surface);
    try f.server.request(k, 3, .{ @as(u32, 2), @as(u32, 100), @as(u32, 30), @as(u32, 1) });
    var repeats: usize = 0;
    var tries: usize = 0;
    while (repeats < 3 and tries < 100) : (tries += 1) {
        _ = try w.wait(200); // the repeat deadline wakes it before 200 ms
        while (w.nextEvent()) |e| if (e == .key and e.key.repeat) {
            repeats += 1;
        };
    }
    try testing.expectEqual(3, repeats);
    w.close();
    f.join();
}

test "keymaps in another format, too big, or unreadable are ignored" {
    testing.log_level = .err; // its warnings are expected (#606)
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try openWithKeyboard(&f);
    const k = w.keyboard;
    try sendKeymap(&f, k, 0, test_keymap, test_keymap.len); // no_keymap format
    try sendKeymap(&f, k, 1, test_keymap, 64 << 20); // claims 64 MiB
    try sendKeymap(&f, k, 1, "garbage", 7);
    try f.server.request(k, 3, .{ @as(u32, 2), @as(u32, 100), @as(u32, 30), @as(u32, 1) });
    try f.server.request(k, 2, .{ @as(u32, 6), w.surface }); // leave, as a marker
    try expectEvents(&w, &.{
        .{ .key = .{ .code = 30, .pressed = true } },
        .keyboard_leave,
    });
    try testing.expectEqual(null, w.keys.keymap);
    w.close();
    f.join();
}

test "losing the keyboard leaves" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try openWithKeyboard(&f);
    try sendKeyboardEnter(&f, w.keyboard, w.surface);
    try f.server.request(f.seat, 0, .{@as(u32, 1)}); // capabilities: pointer only
    try f.server.request(w.pointer, 1, .{ @as(u32, 7), w.surface }); // pointer leave, as a marker
    try f.server.request(w.pointer, 5, .{});
    try expectEvents(&w, &.{ .keyboard_enter, .keyboard_leave, .pointer_leave });
    try testing.expectEqual(0, w.keyboard);
    w.close();
    f.join();
}

test "a keymap file shorter than its claimed size is read only as far as it goes" {
    testing.log_level = .err; // its warnings are expected (#606)
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try openWithKeyboard(&f);
    const page: [4096]u8 = @splat('x'); // no NUL: reading on would run off the file
    try sendKeymap(&f, w.keyboard, 1, &page, 8192);
    try f.server.request(w.keyboard, 2, .{ @as(u32, 6), w.surface }); // leave, as a marker
    try expectEvents(&w, &.{.keyboard_leave});
    w.close();
    f.join();
}

test "a keymap for a dropped keyboard doesn't steal the next one's fd" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try openWithKeyboard(&f);
    const old = w.keyboard;
    try f.server.request(f.seat, 0, .{@as(u32, 1)}); // keyboard gone
    try sendKeymap(&f, old, 1, "garbage", 7); // already in flight for the old one
    try f.server.request(f.seat, 0, .{@as(u32, 3)}); // keyboard back
    var tries: usize = 0;
    while ((w.keyboard == 0 or w.keyboard == old) and tries < 50) : (tries += 1) _ = try w.wait(20);
    try sendKeymap(&f, w.keyboard, 1, test_keymap, test_keymap.len);
    try f.server.request(w.keyboard, 3, .{ @as(u32, 2), @as(u32, 100), @as(u32, 30), @as(u32, 1) });
    try expectEvents(&w, &.{
        .{ .key = .{ .sym = .a, .code = 30, .pressed = true } },
        .{ .text = .init("a") },
    });
    w.close();
    f.join();
}

test "a release already waiting cancels a repeat that came due meanwhile" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try openWithKeyboard(&f);
    const k = w.keyboard;
    try sendKeymap(&f, k, 1, test_keymap, test_keymap.len);
    try f.server.request(k, 5, .{ @as(i32, 100), @as(i32, 20) }); // first repeat 20 ms after
    try f.server.request(k, 3, .{ @as(u32, 2), @as(u32, 100), @as(u32, 30), @as(u32, 1) }); // a down
    var tries: usize = 0;
    while (w.keys.repeating == null and tries < 50) : (tries += 1) _ = try w.wait(20);
    while (w.nextEvent()) |_| {}
    // The release is in the socket before the repeat is due; the app is
    // busy past the deadline, then waits.
    try f.server.request(k, 3, .{ @as(u32, 3), @as(u32, 101), @as(u32, 30), @as(u32, 0) }); // a up
    std.Io.sleep(testing.io, .fromMilliseconds(60), .awake) catch {};
    _ = try w.wait(0);
    try testing.expectEqual(Event{ .key = .{ .sym = .a, .code = 30, .pressed = false } }, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    w.close();
    f.join();
}

test "present reports each damaged area" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.present(try w.frame(), &.{ .{ .x = 3, .y = 4, .width = 10, .height = 5 }, .{ .x = 50, .y = 60, .width = 7, .height = 2 } });
    w.close();
    f.join();
    const first = f.find(0, f.surface, 9).?; // damage_buffer
    var r = try f.logged(first, f.surface, 9);
    try testing.expectEqual(3, try r.int());
    try testing.expectEqual(4, try r.int());
    try testing.expectEqual(10, try r.int());
    try testing.expectEqual(5, try r.int());
    var r2 = try f.logged(f.find(first + 1, f.surface, 9).?, f.surface, 9);
    try testing.expectEqual(50, try r2.int());
    try testing.expectEqual(60, try r2.int());
    try testing.expectEqual(7, try r2.int());
    try testing.expectEqual(2, try r2.int());
}

test "requestFrame waits for the next frame without showing a buffer" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.requestFrame();
    try testing.expect(!w.canDraw());
    try w.requestFrame(); // already waiting: nothing more
    const callback = w.frame_callback;
    try f.server.request(callback, 0, .{@as(u32, 16)});
    try testing.expect(try w.wait(1000));
    try testing.expect(w.canDraw());
    w.close();
    f.join();
    const frame_req = f.find(0, f.surface, 3).?; // wl_surface.frame
    _ = try f.logged(frame_req + 1, f.surface, 6); // commit
    try testing.expectEqual(null, f.find(0, f.surface, 1)); // no attach
    try testing.expectEqual(null, f.find(frame_req + 1, f.surface, 3)); // one frame request
}

test "state waits for a commit after a configure, until present" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(w.needsCommit()); // the first configure, acked, nothing shown yet
    try w.present(try w.frame(), null);
    try testing.expect(!w.needsCommit());
    w.scale120 = 240; // as a preferred-scale event would
    try testing.expect(w.needsCommit());
    try w.present(try w.frame(), null);
    try testing.expect(!w.needsCommit());
    w.close();
    f.join();
}

test "setTitle sends xdg_toplevel.set_title" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.setTitle("● a.txt - swala");
    w.close();
    f.join();
    var r = try f.logged(f.find(9, w.toplevel, op.toplevel_set_title).?, w.toplevel, op.toplevel_set_title);
    try testing.expectEqualStrings("● a.txt - swala", (try r.string()).?);
}

test "setAppId sends xdg_toplevel.set_app_id" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.setAppId("io.github.forinda.swala");
    w.close();
    f.join();
    var r = try f.logged(f.find(9, w.toplevel, op.toplevel_set_app_id).?, w.toplevel, op.toplevel_set_app_id);
    try testing.expectEqualStrings("io.github.forinda.swala", (try r.string()).?);
}

test "activate passes the token with the surface to xdg_activation_v1" {
    var f: Fake = .{ .server = undefined, .client = undefined, .activation = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.activate("launcher-token");
    w.close();
    f.join();
    var r = try f.logged(f.find(0, f.activation_id, op.activation_activate).?, f.activation_id, op.activation_activate);
    try testing.expectEqualStrings("launcher-token", (try r.string()).?);
    try testing.expectEqual(f.surface, try r.uint());
    try testing.expect(f.find(0, f.activation_id, op.activation_destroy) != null);
}

test "#686: setDialog sets the parent and, with xdg-dialog, marks the window modal" {
    var f: Fake = .{ .server = undefined, .client = undefined, .wm_dialog = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const o = try w.openWindow("prefs", 30, 20);
    try o.setDialog(&w, true);
    try o.setDialog(&w, false);
    const top = o.toplevel;
    o.close();
    w.close();
    f.join();
    var r = try f.logged(f.find(0, top, op.toplevel_set_parent).?, top, op.toplevel_set_parent);
    try testing.expectEqual(w.toplevel, try r.uint());
    var g = try f.logged(f.find(0, f.wm_dialog_id, op.wm_dialog_get_xdg_dialog).?, f.wm_dialog_id, op.wm_dialog_get_xdg_dialog);
    const dialog = try g.uint();
    try testing.expectEqual(top, try g.uint());
    try testing.expectEqual(null, f.find(f.find(0, f.wm_dialog_id, op.wm_dialog_get_xdg_dialog).? + 1, f.wm_dialog_id, op.wm_dialog_get_xdg_dialog)); // one dialog object
    const set = f.find(0, dialog, op.dialog_set_modal).?;
    try testing.expect(f.find(set, dialog, op.dialog_unset_modal) != null);
    try testing.expect(f.find(0, dialog, op.dialog_destroy) != null);
    try testing.expect(f.find(0, f.wm_dialog_id, op.wm_dialog_destroy) != null);
}

test "#686: without xdg-dialog, setDialog still sets the parent; modal sends nothing" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const o = try w.openWindow("prefs", 30, 20);
    try o.setDialog(&w, true);
    const top = o.toplevel;
    o.close();
    w.close();
    f.join();
    try testing.expect(f.find(0, top, op.toplevel_set_parent) != null);
    try testing.expectEqual(0, f.wm_dialog_id);
}

test "#685: the toplevel is exported once, as it is made: its handle is in by the first configure, before any frame" {
    var f: Fake = .{ .server = undefined, .client = undefined, .exporter = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    // Review of #705: in already, so a portal dialog the first frame
    // asks for has its parent.
    try testing.expectEqualStrings("fake-handle-1", (try w.exportHandle()).?);
    try testing.expectEqualStrings("fake-handle-1", (try w.exportHandle()).?); // asked once
    const o = try w.openWindow("second", 30, 20);
    try testing.expectEqualStrings("fake-handle-2", (try o.exportHandle()).?);
    const surface = w.surface;
    o.close();
    w.close();
    f.join();
    var r = try f.logged(f.find(0, f.exporter_id, op.exporter_export_toplevel).?, f.exporter_id, op.exporter_export_toplevel);
    const exported = try r.uint();
    try testing.expectEqual(surface, try r.uint());
    // Once per window: the second window's, then no more.
    const second = f.find(f.find(0, f.exporter_id, op.exporter_export_toplevel).? + 1, f.exporter_id, op.exporter_export_toplevel).?;
    try testing.expectEqual(null, f.find(second + 1, f.exporter_id, op.exporter_export_toplevel));
    try testing.expect(f.find(0, exported, op.exported_destroy) != null);
    try testing.expect(f.find(0, f.exporter_id, op.exporter_destroy) != null);
}

test "#685: a handle that isn't printable ASCII is refused" {
    for ([_][]const u8{ "has space", "tab\there", "caf\xc3\xa9" }) |bad| {
        var f: Fake = .{ .server = undefined, .client = undefined, .exporter = true, .handle_text = bad };
        try f.init();
        var w = try Window.open(testing.allocator, f.client, "t", null);
        try testing.expectEqual(null, try w.exportHandle());
        w.close();
        f.join();
    }
}

test "#685: without xdg-foreign, exportHandle is null and sends nothing" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectEqual(null, try w.exportHandle());
    w.close();
    f.join();
    try testing.expectEqual(0, f.exporter_id);
}

test "#564: raise asks a token with the latest input's serial and surface, then activates the window with it" {
    var f: Fake = .{ .server = undefined, .client = undefined, .activation = true, .seat_caps = 1 };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const o = try w.openWindow("second", 30, 20);
    w.input_serial = 42;
    const main_surface = w.surface;
    try o.raise();
    var tries: u32 = 0;
    while (f.tokens == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    tries = 0;
    while (o.raise_token != 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    const surface = o.surface;
    o.close();
    w.close();
    f.join();
    const token = f.token_id;
    var g = try f.logged(f.find(0, f.activation_id, op.activation_get_token).?, f.activation_id, op.activation_get_token);
    try testing.expectEqual(token, try g.uint());
    var s = try f.logged(f.find(0, token, op.token_set_serial).?, token, op.token_set_serial);
    try testing.expectEqual(42, try s.uint());
    try testing.expectEqual(f.seat, try s.uint());
    var t = try f.logged(f.find(0, token, op.token_set_surface).?, token, op.token_set_surface);
    try testing.expectEqual(main_surface, try t.uint()); // the first window's: it had the input
    try testing.expect(f.find(0, token, op.token_commit) != null);
    var a = try f.logged(f.find(0, f.activation_id, op.activation_activate).?, f.activation_id, op.activation_activate);
    try testing.expectEqualStrings("fake-token-1", (try a.string()).?);
    try testing.expectEqual(surface, try a.uint());
    try testing.expect(f.find(0, token, op.token_destroy) != null);
}

test "#1040: a launch token is asked with the serial, the app id and the surface, and answered by its request" {
    var f: Fake = .{ .server = undefined, .client = undefined, .activation = true, .seat_caps = 1 };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.setAppId("org.zui.Test");
    w.input_serial = 7;
    try testing.expect(try w.launchToken(41));
    var tries: u32 = 0;
    var got: ?launch.Answer = null;
    while (got == null and tries < 50) : (tries += 1) {
        _ = try w.wait(20);
        got = w.takeLaunchToken();
    }
    const surface = w.surface;
    w.close();
    f.join();
    try testing.expectEqual(41, got.?.request);
    try testing.expectEqualStrings("fake-token-1", got.?.token.?.text());
    try testing.expectEqual(.xdg_activation, got.?.token.?.kind);
    const token = f.token_id;
    var s = try f.logged(f.find(0, token, op.token_set_serial).?, token, op.token_set_serial);
    try testing.expectEqual(7, try s.uint());
    var a = try f.logged(f.find(0, token, op.token_set_app_id).?, token, op.token_set_app_id);
    try testing.expectEqualStrings("org.zui.Test", (try a.string()).?);
    var t = try f.logged(f.find(0, token, op.token_set_surface).?, token, op.token_set_surface);
    try testing.expectEqual(surface, try t.uint());
    try testing.expect(f.find(0, token, op.token_destroy) != null);
    // Not activated: the token is for another process.
    try testing.expectEqual(null, f.find(0, f.activation_id, op.activation_activate));
}

test "#1040 review: a launch token names the window the latest input was on, not the keyboard's" {
    var f: Fake = .{ .server = undefined, .client = undefined, .activation = true, .seat_caps = 1 };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const o = try w.openWindow("second", 30, 20);
    w.input_serial = 9;
    w.keyboard_on = &w; // the keys on the first, a touch just now on the second
    w.input_on = o;
    try testing.expect(try w.launchToken(5));
    const surface = o.surface;
    o.close();
    w.close();
    f.join();
    const token = f.token_id;
    var t = try f.logged(f.find(0, token, op.token_set_surface).?, token, op.token_set_surface);
    try testing.expectEqual(surface, try t.uint());
}

test "#1040 review: the first window retired, a launch token still asked is answered none" {
    var f: Fake = .{ .server = undefined, .client = undefined, .activation = true, .seat_caps = 1 };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const o = try w.openWindow("second", 30, 20);
    try testing.expect(try w.launchToken(6));
    w.retire();
    const a = w.takeLaunchToken().?;
    try testing.expectEqual(6, a.request);
    try testing.expectEqual(null, a.token);
    o.close();
    w.close();
    f.join();
}

test "#1040: without xdg-activation, no launch token" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(!try w.launchToken(1));
    w.close();
    f.join();
}

test "#564: without xdg-activation, raise sends nothing" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.raise();
    try testing.expectEqual(0, w.raise_token);
    w.close();
    f.join();
}

test "without xdg-activation, activate sends nothing" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try w.activate("launcher-token");
    w.close();
    f.join();
    try testing.expectEqual(0, f.activation_id);
}

test "an app id that isn't a reverse DNS name is refused, and not sent" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expectError(error.InvalidAppId, w.setAppId("swala"));
    w.close();
    f.join();
    try testing.expectEqual(null, f.find(9, w.toplevel, op.toplevel_set_app_id));
}

test "a title too long for one message is cut, at a UTF-8 boundary" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var long: [8000]u8 = undefined;
    for (&long, 0..) |*c, i| c.* = if (i % 3 == 0) 0xe2 else if (i % 3 == 1) 0x97 else 0x8f; // "●" × 2666
    try w.setTitle(&long);
    w.close();
    f.join();
    const r = try f.logged(f.find(9, w.toplevel, op.toplevel_set_title).?, w.toplevel, op.toplevel_set_title);
    // The log keeps 64 bytes of each message: the length word says it all.
    const len = std.mem.readInt(u32, r.msg[8..12], .native);
    try testing.expectEqual(1023 + 1, len); // 341 "●" (1023 bytes), then the NUL
}

/// A window with a keyboard and a data device, its first key press
/// (serial 55) handled.
fn clipboardWindow(f: *Fake) !Window {
    f.* = .{ .server = undefined, .client = undefined, .seat_caps = 2, .data_device = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    errdefer w.close();
    var globals: Globals = .{};
    try w.roundtrip(&globals); // capabilities handled: the keyboard exists
    try f.server.request(w.keyboard, 3, .{ @as(u32, 55), @as(u32, 0), @as(u32, 30), @as(u32, 1) }); // key, serial 55
    try w.roundtrip(&globals);
    return w;
}

test "copying offers the text as the selection; a send writes it" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    try testing.expect(try w.setClipboard("hello, clipboard"));
    var globals: Globals = .{};
    try w.roundtrip(&globals); // the fake has seen everything
    const i = f.find(0, f.data_device_id, 1).?; // wl_data_device.set_selection(source, serial)
    var r = try f.logged(i, f.data_device_id, 1);
    try testing.expectEqual(f.source, try r.uint());
    try testing.expectEqual(55, try r.uint());
    try testing.expect(f.find(0, f.source, 0) != null); // offer(mime)

    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true }));
    defer _ = linux.close(p[0]);
    try f.server.request(f.source, 1, .{ "text/plain;charset=utf-8", Connection.Fd{ .fd = p[1] } }); // send
    _ = linux.close(p[1]);
    try w.roundtrip(&globals);
    var buf: [64]u8 = undefined;
    const n = linux.read(p[0], &buf, buf.len);
    try testing.expectEqualStrings("hello, clipboard", buf[0..n]);
    // Our own selection pastes without a pipe.
    const own = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(own);
    try testing.expectEqualStrings("hello, clipboard", own);
    w.close();
    f.join();
}

test "a paster that closed its end is given up on, even where SIGPIPE isn't ignored" {
    // std.Io.Threaded ignores SIGPIPE only while it lives; an app (or a
    // test after another's io is gone) may have it back at its default,
    // which ends the process on a write to a pipe nobody reads.
    var dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    var old: linux.Sigaction = undefined;
    try testing.expectEqual(0, linux.sigaction(.PIPE, &dfl, &old));
    defer _ = linux.sigaction(.PIPE, &old, null);
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    try testing.expect(try w.setClipboard("hello, clipboard"));
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true }));
    _ = linux.close(p[0]); // the paster went away before we wrote
    try f.server.request(f.source, 1, .{ "text/plain;charset=utf-8", Connection.Fd{ .fd = p[1] } }); // send
    _ = linux.close(p[1]);
    try w.roundtrip(&globals);
    for (w.clipboard.writes) |wr| try testing.expectEqual(-1, wr.fd);
    // Nothing left pending to end the process once SIGPIPE is unblocked.
    var pending: linux.sigset_t = undefined;
    try testing.expectEqual(0, linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8));
    try testing.expect(!linux.sigismember(&pending, .PIPE));
    w.close();
    f.join();
}

test "pasting reads another client's selection through a pipe" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    f.paste_text = "from elsewhere";
    const offer: u32 = 0xff00_0001;
    try f.server.request(f.data_device_id, 0, .{offer}); // data_offer
    try f.server.request(offer, 0, .{"image/png"}); // offer: not text
    try f.server.request(offer, 0, .{"text/plain;charset=utf-8"});
    try f.server.request(f.data_device_id, 5, .{offer}); // selection
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    // Read in the background: nothing yet, then a paste event once the
    // source has written it all.
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try waitFor(&w, .paste);
    const got = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("from elsewhere", got);

    // The selection cleared: nothing to paste.
    try f.server.request(f.data_device_id, 5, .{@as(u32, 0)});
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    w.close();
    f.join();
}

test "a selection with no text, a cancelled source, and nonsense are no paste, never a crash" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    const offer: u32 = 0xff00_0002;
    try f.server.request(f.data_device_id, 0, .{offer});
    try f.server.request(offer, 0, .{"image/png"});
    try f.server.request(f.data_device_id, 5, .{offer});
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));

    try f.server.request(f.data_device_id, 5, .{@as(u32, 0xff00_0099)}); // never announced
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));

    try testing.expect(try w.setClipboard("mine"));
    try w.roundtrip(&globals);
    try f.server.request(f.source, 1, .{"text/plain"}); // send without an fd
    try f.server.request(f.source, 2, .{}); // cancelled: someone else copied
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    // The destroy went out while the roundtrip read `cancelled`, after its
    // sync: one more roundtrip and the compositor has surely read it.
    try w.roundtrip(&globals);
    try testing.expect(f.find(0, f.source, 1) != null); // wl_data_source.destroy
    w.close();
    f.join();
}

test "a send for a source already replaced gets its fd closed, not the next one's" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    var globals: Globals = .{};
    _ = try w.setClipboard("first");
    try w.roundtrip(&globals);
    var p1: [2]linux.fd_t = undefined;
    var p2: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p1, .{ .CLOEXEC = true, .NONBLOCK = true }));
    try testing.expectEqual(0, linux.pipe2(&p2, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer _ = linux.close(p1[0]);
    defer _ = linux.close(p2[0]);
    f.late_send_fd = p1[1]; // sent for "first" before the compositor saw it destroyed
    try testing.expect(try w.setClipboard("second"));
    try w.roundtrip(&globals);
    try f.server.request(f.source, 1, .{ "text/plain", Connection.Fd{ .fd = p2[1] } });
    _ = linux.close(p2[1]);
    try w.roundtrip(&globals);
    var buf: [16]u8 = undefined;
    try testing.expectEqual(0, linux.read(p1[0], &buf, buf.len)); // closed, empty
    const n = linux.read(p2[0], &buf, buf.len);
    try testing.expectEqualStrings("second", buf[0..n]);
    w.close();
    f.join();
}

test "copying before any input keeps the text in the window: no selection without a serial" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 2, .data_device = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try testing.expect(!try w.setClipboard("early")); // not published
    try w.roundtrip(&globals);
    try testing.expectEqual(null, f.find(0, f.data_device_id, 1)); // no set_selection
    const own = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(own);
    try testing.expectEqualStrings("early", own);

    // Another client's selection replaces it.
    f.paste_text = "from elsewhere";
    const offer: u32 = 0xff00_0001;
    try f.server.request(f.data_device_id, 0, .{offer});
    try f.server.request(offer, 0, .{"text/plain;charset=utf-8"});
    try f.server.request(f.data_device_id, 5, .{offer});
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator)); // read in the background
    try waitFor(&w, .paste);
    const got = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("from elsewhere", got);
    w.close();
    f.join();
}

/// Sends `send(mime, fd)` to our source and gives back what we wrote
/// into the pipe (caller frees).
fn sendFor(f: *Fake, w: *Window, mime: []const u8) ![]u8 {
    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true }));
    defer _ = linux.close(p[0]);
    try f.server.request(f.source, 1, .{ mime, Connection.Fd{ .fd = p[1] } });
    _ = linux.close(p[1]);
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var buf: [256]u8 = undefined;
    while (true) {
        const n = linux.read(p[0], &buf, buf.len);
        if (n == 0) break;
        try out.appendSlice(testing.allocator, buf[0..n]);
    }
    return out.toOwnedSlice(testing.allocator);
}

/// The MIME types our source offered, one per line (caller frees).
fn offered(f: *Fake) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var i: usize = 0;
    while (f.find(i, f.source, 0)) |at| : (i = at + 1) { // offer(mime)
        var r = try f.logged(at, f.source, 0);
        try out.appendSlice(testing.allocator, (try r.string()).?);
        try out.append(testing.allocator, '\n');
    }
    return out.toOwnedSlice(testing.allocator);
}

test "a copy in several formats offers every type, and a send writes the one asked for" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    try testing.expect(try w.setClipboardData(&.{
        .{ .mime = formats.html, .data = "<b>bold</b>" },
        .{ .mime = formats.text, .data = "bold" },
        .{ .mime = formats.png, .data = "\x89PNG fake" },
    }));
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    const types = try offered(&f);
    defer testing.allocator.free(types);
    try testing.expectEqualStrings("text/html\ntext/plain;charset=utf-8\nUTF8_STRING\ntext/plain\nimage/png\n", types);
    for ([_][2][]const u8{
        .{ "text/html", "<b>bold</b>" },
        .{ "UTF8_STRING", "bold" },
        .{ "text/plain", "bold" },
        .{ "image/png", "\x89PNG fake" },
        .{ "application/x-not-offered", "" }, // closed at once: nothing
    }) |case| {
        const got = try sendFor(&f, &w, case[0]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(case[1], got);
    }
    // Our own copy pastes from memory, by type.
    const own = (try w.readClipboardData(testing.allocator, &.{ formats.jpeg, formats.png, formats.text })).?;
    defer testing.allocator.free(own.data);
    try testing.expectEqualStrings(formats.png, own.mime);
    try testing.expectEqualStrings("\x89PNG fake", own.data);
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, &.{formats.jpeg}));
    // A bad type is refused, and the clipboard is left as it was.
    try testing.expectError(error.InvalidFormat, w.setClipboardData(&.{.{ .mime = "bad\ttype", .data = "x" }}));
    const still = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(still);
    try testing.expectEqualStrings("bold", still);
    w.close();
    f.join();
}

/// Announces offer `id` with `types` and makes it the selection.
fn offerSelection(f: *Fake, w: *Window, id: u32, types: []const []const u8) !void {
    try f.server.request(f.data_device_id, 0, .{id}); // data_offer
    for (types) |t| try f.server.request(id, 0, .{t}); // offer
    try f.server.request(f.data_device_id, 5, .{id}); // selection
    var globals: Globals = .{};
    try w.roundtrip(&globals);
}

/// The MIME type of the latest `receive` sent to offer `id`.
fn receivedAs(f: *Fake, id: u32) ![]const u8 {
    var last: ?usize = null;
    var i: usize = 0;
    while (f.find(i, id, 1)) |at| : (i = at + 1) last = at;
    var r = try f.logged(last orelse return error.TestUnexpectedResult, id, 1);
    return (try r.string()).?;
}

test "a paste takes the best type another client offers: an image, else HTML, else text" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    const offer: u32 = 0xff00_0001;
    f.paste_text = "<p>from a browser</p>";
    try offerSelection(&f, &w, offer, &.{ "text/_moz_htmlcontext", "TEXT/HTML", "UTF8_STRING", "text/plain" });
    const wanted: []const []const u8 = &.{ formats.png, formats.html, formats.text };
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, wanted));
    try waitFor(&w, .paste);
    const got = (try w.readClipboardData(testing.allocator, wanted)).?;
    defer testing.allocator.free(got.data);
    try testing.expectEqualStrings(formats.html, got.mime);
    try testing.expectEqualStrings("<p>from a browser</p>", got.data);
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try testing.expectEqualStrings("TEXT/HTML", try receivedAs(&f, offer)); // asked as the offer names it

    // Text alone: the best of its names the offer has.
    f.paste_text = "plain";
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, &.{formats.text}));
    try waitFor(&w, .paste);
    const text = (try w.readClipboardData(testing.allocator, &.{"text/plain"})).?;
    defer testing.allocator.free(text.data);
    try testing.expectEqualStrings("plain", text.data);
    try w.roundtrip(&globals);
    try testing.expectEqualStrings("UTF8_STRING", try receivedAs(&f, offer));

    // An image editor's copy: the PNG.
    const image: u32 = 0xff00_0002;
    f.paste_text = "\x89PNG...";
    try offerSelection(&f, &w, image, &.{ "image/png", "image/bmp" });
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, wanted));
    try waitFor(&w, .paste);
    const png = (try w.readClipboardData(testing.allocator, wanted)).?;
    defer testing.allocator.free(png.data);
    try testing.expectEqualStrings(formats.png, png.mime);
    try testing.expectEqualStrings("\x89PNG...", png.data);
    // Nothing it has: no paste, nothing asked of it.
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, &.{ formats.jpeg, formats.html }));
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    w.close();
    f.join();
}

test "two types asked for at once are read in turn: each asker gets its own, neither starves" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    const offer: u32 = 0xff00_0001;
    f.paste_text = "same bytes"; // the fake writes these for any type
    try offerSelection(&f, &w, offer, &.{ "text/html", "text/plain;charset=utf-8" });
    // Two widgets, each asking every frame until it has its paste, in
    // both orders.
    for ([_]bool{ false, true }) |html_first| {
        var got_html: ?[]u8 = null;
        var got_text: ?[]u8 = null;
        defer if (got_html) |d| testing.allocator.free(d);
        defer if (got_text) |d| testing.allocator.free(d);
        var frames: usize = 0;
        while (got_html == null or got_text == null) : (frames += 1) {
            try testing.expect(frames < 6);
            for (0..2) |n| {
                if ((n == 0) == html_first) {
                    if (got_html == null) if (try w.readClipboardData(testing.allocator, &.{formats.html})) |d| {
                        got_html = d.data;
                    };
                } else if (got_text == null) if (try w.readClipboardData(testing.allocator, &.{formats.text})) |d| {
                    got_text = d.data;
                };
            }
            if (got_html == null or got_text == null) try waitFor(&w, .paste);
        }
        try testing.expectEqualStrings("same bytes", got_html.?);
        try testing.expectEqualStrings("same bytes", got_text.?);
    }
    w.close();
    f.join();
}

test "an offer's bad and surplus types are dropped, and text still pastes past them" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    const offer: u32 = 0xff00_0001;
    f.paste_text = "still text";
    var types: [80][]const u8 = undefined;
    var names: [80][32]u8 = undefined;
    for (&types, &names, 0..) |*t, *n, i| t.* = try std.fmt.bufPrint(n, "application/x-filler-{d:0>4}", .{i});
    types[3] = "bad\x01type";
    try f.server.request(f.data_device_id, 0, .{offer});
    for (types) |t| try f.server.request(offer, 0, .{t});
    try f.server.request(offer, 0, .{"application/x-late"}); // past what's kept
    try f.server.request(offer, 0, .{"text/plain"}); // text is always kept
    try f.server.request(f.data_device_id, 5, .{offer});
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readClipboardData(testing.allocator, &.{ "bad\x01type", "application/x-late", formats.text }));
    try waitFor(&w, .paste);
    const got = (try w.readClipboardData(testing.allocator, &.{ "application/x-late", formats.text })).?;
    defer testing.allocator.free(got.data);
    try testing.expectEqualStrings(formats.text, got.mime);
    try testing.expectEqualStrings("still text", got.data);
    w.close();
    f.join();
}

/// A window with a keyboard, a data device and a primary selection
/// device, its first key press (serial 55) handled.
fn primaryWindow(f: *Fake) !Window {
    f.* = .{ .server = undefined, .client = undefined, .seat_caps = 2, .data_device = true, .primary = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    errdefer w.close();
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try f.server.request(w.keyboard, 3, .{ @as(u32, 55), @as(u32, 0), @as(u32, 30), @as(u32, 1) }); // key, serial 55
    try w.roundtrip(&globals);
    try testing.expect(f.primary_device != 0);
    return w;
}

test "selecting offers the text as the primary selection, not the clipboard; a send writes it" {
    var f: Fake = undefined;
    var w = try primaryWindow(&f);
    try testing.expect(try w.setPrimary("picked"));
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    const i = f.find(0, f.primary_device, 0).?; // set_selection(source, serial)
    var r = try f.logged(i, f.primary_device, 0);
    try testing.expectEqual(f.primary_source, try r.uint());
    try testing.expectEqual(55, try r.uint());
    try testing.expect(f.find(0, f.primary_source, 0) != null); // offer(mime)
    try testing.expectEqual(null, f.find(0, f.data_device_id, 1)); // the clipboard untouched

    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true }));
    defer _ = linux.close(p[0]);
    try f.server.request(f.primary_source, 0, .{ "text/plain;charset=utf-8", Connection.Fd{ .fd = p[1] } }); // send
    _ = linux.close(p[1]);
    try w.roundtrip(&globals);
    var buf: [64]u8 = undefined;
    const n = linux.read(p[0], &buf, buf.len);
    try testing.expectEqualStrings("picked", buf[0..n]);
    const own = (try w.readPrimary(testing.allocator)).?;
    defer testing.allocator.free(own);
    try testing.expectEqualStrings("picked", own);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));

    // Another client selected: our source is cancelled, nothing of ours left.
    try f.server.request(f.primary_source, 1, .{}); // cancelled
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readPrimary(testing.allocator));
    try w.roundtrip(&globals);
    try testing.expect(f.find(0, f.primary_source, 1) != null); // destroy
    w.close();
    f.join();
}

test "a middle-click paste reads another client's primary selection through a pipe" {
    var f: Fake = undefined;
    var w = try primaryWindow(&f);
    f.paste_text = "selected elsewhere";
    const offer: u32 = 0xff80_0001;
    try f.server.request(f.primary_device, 0, .{offer}); // data_offer
    try f.server.request(offer, 0, .{"image/png"}); // offer: not text
    try f.server.request(offer, 0, .{"UTF8_STRING"});
    try f.server.request(f.primary_device, 1, .{offer}); // selection
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readPrimary(testing.allocator));
    try waitFor(&w, .paste);
    const got = (try w.readPrimary(testing.allocator)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("selected elsewhere", got);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator)); // the clipboard is another thing

    // Cleared, and nonsense (an id never announced): nothing to paste.
    try f.server.request(f.primary_device, 1, .{@as(u32, 0)});
    try f.server.request(f.primary_device, 1, .{@as(u32, 0xff80_0099)});
    try f.server.request(f.primary_device, 7, .{}); // no such event
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readPrimary(testing.allocator));
    w.close();
    f.join();
}

test "without primary-selection-unstable-v1 a selection stays in the window, and nothing breaks" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 2, .data_device = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try testing.expectEqual(null, try w.readPrimary(testing.allocator));
    try testing.expect(!try w.setPrimary("only here"));
    const own = (try w.readPrimary(testing.allocator)).?;
    defer testing.allocator.free(own);
    try testing.expectEqualStrings("only here", own);
    try w.roundtrip(&globals);
    try testing.expectEqual(null, f.find(0, f.data_device_id, 1)); // not on the clipboard either
    w.close();
    f.join();
}

/// A window with a keyboard and text input, its surface entered by the
/// input method.
fn imeWindow(f: *Fake) !Window {
    f.* = .{ .server = undefined, .client = undefined, .seat_caps = 2, .text_input = true };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    errdefer w.close();
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try testing.expect(f.text_input_id != 0);
    try f.server.request(f.text_input_id, 0, .{w.surface}); // enter
    try w.roundtrip(&globals);
    return w;
}

test "a drag from another client: enter, motion, accepted by the app, dropped: its data read" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    f.paste_text = "file:///tmp/a.txt\r\n";
    const offer: u32 = 0xff00_0003;
    try f.server.request(f.data_device_id, 0, .{offer}); // data_offer
    try f.server.request(offer, 0, .{"text/uri-list"});
    try f.server.request(offer, 0, .{"text/plain;charset=utf-8"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 9), f.surface, fx(10), fx(20.5), offer }); // enter
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    const in = nextOf(&w, .drag_enter).?;
    try testing.expectEqual(Event.DragEnter{ .x = 10, .y = 20.5, .text = true, .uris = true }, in);
    try w.roundtrip(&globals);
    try testing.expect(f.find(0, offer, 4) != null); // set_actions: copy
    try w.acceptDrag("text/uri-list");
    try f.server.request(f.data_device_id, 3, .{ @as(u32, 0), fx(30), fx(40) }); // motion
    try w.roundtrip(&globals);
    try testing.expectEqual(Event.Point{ .x = 30, .y = 40 }, nextOf(&w, .drag_motion).?);
    try testing.expect(f.find(0, offer, 0) != null); // accept(serial, mime)
    try f.server.request(f.data_device_id, 4, .{}); // drop
    try w.roundtrip(&globals);
    try waitFor(&w, .drop);
    try testing.expectEqualStrings("file:///tmp/a.txt\r\n", w.dropData().?.data);
    try testing.expectEqualStrings("text/uri-list", w.dropData().?.kind);
    try w.roundtrip(&globals);
    const finish = f.find(0, offer, 3).?; // finish, then destroy
    try testing.expect(f.find(finish, offer, 2) != null);
    w.close();
    f.join();
}

test "a drag that leaves, or is dropped where nothing takes it, is no drop; nonsense is ignored" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    var globals: Globals = .{};
    try f.server.request(f.data_device_id, 3, .{ @as(u32, 0), fx(1), fx(1) }); // motion with no drag
    try f.server.request(f.data_device_id, 4, .{}); // drop with no drag
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 1), f.surface, fx(1), fx(1), @as(u32, 0xff00_0077) }); // never announced
    try w.roundtrip(&globals);
    try testing.expectEqual(null, nextOf(&w, .drag_enter));
    try testing.expectEqual(null, nextOf(&w, .drop));

    const offer: u32 = 0xff00_0004;
    try f.server.request(f.data_device_id, 0, .{offer});
    try f.server.request(offer, 0, .{"text/plain"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 2), f.surface, fx(1), fx(1), offer });
    try f.server.request(f.data_device_id, 2, .{}); // leave
    try w.roundtrip(&globals);
    try testing.expect(nextOf(&w, .drag_enter) != null);
    try testing.expect(nextOf(&w, .drag_leave) != null);
    try w.roundtrip(&globals);
    try testing.expect(f.find(0, offer, 2) != null); // destroyed

    const other: u32 = 0xff00_0005;
    try f.server.request(f.data_device_id, 0, .{other});
    try f.server.request(other, 0, .{"text/plain"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 3), f.surface, fx(1), fx(1), other });
    try f.server.request(f.data_device_id, 4, .{}); // dropped, never accepted
    try w.roundtrip(&globals);
    try testing.expect(nextOf(&w, .drag_enter) != null);
    try testing.expect(nextOf(&w, .drag_leave) != null);
    try testing.expectEqual(null, w.dropData());
    try w.roundtrip(&globals);
    try testing.expectEqual(null, f.find(0, other, 1)); // nothing received
    w.close();
    f.join();
}

test "a drop lands where the pointer is at the scale it's dropped at" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    f.paste_text = "x";
    const offer: u32 = 0xff00_0006;
    try f.server.request(f.data_device_id, 0, .{offer});
    try f.server.request(offer, 0, .{"text/plain"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 9), f.surface, fx(10), fx(10), offer });
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try w.acceptDrag("text/plain");
    w.scale120 = 240; // as a preferred-scale event would
    try f.server.request(f.data_device_id, 4, .{}); // drop
    try w.roundtrip(&globals);
    var at: ?Event.Point = null;
    for (0..500) |_| {
        at = nextOf(&w, .drop);
        if (at != null) break;
        _ = try w.wait(10);
    }
    try testing.expectEqual(Event.Point{ .x = 20, .y = 20 }, at.?);
    w.close();
    f.join();
}

test "a drag that comes in while the last drop is still read doesn't lose that drop" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    f.hold_receive = true;
    const first: u32 = 0xff00_0007;
    try f.server.request(f.data_device_id, 0, .{first});
    try f.server.request(first, 0, .{"text/plain"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 1), f.surface, fx(1), fx(1), first });
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try w.acceptDrag("text/plain");
    try f.server.request(f.data_device_id, 4, .{}); // drop: read starts
    try w.roundtrip(&globals);
    const second: u32 = 0xff00_0008;
    try f.server.request(f.data_device_id, 0, .{second});
    try f.server.request(second, 0, .{"text/plain"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 2), f.surface, fx(1), fx(1), second });
    try w.roundtrip(&globals);
    try testing.expect(f.held_fd >= 0);
    _ = data_device.Clipboard.writeNoSignal(f.held_fd, "first");
    _ = linux.close(f.held_fd);
    try waitFor(&w, .drop);
    try testing.expectEqualStrings("first", w.dropData().?.data);
    w.close();
    f.join();
}

test "a drop read in full and a new drag entering before the app takes it: the drop keeps its data" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    f.paste_text = "first";
    const first: u32 = 0xff00_0009;
    try f.server.request(f.data_device_id, 0, .{first});
    try f.server.request(first, 0, .{"text/plain"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 1), f.surface, fx(1), fx(1), first });
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    try w.acceptDrag("text/plain");
    try f.server.request(f.data_device_id, 4, .{}); // drop
    try w.roundtrip(&globals);
    // Read, its event waiting (the app isn't drawing).
    const queued = struct {
        fn drop(win: *const Window) bool {
            for (0..win.events.len) |k| if (win.events.items[(win.events.head + k) % event.Queue.capacity] == .drop) return true;
            return false;
        }
    }.drop;
    for (0..500) |_| {
        if (queued(&w)) break;
        _ = try w.wait(10);
    }
    try testing.expect(queued(&w));
    const second: u32 = 0xff00_000a;
    try f.server.request(f.data_device_id, 0, .{second});
    try f.server.request(second, 0, .{"text/plain"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 2), f.surface, fx(1), fx(1), second });
    try w.roundtrip(&globals);
    try waitFor(&w, .drop);
    try testing.expectEqualStrings("first", w.dropData().?.data);
    w.close();
    f.join();
}

/// Waits (up to 5 s) until an event `tag` arrives.
/// A window with a pointer, a keyboard and a data device, a button
/// pressed on it (serial 66).
fn dragWindow(f: *Fake) !Window {
    f.* = .{ .server = undefined, .client = undefined, .seat_caps = 3, .data_device = true };
    var w = try openWithPointer(f);
    errdefer w.close();
    try f.server.request(w.pointer, 0, .{ @as(u32, 65), w.surface, fx(1), fx(1) }); // enter
    try f.server.request(w.pointer, 3, .{ @as(u32, 66), @as(u32, 0), @as(u32, 0x110), @as(u32, 1) }); // button: left down
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    while (w.nextEvent()) |_| {}
    return w;
}

test "a drag out: a source with its formats and actions, start_drag from the press with an icon; the other app's read written; ended as a move" {
    var f: Fake = undefined;
    var w = try dragWindow(&f);
    var px = [_]u32{ 0xff00_00ff, 0, 0, 0xff00_00ff };
    const icon: Bitmap = .{ .pixels = &px, .width = 2, .height = 2, .stride = 2 };
    try testing.expect(try w.startDrag(&.{.{ .mime = "text/uri-list", .data = "file:///a\r\n" }}, .{ .copy = true, .move = true }, icon));
    var globals: Globals = .{};
    try w.roundtrip(&globals);
    const source = f.source;
    try testing.expect(source != 0);
    var r = try f.logged(f.find(0, source, 0).?, source, 0); // offer(mime)
    try testing.expectEqualStrings("text/uri-list", (try r.string()).?);
    r = try f.logged(f.find(0, source, 2).?, source, 2); // set_actions(copy | move)
    try testing.expectEqual(3, try r.uint());
    r = try f.logged(f.find(0, f.data_device_id, 0).?, f.data_device_id, 0); // start_drag(source, origin, icon, serial)
    try testing.expectEqual(source, try r.uint());
    try testing.expectEqual(w.surface, try r.uint());
    const icon_surface = try r.uint();
    try testing.expect(icon_surface != 0 and icon_surface != w.surface);
    try testing.expectEqual(66, try r.uint());
    try testing.expect(f.find(0, icon_surface, 6) != null); // committed with its buffer

    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true }));
    defer _ = linux.close(p[0]);
    try f.server.request(source, 1, .{ "text/uri-list", Connection.Fd{ .fd = p[1] } }); // send
    _ = linux.close(p[1]);
    try f.server.request(source, 5, .{@as(u32, 2)}); // action: move
    try f.server.request(source, 3, .{}); // dnd_drop_performed
    try f.server.request(source, 4, .{}); // dnd_finished
    try w.roundtrip(&globals);
    var buf: [64]u8 = undefined;
    const n = linux.read(p[0], &buf, buf.len);
    try testing.expectEqualStrings("file:///a\r\n", buf[0..n]);
    try testing.expectEqual(.move, nextOf(&w, .drag_end).?);
    try w.roundtrip(&globals);
    try testing.expect(f.find(0, source, 1) != null); // destroyed
    try testing.expect(f.find(0, icon_surface, 0) != null); // and its icon
    w.close();
    f.join();
}

test "a drag out refused is cancelled; one the app cancels ends with no event; none before a press" {
    var f: Fake = undefined;
    var w = try dragWindow(&f);
    var globals: Globals = .{};
    try testing.expect(try w.startDrag(&.{.{ .mime = "text/plain", .data = "hi" }}, .{}, null));
    try w.roundtrip(&globals);
    const first = f.source;
    var r = try f.logged(f.find(0, f.data_device_id, 0).?, f.data_device_id, 0);
    _ = try r.uint();
    _ = try r.uint();
    try testing.expectEqual(0, try r.uint()); // no icon
    try f.server.request(first, 2, .{}); // cancelled
    try w.roundtrip(&globals);
    try testing.expectEqual(.cancelled, nextOf(&w, .drag_end).?);
    try w.roundtrip(&globals);
    try testing.expect(f.find(0, first, 1) != null);

    try testing.expect(try w.startDrag(&.{.{ .mime = "text/plain", .data = "hi" }}, .{}, null));
    try w.roundtrip(&globals);
    const second = f.source;
    try testing.expect(second != first);
    w.cancelDrag();
    try w.roundtrip(&globals);
    try testing.expect(f.find(0, second, 1) != null);
    try f.server.request(second, 2, .{}); // late: the compositor sent it before it saw the destroy
    try w.roundtrip(&globals);
    try testing.expectEqual(null, nextOf(&w, .drag_end));
    try testing.expectError(error.InvalidFormat, w.startDrag(&.{.{ .mime = "bad\n", .data = "" }}, .{}, null));
    w.close();
    f.join();

    var g: Fake = undefined;
    var v = try clipboardWindow(&g); // a key pressed, never a button
    try testing.expect(!try v.startDrag(&.{.{ .mime = "text/plain", .data = "hi" }}, .{}, null));
    try v.roundtrip(&globals);
    try testing.expectEqual(null, g.find(0, g.data_device_id, 0));
    v.close();
    g.join();
}

test "a drag out back over the window: the app's drag, accepted as its own type, dropped with nothing read and finished" {
    var f: Fake = undefined;
    var w = try dragWindow(&f);
    var globals: Globals = .{};
    try testing.expect(try w.startDrag(&.{.{ .mime = "text/plain", .data = "words" }}, .{ .move = true }, null));
    try w.roundtrip(&globals);
    try f.server.request(w.pointer, 1, .{ @as(u32, 67), w.surface }); // leave: the compositor took the pointer
    const offer: u32 = 0xff00_0010; // our own source's, as the compositor makes one
    try f.server.request(f.data_device_id, 0, .{offer});
    try f.server.request(offer, 0, .{"text/plain;charset=utf-8"});
    try f.server.request(f.data_device_id, 1, .{ @as(u32, 70), w.surface, fx(5), fx(6), offer }); // enter
    try w.roundtrip(&globals);
    try testing.expect(nextOf(&w, .drag_enter) != null);
    try w.roundtrip(&globals);
    var r = try f.logged(f.find(0, offer, 4).?, offer, 4); // set_actions: copy and move, copy preferred
    try testing.expectEqual(3, try r.uint());
    try testing.expectEqual(1, try r.uint());
    try w.acceptDrag("zui/whatever"); // the app's own kind: accepted as what we offer
    try w.roundtrip(&globals);
    r = try f.logged(f.find(0, offer, 0).?, offer, 0); // accept(serial, mime)
    try testing.expectEqual(70, try r.uint());
    try testing.expectEqualStrings("text/plain;charset=utf-8", (try r.string()).?);
    try f.server.request(f.data_device_id, 4, .{}); // drop
    try w.roundtrip(&globals);
    try testing.expectEqual(Event.Point{ .x = 5, .y = 6 }, nextOf(&w, .drop).?);
    try testing.expectEqual(null, w.dropData()); // the app has its data
    try w.roundtrip(&globals);
    try testing.expectEqual(null, f.find(0, offer, 1)); // nothing received
    const finish = f.find(0, offer, 3).?; // finished, then destroyed
    try testing.expect(f.find(finish, offer, 2) != null);
    w.close();
    f.join();
}

/// A window with a pointer and a data device (`w`, opened in place: the
/// second points at it), a second one opened from it, and a press on
/// the second (the serial a drag out needs).
fn twoDragWindows(f: *Fake, w: *Window) !*Window {
    f.* = .{ .server = undefined, .client = undefined, .seat_caps = 3, .data_device = true };
    w.* = try openWithPointer(f);
    errdefer w.close();
    const o = try w.openWindow("second", 30, 20);
    try f.server.request(w.pointer, 0, .{ @as(u32, 65), o.surface, fx(1), fx(1) }); // enter
    try f.server.request(w.pointer, 3, .{ @as(u32, 66), @as(u32, 0), @as(u32, 0x110), @as(u32, 1) }); // button: left down
    try settle(w);
    while (w.nextEvent()) |_| {}
    while (o.nextEvent()) |_| {}
    return o;
}

/// Announces `offer` with `mime` and enters it on `surface`.
fn enterOffer(f: *Fake, offer: u32, mime: []const u8, serial: u32, surface: u32) !void {
    try f.server.request(f.data_device_id, 0, .{offer}); // data_offer
    try f.server.request(offer, 0, .{mime});
    try f.server.request(f.data_device_id, 1, .{ serial, surface, fx(1), fx(1), offer }); // enter
}

test "#548: our drag from one window dropped on another: its data is read, as another app's" {
    var f: Fake = undefined;
    var w: Window = undefined;
    const o = try twoDragWindows(&f, &w);
    try testing.expect(try o.startDrag(&.{.{ .mime = "text/plain", .data = "words" }}, .{ .move = true }, null));
    f.paste_text = "words"; // the fake writes for our source
    const offer: u32 = 0xff00_0010;
    try enterOffer(&f, offer, "text/plain;charset=utf-8", 70, w.surface);
    try settle(&w);
    try testing.expect(nextOf(&w, .drag_enter) != null);
    try settle(&w); // the fake has seen set_actions
    var r = try f.logged(f.find(0, offer, 4).?, offer, 4); // set_actions: ours may be a move
    try testing.expectEqual(3, try r.uint());
    try w.acceptDrag("text/plain");
    try f.server.request(f.data_device_id, 4, .{}); // drop
    try waitFor(&w, .drop);
    try testing.expectEqualStrings("words", w.dropData().?.data);
    w.close();
    o.close();
    f.join();
}

test "#795: our drag of the app's own kind over another of our windows is ours there: entered, dropped with nothing read, finished" {
    var f: Fake = undefined;
    var w: Window = undefined;
    const o = try twoDragWindows(&f, &w);
    try testing.expect(try o.startDrag(&.{.{ .mime = "zui/tab", .data = "" }}, .{}, null));
    const offer: u32 = 0xff00_0020;
    try enterOffer(&f, offer, "zui/tab", 70, w.surface);
    try settle(&w);
    try testing.expect((nextOf(&w, .drag_enter) orelse return error.TestUnexpectedResult).own);
    try w.acceptDrag("zui/tab");
    try f.server.request(f.data_device_id, 4, .{}); // drop
    try waitFor(&w, .drop);
    try settle(&w);
    try testing.expectEqual(null, f.find(0, offer, 1)); // no receive
    try testing.expect(f.find(0, offer, 3) != null); // finish
    try testing.expectEqual(null, w.dropData());
    w.close();
    o.close();
    f.join();
}

test "#548: only the window a drag is over says whether it takes it" {
    var f: Fake = undefined;
    var w: Window = undefined;
    const o = try twoDragWindows(&f, &w);
    const offer: u32 = 0xff00_0011;
    try enterOffer(&f, offer, "text/plain", 70, o.surface);
    try settle(&w);
    try o.acceptDrag("text/plain");
    try settle(&w);
    const accepted = f.find(0, offer, 0).?;
    try w.acceptDrag(null); // the other window, building with no drag
    try settle(&w);
    try testing.expectEqual(null, f.find(accepted + 1, offer, 0));
    try o.acceptDrag(null); // the window under it may still refuse
    try settle(&w);
    try testing.expect(f.find(accepted + 1, offer, 0) != null);
    w.close();
    o.close();
    f.join();
}

test "#548: a paste goes to the window that pasted while a drag is over another" {
    var f: Fake = undefined;
    var w: Window = undefined;
    const o = try twoDragWindows(&f, &w);
    try enterOffer(&f, 0xff00_0012, "text/plain", 70, o.surface);
    f.paste_text = "pasted";
    const sel: u32 = 0xff00_0013;
    try f.server.request(f.data_device_id, 0, .{sel}); // data_offer
    try f.server.request(sel, 0, .{"text/plain"});
    try f.server.request(f.data_device_id, 5, .{sel}); // selection
    try settle(&w);
    try testing.expectEqual(null, try w.readClipboard(testing.allocator));
    try waitFor(&w, .paste);
    w.close();
    o.close();
    f.join();
}

test "#548: a drag out ends in the window it started from, wherever the keyboard is" {
    var f: Fake = undefined;
    var w: Window = undefined;
    const o = try twoDragWindows(&f, &w);
    try testing.expect(try o.startDrag(&.{.{ .mime = "text/plain", .data = "words" }}, .{ .copy = true }, null));
    try settle(&w);
    try f.server.request(f.source, 2, .{}); // cancelled
    try settle(&w);
    try testing.expectEqual(.cancelled, nextOf(o, .drag_end).?);
    try testing.expectEqual(null, nextOf(&w, .drag_end));
    w.close();
    o.close();
    f.join();
}

test "#548: a drop still read goes to the window it landed on, not one a later drag enters" {
    var f: Fake = undefined;
    var w: Window = undefined;
    const o = try twoDragWindows(&f, &w);
    f.hold_receive = true;
    try enterOffer(&f, 0xff00_0014, "text/plain", 70, o.surface);
    try settle(&w);
    try o.acceptDrag("text/plain");
    try f.server.request(f.data_device_id, 4, .{}); // drop: read starts
    try settle(&w);
    try enterOffer(&f, 0xff00_0015, "text/plain", 71, w.surface); // waits
    try settle(&w);
    try testing.expect(f.held_fd >= 0);
    _ = data_device.Clipboard.writeNoSignal(f.held_fd, "first");
    _ = linux.close(f.held_fd);
    try waitFor(o, .drop);
    try testing.expectEqualStrings("first", o.dropData().?.data);
    try testing.expectEqual(null, nextOf(&w, .drop));
    w.close();
    o.close();
    f.join();
}

test "#548: our drag cut short on another window isn't finished, so the source doesn't take it as moved" {
    testing.log_level = .err; // its warnings are expected (#606)
    var f: Fake = undefined;
    var w: Window = undefined;
    const o = try twoDragWindows(&f, &w);
    try testing.expect(try o.startDrag(&.{.{ .mime = "text/plain", .data = "words" }}, .{ .move = true }, null));
    f.hold_receive = true;
    const offer: u32 = 0xff00_0016;
    try enterOffer(&f, offer, "text/plain;charset=utf-8", 70, w.surface);
    try settle(&w);
    try w.acceptDrag("text/plain");
    try f.server.request(f.data_device_id, 4, .{}); // drop: read starts
    for (0..100) |_| if (f.held_fd < 0) try settle(&w);
    try testing.expect(f.held_fd >= 0);
    _ = data_device.Clipboard.writeNoSignal(f.held_fd, "wo"); // and then nothing
    defer _ = linux.close(f.held_fd);
    try settle(&w);
    w.clipboard.drop.deadline = 0; // given up on
    try waitFor(&w, .drop);
    try settle(&w);
    try testing.expectEqual(null, f.find(0, offer, 3)); // no finish
    try testing.expect(f.find(0, offer, 2) != null); // destroyed
    w.close();
    o.close();
    f.join();
}

test "#548: each window gets its own drop's data, whichever builds first" {
    var f: Fake = undefined;
    var w: Window = undefined;
    const o = try twoDragWindows(&f, &w);
    f.paste_text = "first";
    try enterOffer(&f, 0xff00_0017, "text/plain", 70, o.surface);
    try settle(&w);
    try o.acceptDrag("text/plain");
    try f.server.request(f.data_device_id, 4, .{}); // drop
    try waitFor(o, .drop);
    f.paste_text = "second";
    try enterOffer(&f, 0xff00_0018, "text/plain", 71, w.surface);
    try settle(&w);
    try w.acceptDrag("text/plain");
    try f.server.request(f.data_device_id, 4, .{}); // drop
    try waitFor(&w, .drop);
    try testing.expectEqualStrings("second", w.dropData().?.data);
    w.takeDrop();
    try testing.expectEqualStrings("first", o.dropData().?.data);
    o.takeDrop();
    try testing.expectEqual(null, o.dropData());
    w.close();
    o.close();
    f.join();
}

fn waitFor(w: *Window, comptime tag: std.meta.Tag(Event)) !void {
    for (0..500) |_| {
        while (w.nextEvent()) |e| if (e == tag) return;
        _ = try w.wait(10);
    }
    return error.Timeout;
}

fn nextOf(w: *Window, comptime tag: std.meta.Tag(Event)) ?@FieldType(Event, @tagName(tag)) {
    while (w.nextEvent()) |e| if (e == tag) return @field(e, @tagName(tag));
    return null;
}

test "text input is enabled where the app types, at its caret, in logical coordinates" {
    var f: Fake = undefined;
    var w = try imeWindow(&f);
    var globals: Globals = .{};
    try w.setTextInput(null);
    try w.roundtrip(&globals);
    try testing.expectEqual(null, f.find(0, f.text_input_id, 1)); // not wanted: not enabled
    try w.setTextInput(.{ .x = 20, .y = 40, .w = 2, .h = 16 });
    try w.roundtrip(&globals);
    const enable = f.find(0, f.text_input_id, 1).?;
    var r = try f.logged(f.find(enable, f.text_input_id, 6).?, f.text_input_id, 6); // set_cursor_rectangle
    try testing.expectEqual(20, try r.int());
    try testing.expectEqual(40, try r.int());
    try testing.expect(f.find(enable, f.text_input_id, 7) != null); // commit
    try w.setTextInput(null);
    try w.roundtrip(&globals);
    try testing.expect(f.find(enable, f.text_input_id, 2) != null); // disable
    w.close();
    f.join();
}

test "an input method's preedit and committed text arrive as events on done" {
    var f: Fake = undefined;
    var w = try imeWindow(&f);
    var globals: Globals = .{};
    try w.setTextInput(.{ .x = 0, .y = 0, .w = 1, .h = 10 });
    try w.roundtrip(&globals);
    const ti = f.text_input_id;
    try f.server.request(ti, 2, .{ "にほ", @as(i32, 6), @as(i32, 6) }); // preedit_string
    try w.roundtrip(&globals);
    try testing.expectEqual(null, nextOf(&w, .preedit)); // nothing before done
    try f.server.request(ti, 5, .{@as(u32, 1)}); // done
    try w.roundtrip(&globals);
    const p = nextOf(&w, .preedit).?;
    try testing.expectEqualStrings("にほ", p.slice());
    try testing.expectEqual(6, p.cursor.?);

    try f.server.request(ti, 3, .{"日本語の文章を入力するとこうなります"}); // commit_string, 54 bytes
    try f.server.request(ti, 5, .{@as(u32, 1)}); // done, preedit not sent: cleared
    try w.roundtrip(&globals);
    try testing.expectEqual(0, nextOf(&w, .preedit).?.len); // the preedit goes first
    try testing.expectEqualStrings("日本語の文章を入力するとこうなります", nextOf(&w, .text).?.slice()); // one event: 54 bytes

    // Malformed: a caret outside the text is hidden, a null string clears.
    try f.server.request(ti, 2, .{ "x", @as(i32, -5), @as(i32, 99) });
    try f.server.request(ti, 5, .{@as(u32, 1)});
    try w.roundtrip(&globals);
    try testing.expectEqual(null, nextOf(&w, .preedit).?.cursor);
    w.close();
    f.join();
}

test "leaving and entering again re-enables text input" {
    var f: Fake = undefined;
    var w = try imeWindow(&f);
    var globals: Globals = .{};
    try w.setTextInput(.{ .x = 0, .y = 0, .w = 1, .h = 10 });
    try w.roundtrip(&globals);
    const first = f.find(0, f.text_input_id, 1).?;
    try f.server.request(f.text_input_id, 1, .{w.surface}); // leave
    try f.server.request(f.text_input_id, 0, .{w.surface}); // enter
    try w.roundtrip(&globals); // handles enter: enable goes out after this sync
    try w.roundtrip(&globals); // the fake has seen it
    try testing.expect(f.find(first + 1, f.text_input_id, 1) != null); // enabled again
    w.close();
    f.join();
}

test "an input method batch that changes nothing queues nothing; a commit comes after a preedit, replacing an earlier one" {
    var f: Fake = undefined;
    var w = try imeWindow(&f);
    var globals: Globals = .{};
    try w.setTextInput(.{ .x = 0, .y = 0, .w = 1, .h = 10 });
    try w.roundtrip(&globals);
    const ti = f.text_input_id;
    while (w.nextEvent()) |_| {} // the window's own (resize...)
    try f.server.request(ti, 5, .{@as(u32, 1)}); // an empty done
    try w.roundtrip(&globals);
    try testing.expectEqual(null, w.nextEvent());
    try f.server.request(ti, 3, .{"first"});
    try f.server.request(ti, 3, .{"second"});
    try f.server.request(ti, 5, .{@as(u32, 1)});
    try w.roundtrip(&globals);
    // Committed text comes after a preedit event, even an unchanged one:
    // it marks the text as the input method's, not a key's.
    try testing.expectEqual(0, w.nextEvent().?.preedit.len);
    try testing.expectEqualStrings("second", w.nextEvent().?.text.slice());
    try testing.expectEqual(null, w.nextEvent());
    w.close();
    f.join();
}

test "wait wakes when a watched fd is readable (a debug request, a screen reader's call)" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var pipes: [2][2]linux.fd_t = undefined;
    for (&pipes) |*p| try testing.expectEqual(0, linux.pipe2(p, .{ .CLOEXEC = true }));
    defer for (pipes) |p| {
        _ = linux.close(p[0]);
        _ = linux.close(p[1]);
    };
    w.watch_fds[0] = pipes[0][0];
    w.watch_fds[max_watched - 1] = pipes[1][0];
    try testing.expect(!try w.wait(0)); // nothing yet
    _ = linux.write(pipes[1][1], "x", 1);
    try testing.expect(try w.wait(1000));
    var drop: [1]u8 = undefined;
    _ = linux.read(pipes[1][0], &drop, 1);
    try testing.expect(!try w.wait(0));
    _ = linux.write(pipes[0][1], "x", 1);
    try testing.expect(try w.wait(1000));
    w.close();
    f.join();
}

test "wait wakes when the wall-clock timer's time comes, and says so once" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const now_ns = @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec;
    _ = w.setWallTimer(now_ns + std.time.ns_per_s * 3600);
    try testing.expect(!try w.wait(0)); // an hour off
    try testing.expectEqual(.none, w.takeWallTimer());
    _ = w.setWallTimer(now_ns + 20 * std.time.ns_per_ms);
    try testing.expect(try w.wait(5000));
    try testing.expectEqual(.due, w.takeWallTimer());
    try testing.expectEqual(.none, w.takeWallTimer());
    try testing.expect(!try w.wait(0));
    w.close();
    f.join();
}

test "wait wakes when one of the app's fds is ready: a pipe read, then written" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true }));
    defer _ = linux.close(p[0]);
    defer _ = linux.close(p[1]);
    w.app_fds[0] = .{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 };
    w.app_fds_len = 1;
    try testing.expect(!try w.wait(0)); // nothing yet
    _ = linux.write(p[1], "x", 1);
    try testing.expect(try w.wait(1000));
    // The write end, waited for writing: a pipe with room is ready.
    w.app_fds[0] = .{ .fd = p[1], .events = linux.POLL.OUT, .revents = 0 };
    try testing.expect(try w.wait(1000));
    w.app_fds_len = 0; // none watched: the read end's byte doesn't count
    try testing.expect(!try w.wait(0));
    w.close();
    f.join();
}

test "wait wakes when the wake fd is readable (another thread asked for a frame)" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true }));
    defer _ = linux.close(p[0]);
    defer _ = linux.close(p[1]);
    w.wake_fd = p[0];
    try testing.expect(!try w.wait(0)); // nothing yet
    _ = linux.write(p[1], "x", 1);
    try testing.expect(try w.wait(1000));
    w.close();
    f.join();
}

test "a paster that doesn't read stalls nothing: the rest is written as it reads" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    var globals: Globals = .{};
    const text = try testing.allocator.alloc(u8, 1 << 20); // far more than a pipe holds
    defer testing.allocator.free(text);
    for (text, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    try testing.expect(try w.setClipboard(text));
    try w.roundtrip(&globals);
    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer _ = linux.close(p[0]);
    try f.server.request(f.source, 1, .{ "text/plain", Connection.Fd{ .fd = p[1] } }); // send
    _ = linux.close(p[1]);
    try w.roundtrip(&globals); // returns: the write didn't block on the full pipe
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    var buf: [64 << 10]u8 = undefined;
    for (0..10_000) |_| {
        const n = linux.read(p[0], &buf, buf.len);
        if (linux.errno(n) == .SUCCESS) {
            if (n == 0) break; // all written, closed
            try got.appendSlice(testing.allocator, buf[0..n]);
        }
        _ = try w.wait(1);
    }
    try testing.expectEqualSlices(u8, text, got.items);
    w.close();
    f.join();
}

test "late sends for any number of replaced sources get their fds closed" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    var globals: Globals = .{};
    _ = try w.setClipboard("first");
    try w.roundtrip(&globals);
    var p1: [2]linux.fd_t = undefined;
    var p2: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p1, .{ .CLOEXEC = true, .NONBLOCK = true }));
    try testing.expectEqual(0, linux.pipe2(&p2, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer _ = linux.close(p1[0]);
    defer _ = linux.close(p2[0]);
    f.late_send_fd = p1[1]; // sent for "first" before the compositor saw it destroyed
    // Eight more copies before any event is read: the destroyed sources
    // pile up behind syncs not yet answered.
    for (0..8) |_| _ = try w.setClipboard("later");
    try w.roundtrip(&globals);
    try f.server.request(f.source, 1, .{ "text/plain", Connection.Fd{ .fd = p2[1] } });
    _ = linux.close(p2[1]);
    try w.roundtrip(&globals);
    for (0..100) |_| _ = try w.wait(1); // writes finish
    var buf: [16]u8 = undefined;
    try testing.expectEqual(0, linux.read(p1[0], &buf, buf.len)); // closed, empty
    const n = linux.read(p2[0], &buf, buf.len);
    try testing.expectEqualStrings("later", buf[0..n]);
    w.close();
    f.join();
}

test "a paster that stops reading is given up on, its slot freed" {
    var f: Fake = undefined;
    var w = try clipboardWindow(&f);
    var globals: Globals = .{};
    w.clipboard.write_timeout_ms = 50;
    const text = try testing.allocator.alloc(u8, 1 << 20); // more than the pipe takes
    defer testing.allocator.free(text);
    @memset(text, 'x');
    try testing.expect(try w.setClipboard(text));
    try w.roundtrip(&globals);
    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer _ = linux.close(p[0]);
    try f.server.request(f.source, 1, .{ "text/plain", Connection.Fd{ .fd = p[1] } }); // send
    _ = linux.close(p[1]);
    try w.roundtrip(&globals);
    for (0..30) |_| _ = try w.wait(10); // nobody reads
    for (w.clipboard.writes) |wr| try testing.expectEqual(-1, wr.fd);
    var buf: [64 << 10]u8 = undefined;
    while (true) { // what fit in the pipe, then the end: we closed it
        const n = linux.read(p[0], &buf, buf.len);
        try testing.expectEqual(.SUCCESS, linux.errno(n));
        if (n == 0) break;
    }
    w.close();
    f.join();
}

test "#230: a second toplevel on one connection: its own configure and close; input goes to the window it entered" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    var tries: usize = 0;
    while ((w.pointer == 0 or w.keyboard == 0) and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(w.nextEvent().? == .resize);
    const o = try w.openWindow("second", 30, 20);
    try testing.expect(o.surface != w.surface and o.toplevel != w.toplevel);
    try testing.expectEqual(30, o.width); // the compositor left the size to it
    try testing.expectEqual(20, o.height);
    try testing.expect(o.nextEvent().? == .resize);
    try testing.expectEqual(null, w.nextEvent());

    // The pointer over the second window: its events go there.
    const p = w.pointer;
    try f.server.request(p, 0, .{ @as(u32, 1), o.surface, fx(3), fx(4) }); // enter
    try f.server.request(p, 3, .{ @as(u32, 2), @as(u32, 6), @as(u32, 0x110), @as(u32, 1) }); // left down
    try f.server.request(p, 5, .{});
    try expectEvents(o, &.{
        .{ .pointer_enter = .{ .x = 3, .y = 4 } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 3, .y = 4, .time = 6 } },
    });
    try testing.expectEqual(null, w.nextEvent());
    // It moves to the first: the leave goes to the second, the rest there.
    try f.server.request(p, 1, .{ @as(u32, 3), o.surface }); // leave
    try f.server.request(p, 0, .{ @as(u32, 4), w.surface, fx(1), fx(1) }); // enter
    try f.server.request(p, 5, .{});
    try expectEvents(&w, &.{.{ .pointer_enter = .{ .x = 1, .y = 1 } }});
    try expectEvents(o, &.{.pointer_leave});

    // The keyboard focus in the second window: keys go there.
    const k = w.keyboard;
    try sendKeymap(&f, k, 1, test_keymap, test_keymap.len);
    try f.server.request(k, 5, .{ @as(i32, 0), @as(i32, 600) }); // repeat_info: no repeat
    try sendKeyboardEnter(&f, k, o.surface);
    try f.server.request(k, 3, .{ @as(u32, 5), @as(u32, 100), @as(u32, 30), @as(u32, 1) }); // key a down
    try expectEvents(o, &.{ .keyboard_enter, .{ .key = .{ .sym = .a, .code = 30, .pressed = true } }, .{ .text = .init("a") } });
    try testing.expectEqual(null, w.nextEvent());

    // Closing the second toplevel: a close for it alone.
    try f.server.request(o.toplevel, 1, .{});
    try expectEvents(o, &.{.close});
    try testing.expectEqual(null, w.nextEvent());

    // Each has its own frame callback.
    try o.present(try o.frame(), null);
    try testing.expect(!o.canDraw());
    try testing.expect(w.canDraw());
    try f.server.request(o.frame_callback, 0, .{@as(u32, 0)}); // done
    tries = 0;
    while (!o.canDraw() and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(o.canDraw());

    const toplevel = o.toplevel;
    o.close();
    try testing.expectEqual(0, w.others.items.len);
    w.close();
    f.join();
    // Its own objects went; the first window's toplevel stayed until its close.
    const gone = f.find(0, toplevel, op.toplevel_destroy).?;
    try testing.expect(f.find(0, f.toplevel, op.toplevel_destroy).? > gone);
}

test "#563: the first window retired: its toplevel goes, the second keeps the connection, its events and its frames" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    const o = try w.openWindow("second", 30, 20);
    const main_toplevel = w.toplevel;
    const main_surface = w.surface;
    w.retire();
    try testing.expect(w.retired);
    try testing.expectEqual(0, w.surface);
    try testing.expect(w.canDraw()); // nothing of its own to wait for
    // The second still hears the compositor through the first's
    // connection: a close for it alone.
    while (o.nextEvent()) |_| {} // its first resize
    try f.server.request(o.toplevel, 1, .{});
    var tries: u32 = 0;
    while (o.events.len == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try expectEvents(o, &.{.close});
    // And draws.
    try o.present(try o.frame(), null);
    try testing.expect(!o.canDraw());
    try f.server.request(o.frame_callback, 0, .{@as(u32, 0)}); // done
    tries = 0;
    while (!o.canDraw() and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(o.canDraw());
    const toplevel = o.toplevel;
    o.close();
    w.close();
    f.join();
    // The first's toplevel and surface went at its retire, before the second's.
    const gone = f.find(0, main_toplevel, op.toplevel_destroy).?;
    try testing.expect(gone < f.find(0, toplevel, op.toplevel_destroy).?);
    try testing.expect(f.find(0, main_surface, op.surface_destroy).? < f.find(0, toplevel, op.toplevel_destroy).?);
}

test "#230: the first window's close destroys the others' toplevels; each frees itself after" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    const o = try w.openWindow("second", 30, 20);
    const toplevel = o.toplevel;
    try w.setAppId("org.example.App");
    w.close();
    f.join();
    o.close(); // after its first: frees itself, sends nothing
    try testing.expect(f.find(0, toplevel, op.toplevel_destroy) != null);
}

test "#230: Ui.run opens a second toplevel, draws it on its own surface, and closes it alone at its close" {
    const Ui = @import("../../core/Ui.zig");
    var f: Fake = .{ .server = undefined, .client = undefined, .others_size = .{ 0, 0 } };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fake: *Fake,
        ui: *Ui,
        main_toplevel: u32,
        surface: u32 = 0,
        toplevel: u32 = 0,
        heard: bool = false,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            try fr.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = fr.width, .h = fr.height }, .color = .hex(0x336699) } });
            if (fr.window_id == .main) return;
            const o = app.ui.platformWindow(Window, fr.window_id).?;
            try testing.expectEqual(30, fr.width); // its own size
            if (app.toplevel == 0) try app.fake.server.request(o.toplevel, 1, .{}); // the user closes it
            app.surface = o.surface;
            app.toplevel = o.toplevel;
            for (fr.events) |e| if (e == .close) {
                app.heard = true;
                try app.fake.server.request(app.main_toplevel, 1, .{}); // then the main one
            };
        }
    };
    var app: App = .{ .fake = &f, .ui = &ui, .main_toplevel = w.toplevel };
    _ = try ui.openWindow(.{ .title = "second", .width = 30, .height = 20 });
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.heard);
    try testing.expectEqual(0, w.others.items.len);
    w.close();
    f.join();
    const title = f.find(0, app.toplevel, op.toplevel_set_title).?;
    var r = try f.logged(title, app.toplevel, op.toplevel_set_title);
    try testing.expectEqualStrings("second", (try r.string()).?);
    _ = f.find(title, app.surface, op.surface_attach).?; // its frame, on its surface
    try testing.expect(f.find(title, app.toplevel, op.toplevel_destroy).? < f.find(title, app.main_toplevel, op.toplevel_destroy).?);
}

test "#789: through zui.Window, Ui.run drives Wayland, and platformWindow gives another window's backend" {
    const Ui = @import("../../core/Ui.zig");
    const System = @import("../system_window.zig").Window;
    var f: Fake = .{ .server = undefined, .client = undefined, .others_size = .{ 0, 0 } };
    try f.init();
    defer f.closePool();
    var sw: System = .{ .wayland = try Window.open(testing.allocator, f.client, "main", null) };
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fake: *Fake,
        ui: *Ui,
        main_toplevel: u32,
        found: bool = false,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            try fr.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = fr.width, .h = fr.height }, .color = .hex(0x336699) } });
            try testing.expectEqual(null, app.ui.platformWindow(System, .main)); // the app has it
            if (fr.window_id == .main) return;
            const o = app.ui.platformWindow(System, fr.window_id).?.wayland;
            try testing.expectEqual(app.ui.platformWindow(Window, fr.window_id).?, o);
            if (!app.found) {
                app.found = true;
                try app.fake.server.request(o.toplevel, 1, .{}); // closed
                try app.fake.server.request(app.main_toplevel, 1, .{}); // then the main one
            }
        }
    };
    var app: App = .{ .fake = &f, .ui = &ui, .main_toplevel = sw.wayland.toplevel };
    _ = try ui.openWindow(.{ .title = "second", .width = 30, .height = 20 });
    try ui.run(testing.io, &sw, &app, App.build);
    try testing.expect(app.found);
    sw.close();
    f.join();
}

test "Ui.run with confirm_close: xdg_toplevel.close is asked; refused, it comes again, then answered" {
    const Ui = @import("../../core/Ui.zig");
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    defer f.closePool();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.confirm_close = true;
    const App = struct {
        fake: *Fake,
        toplevel: u32,
        asked: u32 = 0,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            if (!fr.close_requested) return;
            app.asked += 1;
            // Refused the first time (a dialog would show); the user
            // closes again from the compositor, and this time it goes.
            if (app.asked == 1) try app.fake.server.request(app.toplevel, 1, .{}) else fr.closeWindow();
        }
    };
    var app: App = .{ .fake = &f, .toplevel = w.toplevel };
    try f.server.request(w.toplevel, 1, .{}); // xdg_toplevel.close
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqual(2, app.asked);
    w.close();
    f.join();
}

/// A window with a pointer and a keyboard, its first events taken.
fn popupWindow(f: *Fake) !Window {
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    var tries: usize = 0;
    while ((w.pointer == 0 or w.keyboard == 0) and tries < 50) : (tries += 1) _ = try w.wait(20);
    while (w.nextEvent()) |_| {}
    return w;
}

/// Waits until the popup `key` is placed (or done).
fn waitPlaced(w: *Window, key: u64) !Place {
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        const places = try w.popupPlaces(testing.allocator);
        defer testing.allocator.free(places);
        for (places) |p| if (p.key == key and (p.box != null or p.done)) return p;
        _ = try w.wait(20);
    }
    return error.TestNotPlaced;
}

/// Test helper: the window list watched, and the id the fake saw it
/// bound with (`id`: the fake's field).
fn watchedForeign(w: *Window, id: *const u32) !u32 {
    try w.watchForeign();
    var tries: usize = 0;
    while (@atomicLoad(u32, id, .acquire) == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(id.* != 0);
    return id.*;
}

/// Test helper: where the fake logged a request to (object, opcode), after as
/// many roundtrips as it takes (at most 50).
fn loggedSoon(w: *Window, f: *Fake, object: u32, opcode: u16) !usize {
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        if (f.find(0, object, opcode)) |i| return i;
        try settle(w);
    }
    return error.TestExpectedRequest;
}

/// Test helper: the windows listed now, in `arena`.
fn listed(w: *Window, arena: std.mem.Allocator) ![]const ForeignWindow {
    try settle(w);
    return w.foreignWindows(arena);
}

test "#807: without layer shell, no layer surface and no output bound" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(!w.canLayer());
    try testing.expectError(error.Unsupported, w.openLayer(.{ .width = 10, .height = 10 }));
    try settle(&w);
    try testing.expectEqual(0, f.output_id);
    w.close();
    f.join();
}

test "#807: a panel: its role asked as it is, before its commit; its configure acked; keys make it activated" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3, .layer_shell = 4, .layer_size = .{ 1280, 0 } };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    try testing.expect(w.canLayer());
    try testing.expectError(error.InvalidLayer, w.openLayer(.{ .height = 30 })); // no anchors across
    const o = try w.openLayer(.{
        .layer = .top,
        .anchor = .{ .top = true, .left = true, .right = true },
        .height = 30,
        .exclusive_zone = 30,
        .margin = .{ .top = 1, .right = 2, .bottom = 3, .left = 4 },
        .keyboard = .on_demand,
        .output = "DP-1",
        .namespace = "panel",
    });
    try settle(&w); // the ack, sent as its configure was handled
    try testing.expectEqual(1280, o.reported_size.width); // its size told
    try testing.expect(o.layer_surface != 0 and o.toplevel == 0);
    const at = f.find(0, f.layer_shell_id, 0) orelse return error.TestExpectedRole;
    var r = try f.logged(at, f.layer_shell_id, 0);
    try testing.expectEqual(o.layer_surface, try r.uint());
    try testing.expectEqual(o.surface, try r.uint());
    try testing.expectEqual(f.output_id, try r.uint());
    try testing.expectEqual(2, try r.uint()); // top
    try testing.expectEqualStrings("panel", (try r.string()).?);
    const ls = o.layer_surface;
    r = try f.logged(f.find(at, ls, 0).?, ls, 0);
    try testing.expectEqual(0, try r.uint());
    try testing.expectEqual(30, try r.uint());
    r = try f.logged(f.find(at, ls, 1).?, ls, 1);
    try testing.expectEqual(13, try r.uint()); // top | left | right
    r = try f.logged(f.find(at, ls, 2).?, ls, 2);
    try testing.expectEqual(30, try r.int());
    r = try f.logged(f.find(at, ls, 3).?, ls, 3);
    for ([_]i32{ 1, 2, 3, 4 }) |m| try testing.expectEqual(m, try r.int());
    r = try f.logged(f.find(at, ls, 4).?, ls, 4);
    try testing.expectEqual(2, try r.uint()); // on demand
    const commit = f.find(at, o.surface, 6) orelse return error.TestExpectedCommit;
    for (0..5) |op_| try testing.expect(f.find(at, ls, @intCast(op_)).? < commit);
    // Configured: 1280 from the compositor, 30 its own.
    r = try f.logged(f.find(commit, ls, 6) orelse return error.TestExpectedAck, ls, 6);
    try testing.expectEqual(70, try r.uint());
    try testing.expectEqual(1280, o.width);
    try testing.expectEqual(30, o.height);
    // The keyboard on it: activated; gone elsewhere: not.
    var tries: usize = 0;
    while (w.keyboard == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try sendKeymap(&f, w.keyboard, 1, test_keymap, test_keymap.len);
    try sendKeyboardEnter(&f, w.keyboard, o.surface);
    try settle(&w);
    try testing.expect(o.activated);
    try f.server.request(w.keyboard, 2, .{ @as(u32, 9), o.surface }); // leave
    try settle(&w);
    try testing.expect(!o.activated);
    // Window requests have no toplevel to go to: nothing sent.
    const before = f.log_len;
    try o.request(.maximize);
    try o.setTitle("x");
    try o.setLimits(.{ .min_width = 10 });
    try settle(&w);
    try testing.expectEqual(null, f.find(before, 0, 9));
    try testing.expect(!o.canPopup());
    o.close();
    try settle(&w);
    try testing.expect(f.find(commit, ls, 7) != null); // destroyed
    w.close();
    f.join();
}

test "#807: the compositor's closed: gone, a close event, nothing drawn, then destroyed as the protocol says" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .layer_shell = 3 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    // v3: on demand isn't there, none is asked; an output not found: none.
    const o = try w.openLayer(.{ .width = 200, .height = 50, .keyboard = .on_demand, .output = "HDMI-9" });
    const ls = o.layer_surface;
    var r = try f.logged(f.find(0, ls, 4).?, ls, 4);
    try testing.expectEqual(0, try r.uint());
    r = try f.logged(f.find(0, f.layer_shell_id, 0).?, f.layer_shell_id, 0);
    _ = try r.uint();
    _ = try r.uint();
    try testing.expectEqual(0, try r.uint());
    try testing.expectEqual(200, o.width); // 0 in the configure: its own
    try testing.expectEqual(50, o.height);
    try testing.expect(o.canDraw());
    while (o.nextEvent()) |_| {}
    try f.server.request(ls, 1, .{}); // closed
    try settle(&w);
    try testing.expect(o.gone and !o.canDraw());
    try testing.expect(o.nextEvent().? == .close);
    o.close();
    try settle(&w);
    const destroyed = f.find(0, ls, 7) orelse return error.TestExpectedDestroy; // as closed asks
    try testing.expectEqual(null, f.find(destroyed + 1, ls, 7));
    w.close();
    f.join();
}

test "#807: review: closed before any configure: the open fails, nothing waits; no frame asked of a closed surface" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .layer_shell = 4, .layer_close_first = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    try testing.expectError(error.Closed, w.openLayer(.{ .width = 10, .height = 10 }));
    // A closed one once configured: no frame callback asked of it.
    f.layer_close_first = false;
    const o = try w.openLayer(.{ .width = 10, .height = 10 });
    try f.server.request(o.layer_surface, 1, .{}); // closed
    try settle(&w);
    const before = f.log_len;
    try o.requestFrame();
    try settle(&w);
    try testing.expectEqual(null, f.find(before, o.surface, 3));
    o.close();
    w.close();
    f.join();
}

test "#807: outputs by name; one removed is released and no longer found; hostile names cut" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .layer_shell = 4 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    const first_output = f.output_id;
    try testing.expectEqual(first_output, w.outputs.find("DP-1").?);
    try testing.expectEqual(null, w.outputs.find(""));
    const reg = w.registry;
    // A second output announced later: bound at once; a name past the cap cut.
    try f.server.request(reg, 0, .{ @as(u32, 30), "wl_output", @as(u32, 4) });
    try settle(&w);
    // The bind goes out while that roundtrip waits, after its sync: a
    // second one so the fake's own name for it ("DP-1") is in before ours.
    try settle(&w);
    const second = w.outputs.items[1].id;
    try testing.expect(second != 0);
    const long_buf: [100]u8 = @splat('A');
    const long: []const u8 = &long_buf;
    try f.server.request(second, 4, .{long});
    try f.server.request(second, 4, .{"\xff\xfe"}); // not UTF-8: no name
    try settle(&w);
    try testing.expectEqual(0, w.outputs.items[1].name().len);
    try f.server.request(second, 4, .{long});
    try settle(&w);
    try testing.expectEqual(@import("outputs.zig").max_name, w.outputs.items[1].name().len);
    try f.server.request(reg, 1, .{@as(u32, 2)}); // global_remove: DP-1
    try settle(&w);
    try settle(&w); // the release, sent while the first was answered
    try testing.expectEqual(null, w.outputs.find("DP-1"));
    try testing.expect(f.find(0, first_output, 0) != null); // released
    try testing.expectEqual(1, w.outputs.len);
    // Version 0 isn't a version: not bound.
    try f.server.request(reg, 0, .{ @as(u32, 35), "wl_output", @as(u32, 0) });
    try settle(&w);
    try testing.expectEqual(1, w.outputs.len);
    // Past max_outputs: ignored.
    for (0..@import("outputs.zig").max_outputs + 2) |i| try f.server.request(reg, 0, .{ @as(u32, @intCast(40 + i)), "wl_output", @as(u32, 2) });
    try settle(&w);
    try testing.expectEqual(@import("outputs.zig").max_outputs, w.outputs.len);
    w.close();
    f.join();
}

/// Test helper: the outputs listed now, in `arena`.
fn outputsNow(w: *Window, arena: std.mem.Allocator) ![]const WindowFrame.Output {
    try settle(w);
    return w.outputList(arena);
}

test "#924: outputs not bound until listed, once; by their xdg logical size, each event held until done; one removed: its xdg_output destroyed" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .xdg_output = 3 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(w.canListOutputs());
    try testing.expectEqual(0, (try outputsNow(&w, arena)).len);
    try testing.expectEqual(0, f.output_id); // no layer shell: nothing bound yet
    try testing.expectEqual(0, f.xdg_output_manager_id);
    const before = w.outputChanges();
    try w.watchOutputs();
    try w.watchOutputs(); // again: nothing
    var list = try outputsNow(&w, arena);
    try testing.expect(f.output_id != 0 and f.xdg_output_manager_id != 0);
    try testing.expectEqual(1, f.xdg_outputs_len);
    const xdg = f.xdg_outputs[0][0];
    try testing.expectEqual(f.output_id, f.xdg_outputs[0][1]);
    try testing.expectEqual(1, list.len); // its first done: listed
    try testing.expectEqualStrings("DP-1", list[0].name);
    try testing.expect(w.outputChanges() != before);
    const out = f.output_id;
    try f.server.request(out, 0, .{ @as(i32, 0), @as(i32, 0), @as(i32, 600), @as(i32, 340), @as(i32, 0), "Dell", "U2720Q", @as(i32, 0) }); // geometry
    try f.server.request(out, 1, .{ @as(u32, 3), @as(i32, 2560), @as(i32, 1440), @as(i32, 60000) }); // current, preferred
    try f.server.request(out, 1, .{ @as(u32, 0), @as(i32, 1920), @as(i32, 1080), @as(i32, 60000) }); // another, not current
    try f.server.request(out, 3, .{@as(i32, 2)}); // scale
    try f.server.request(out, 5, .{"Dell Inc. U2720Q"}); // description
    try f.server.request(xdg, 1, .{ @as(i32, 1707), @as(i32, 960) }); // logical_size
    const held = w.outputChanges();
    list = try outputsNow(&w, arena);
    try testing.expectEqual(0, list[0].width); // not yet: no done
    try testing.expectEqualStrings("", list[0].description);
    try testing.expectEqual(held, w.outputChanges());
    try f.server.request(out, 2, .{}); // done
    list = try outputsNow(&w, arena);
    try testing.expectEqual(1707, list[0].width);
    try testing.expectEqual(960, list[0].height);
    try testing.expectEqual(1.5, list[0].scale);
    try testing.expectEqual(null, list[0].primary);
    try testing.expectEqualStrings("Dell Inc. U2720Q", list[0].description);
    try testing.expect(w.outputChanges() != held);
    // Gone: its xdg_output destroyed before the release, unlisted, a change.
    const removed = w.outputChanges();
    try f.server.request(w.registry, 1, .{@as(u32, 2)}); // global_remove
    try settle(&w);
    try testing.expectEqual(0, (try outputsNow(&w, arena)).len);
    const destroy = f.find(0, xdg, 0) orelse return error.TestExpectedDestroy;
    try testing.expect(destroy < (f.find(0, out, 0) orelse return error.TestExpectedRelease));
    try testing.expect(w.outputChanges() != removed);
    w.close();
    f.join();
}

test "#924: outputs bound for layer shell get their xdg_output once listed, not before" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .layer_shell = 4, .xdg_output = 2 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect(f.output_id != 0);
    try testing.expectEqual(0, f.xdg_outputs_len);
    try testing.expectEqual(0, (try outputsNow(&w, arena_state.allocator())).len); // known, not yet listed
    try w.watchOutputs();
    try settle(&w);
    try testing.expectEqual(1, f.xdg_outputs_len);
    try testing.expectEqual(f.output_id, f.xdg_outputs[0][1]);
    // Below v3 its own done takes its size.
    try f.server.request(f.xdg_outputs[0][0], 1, .{ @as(i32, 1280), @as(i32, 720) });
    try f.server.request(f.xdg_outputs[0][0], 2, .{});
    try testing.expectEqual(1280, (try outputsNow(&w, arena_state.allocator()))[0].width);
    w.close();
    f.join();
}

test "#924: without xdg-output, the mode over the scale, turned; below v2 at once; hostile values; out of memory" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try w.watchOutputs();
    try settle(&w);
    const out = f.output_id;
    try f.server.request(out, 0, .{ @as(i32, 0), @as(i32, 0), @as(i32, 0), @as(i32, 0), @as(i32, 0), "", "", @as(i32, 3) }); // 270°
    try f.server.request(out, 1, .{ @as(u32, 1), @as(i32, 2560), @as(i32, 1440), @as(i32, 60000) });
    try f.server.request(out, 3, .{@as(i32, 2)});
    try f.server.request(out, 2, .{});
    var list = try outputsNow(&w, arena);
    try testing.expectEqual(720, list[0].width);
    try testing.expectEqual(1280, list[0].height);
    try testing.expectEqual(2, list[0].scale);
    // Hostile: a transform past 7 none, sizes under 0, scale 0, a
    // description past the cap cut on a character, one not UTF-8 none.
    var long_buf: [401]u8 = @splat('a'); // "a" then "é"s: a cut lands inside one
    for (0..200) |i| long_buf[1 + 2 * i ..][0..2].* = "\xc3\xa9".*;
    try f.server.request(out, 0, .{ @as(i32, 0), @as(i32, 0), @as(i32, 0), @as(i32, 0), @as(i32, 0), "", "", @as(i32, 99) });
    try f.server.request(out, 1, .{ @as(u32, 1), @as(i32, 800), @as(i32, 600), @as(i32, 0) });
    try f.server.request(out, 3, .{@as(i32, 1)});
    try f.server.request(out, 2, .{});
    try testing.expectEqual(800, (try outputsNow(&w, arena))[0].width);
    try f.server.request(out, 1, .{ @as(u32, 1), @as(i32, -5), @as(i32, -7), @as(i32, 0) });
    try f.server.request(out, 3, .{@as(i32, 0)});
    try f.server.request(out, 5, .{@as([]const u8, &long_buf)});
    try f.server.request(out, 2, .{});
    list = try outputsNow(&w, arena);
    try testing.expectEqual(0, list[0].width);
    try testing.expectEqual(0, list[0].height);
    try testing.expectEqual(1, list[0].scale);
    try testing.expectEqual(@import("outputs.zig").max_description - 1, list[0].description.len); // é not halved
    try testing.expect(std.unicode.utf8ValidateSlice(list[0].description));
    try f.server.request(out, 5, .{"\xff\xfe"});
    try f.server.request(out, 2, .{});
    try testing.expectEqualStrings("", (try outputsNow(&w, arena))[0].description);
    // Version 1: no done, each event taken as it comes (and no name).
    try f.server.request(w.registry, 0, .{ @as(u32, 30), "wl_output", @as(u32, 1) });
    try settle(&w);
    try testing.expectEqual(1, (try outputsNow(&w, arena)).len); // not before an event
    const v1 = w.outputs.items[1].id;
    try f.server.request(v1, 1, .{ @as(u32, 1), @as(i32, 800), @as(i32, 600), @as(i32, 0) });
    list = try outputsNow(&w, arena);
    try testing.expectEqual(2, list.len);
    try testing.expectEqual(800, list[1].width);
    try testing.expectEqualStrings("", list[1].name);
    // Out of memory: an error, nothing kept.
    for (0..2) |i| {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        try testing.expectError(error.OutOfMemory, w.outputList(failing.allocator()));
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    w.close();
    f.join();
}

test "#924: below xdg-output v3 its done takes only its own state, wl_output's waits for wl_output.done" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .xdg_output = 2 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try w.watchOutputs();
    try testing.expectEqual(1, (try outputsNow(&w, arena)).len);
    const out = f.output_id;
    const xdg = f.xdg_outputs[0][0];
    try f.server.request(out, 1, .{ @as(u32, 1), @as(i32, 2560), @as(i32, 1440), @as(i32, 60000) });
    try f.server.request(out, 5, .{"Dell"});
    try f.server.request(xdg, 1, .{ @as(i32, 1280), @as(i32, 720) });
    try f.server.request(xdg, 2, .{}); // xdg_output.done: its size alone
    var list = try outputsNow(&w, arena);
    try testing.expectEqual(1280, list[0].width);
    try testing.expectEqual(1, list[0].scale); // the mode not yet
    try testing.expectEqualStrings("", list[0].description);
    try f.server.request(xdg, 1, .{ @as(i32, 1707), @as(i32, 960) });
    try f.server.request(out, 2, .{}); // wl_output.done: its state alone
    list = try outputsNow(&w, arena);
    try testing.expectEqual(1280, list[0].width);
    try testing.expectEqual(2, list[0].scale);
    try testing.expectEqualStrings("Dell", list[0].description);
    try f.server.request(xdg, 2, .{});
    list = try outputsNow(&w, arena);
    try testing.expectEqual(1707, list[0].width);
    try testing.expectEqual(1.5, list[0].scale);
    w.close();
    f.join();
}

test "#924: outputs bound for layer shell but not listed count no changes" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .layer_shell = 4 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    const before = w.outputChanges();
    try f.server.request(f.output_id, 2, .{}); // done
    try f.server.request(w.registry, 0, .{ @as(u32, 30), "wl_output", @as(u32, 4) });
    try settle(&w);
    try settle(&w); // its done, sent as it was bound
    try testing.expectEqual(2, w.outputs.len);
    try f.server.request(w.registry, 1, .{@as(u32, 30)}); // global_remove
    try settle(&w);
    try testing.expectEqual(1, w.outputs.len);
    try testing.expectEqual(before, w.outputChanges());
    w.close();
    f.join();
}

test "#924: xdg-output v2's name and description for a wl_output without them; wl_output's own kept" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .xdg_output = 2 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try w.watchOutputs();
    _ = try outputsNow(&w, arena);
    try f.server.request(w.registry, 0, .{ @as(u32, 30), "wl_output", @as(u32, 3) }); // no name event
    _ = try outputsNow(&w, arena);
    try settle(&w);
    try testing.expectEqual(2, f.xdg_outputs_len);
    const xdg = f.xdg_outputs[1][0];
    try f.server.request(xdg, 3, .{"eDP-1"}); // name
    try f.server.request(xdg, 4, .{"Built-in display"}); // description
    try f.server.request(xdg, 2, .{});
    // DP-1 (v4) names itself: xdg's name and description don't replace its.
    try f.server.request(f.output_id, 5, .{"Dell"});
    try f.server.request(f.output_id, 2, .{});
    try f.server.request(f.xdg_outputs[0][0], 3, .{"other"});
    try f.server.request(f.xdg_outputs[0][0], 4, .{"another"});
    try f.server.request(f.xdg_outputs[0][0], 2, .{});
    const list = try outputsNow(&w, arena);
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("DP-1", list[0].name);
    try testing.expectEqualStrings("Dell", list[0].description);
    try testing.expectEqualStrings("eDP-1", list[1].name);
    try testing.expectEqualStrings("Built-in display", list[1].description);
    try testing.expect(w.outputs.find("eDP-1") != null); // a layer surface's output by it
    w.close();
    f.join();
}

test "#924: an output gone before its events, one below v3 gone (destroyed, not released), past max_outputs while listed" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .xdg_output = 3 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try w.watchOutputs();
    _ = try outputsNow(&w, arena);
    // Announced and gone before its xdg_output says anything: what comes
    // after for either object is passed over.
    try f.server.request(w.registry, 0, .{ @as(u32, 30), "wl_output", @as(u32, 4) });
    try f.server.request(w.registry, 1, .{@as(u32, 30)});
    _ = try outputsNow(&w, arena);
    // The bind and get_xdg_output went out after that roundtrip's sync,
    // answered before the compositor read them: one more, so it has.
    try settle(&w);
    try testing.expectEqual(2, f.xdg_outputs_len);
    const gone_out = f.xdg_outputs[1][1];
    const gone_xdg = f.xdg_outputs[1][0];
    try f.server.request(gone_xdg, 1, .{ @as(i32, 640), @as(i32, 480) });
    try f.server.request(gone_out, 2, .{});
    var list = try outputsNow(&w, arena);
    try testing.expectEqual(1, list.len);
    try testing.expect(f.find(0, gone_xdg, 0) != null); // destroyed
    try testing.expect(f.find(0, gone_out, 0) != null); // released (v4)
    // Version 2: its xdg_output destroyed, the output not released (no
    // release below v3).
    try f.server.request(w.registry, 0, .{ @as(u32, 31), "wl_output", @as(u32, 2) });
    _ = try outputsNow(&w, arena);
    try settle(&w); // its get_xdg_output read (as above)
    const v2_out = f.xdg_outputs[2][1];
    const v2_xdg = f.xdg_outputs[2][0];
    try testing.expectEqual(2, (try outputsNow(&w, arena)).len);
    try f.server.request(w.registry, 1, .{@as(u32, 31)});
    list = try outputsNow(&w, arena);
    try settle(&w);
    try testing.expectEqual(1, list.len);
    try testing.expect(f.find(0, v2_xdg, 0) != null);
    try testing.expectEqual(null, f.find(0, v2_out, 0));
    // Past max_outputs while listed: the rest neither bound nor given an
    // xdg_output.
    const max = @import("outputs.zig").max_outputs;
    for (0..max + 2) |i| try f.server.request(w.registry, 0, .{ @as(u32, @intCast(40 + i)), "wl_output", @as(u32, 4) });
    list = try outputsNow(&w, arena);
    try settle(&w);
    try testing.expectEqual(max, w.outputs.len);
    try testing.expectEqual(3 + max - 1, f.xdg_outputs_len);
    try testing.expectEqual(max, (try outputsNow(&w, arena)).len);
    w.close();
    f.join();
}

test "#808: without a lock manager, no lock" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(!w.canLock());
    try testing.expectError(error.Unsupported, w.lock());
    try testing.expectEqual(null, try w.openLockSurface());
    try w.unlock(); // nothing to end
    w.close();
    f.join();
}

test "#808: a lock: a surface for each output at its size, keys there; unlocked, the surfaces end after the unlock" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3, .session_lock = true, .output2 = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    try testing.expect(w.canLock());
    try testing.expectEqual(null, try w.openLockSurface()); // no lock asked
    try w.lock();
    try testing.expectEqual(.locking, w.lockState());
    try w.lock(); // asked once
    try settle(&w);
    try testing.expectEqual(1, countLogged(&f, f.lock_manager_id, 1));
    try testing.expectEqual(.locked, w.lockState());
    const a = (try w.openLockSurface()).?;
    const b = (try w.openLockSurface()).?;
    try testing.expectEqual(null, try w.openLockSurface()); // one an output
    try testing.expect(!a.configured); // not waited for
    try testing.expect(!a.canDraw()); // nothing committed before its configure
    try settle(&w);
    try testing.expect(a.canDraw());
    try testing.expectEqual(1920, a.reported_size.width); // its size told, a resize event
    try testing.expect(a.nextEvent().? == .resize);
    try testing.expect(a.lock_output != b.lock_output);
    try testing.expect(a.lock_output == f.output_id or a.lock_output == f.output2_id);
    try testing.expect(b.lock_output == f.output_id or b.lock_output == f.output2_id);
    try testing.expectEqual(1920, a.width);
    try testing.expectEqual(1080, a.height);
    // The ack went out while the last roundtrip read the configure, after
    // its sync: one more roundtrip, so the compositor has logged it.
    try settle(&w);
    var r = try f.logged(f.find(0, a.lock_surface, 1) orelse return error.TestExpectedAck, a.lock_surface, 1);
    try testing.expectEqual(80, try r.uint());
    try testing.expectEqual(null, f.find(0, a.surface, 6)); // nothing committed before a frame
    try testing.expect(!a.canPopup());
    // The keyboard on a lock surface: activated.
    var tries: usize = 0;
    while (w.keyboard == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try sendKeymap(&f, w.keyboard, 1, test_keymap, test_keymap.len);
    try sendKeyboardEnter(&f, w.keyboard, a.surface);
    try settle(&w);
    try testing.expect(a.activated);
    // The seat loses its keyboard: no longer active.
    try f.server.request(w.seat, 0, .{@as(u32, 1)}); // capabilities: pointer only
    try settle(&w);
    try testing.expect(!a.activated);
    while (a.nextEvent()) |_| {}
    try w.unlock();
    try testing.expectEqual(.none, w.lockState());
    try testing.expect(a.gone and b.gone);
    try testing.expect(a.nextEvent().? == .close);
    // The app can't close a lock surface itself.
    try a.request(.close);
    try testing.expectEqual(null, a.nextEvent());
    const surface_a = a.lock_surface;
    const wl_surface_a = a.surface;
    a.close();
    b.close();
    try settle(&w);
    const at = f.find(0, f.lock_id, 2) orelse return error.TestExpectedUnlock;
    const role_gone = f.find(0, surface_a, 0) orelse return error.TestExpectedDestroy;
    try testing.expect(role_gone > at); // destroyed after
    // The role object before its wl_surface (defunct_role_object).
    try testing.expect((f.find(0, wl_surface_a, 0) orelse return error.TestExpectedDestroy) > role_gone);
    try testing.expectEqual(null, f.find(0, f.lock_id, 0)); // never destroy once locked
    w.close();
    f.join();
}

test "#808: quitting right after unlocking syncs first, so the unlock reaches the compositor" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .session_lock = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    try w.lock();
    try settle(&w);
    try w.unlock();
    const at = f.log_len;
    w.close();
    f.join();
    const unlocked = f.find(0, f.lock_id, 2) orelse return error.TestExpectedUnlock;
    try testing.expect((f.find(@max(at, unlocked), 1, 0) orelse return error.TestExpectedSync) > unlocked);
}

test "#808: refused (finished at once): destroyed, not unlocked; asked again after, it locks" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .session_lock = true, .lock_refuse = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    try w.lock();
    const first = w.session_lock;
    try settle(&w);
    try settle(&w); // what finished made us send
    try testing.expectEqual(.none, w.lockState());
    try testing.expect(f.find(0, first, 0) != null); // destroy
    try testing.expectEqual(null, f.find(0, first, 2));
    try testing.expectEqual(null, try w.openLockSurface());
    // Withdrawn before the refusal was read: destroyed once, as finished
    // asks; never unlocked.
    try w.lock();
    const second = w.session_lock;
    try w.unlock();
    try testing.expectEqual(.none, w.lockState());
    try settle(&w);
    try settle(&w);
    try testing.expectEqual(1, countLogged(&f, second, 0));
    try testing.expectEqual(0, countLogged(&f, second, 2));
    f.lock_refuse = false;
    try w.lock();
    try settle(&w);
    try testing.expectEqual(.locked, w.lockState());
    w.close();
    f.join();
}

test "#808: withdrawn before locked: its locked answered with unlock_and_destroy, never destroy; finished once locked: unlock_and_destroy, surfaces end; an output gone ends its surface" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .session_lock = true, .output2 = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    try w.lock();
    const asked = w.session_lock;
    try w.unlock(); // before its locked was read: it may be on its way
    try testing.expectEqual(.none, w.lockState());
    try testing.expectEqual(null, try w.openLockSurface());
    try settle(&w);
    try settle(&w);
    try testing.expectEqual(null, f.find(0, asked, 0)); // invalid_destroy once locked was sent
    try testing.expect(f.find(0, asked, 2) != null);
    try testing.expectEqual(.none, w.lockState());
    try w.lock();
    try settle(&w);
    const a = (try w.openLockSurface()).?;
    const b = (try w.openLockSurface()).?;
    try settle(&w);
    // The output under one goes: that surface ends, the other stays.
    const gone_one = if (a.lock_output == f.output2_id) a else b;
    const kept = if (gone_one == a) b else a;
    try f.server.request(w.registry, 1, .{@as(u32, 22)}); // global_remove HDMI-1
    try settle(&w);
    try testing.expect(gone_one.gone and !kept.gone);
    try testing.expectEqual(null, try w.openLockSurface());
    const lock_obj = w.session_lock;
    try f.server.request(lock_obj, 1, .{}); // finished, while locked
    try settle(&w);
    try settle(&w);
    try testing.expect(f.find(0, lock_obj, 2) != null);
    try testing.expectEqual(.none, w.lockState());
    try testing.expect(kept.gone);
    a.close();
    b.close();
    w.close();
    f.join();
}

test "#808: withdrawn and the app gone before the answer: the locked that comes is still answered" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .session_lock = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    try w.lock();
    const asked = w.session_lock;
    try w.unlock();
    w.close();
    f.join();
    try testing.expect(f.find(0, asked, 2) != null);
}

test "#808: withdrawn, then asked again before the answer: the lock is kept" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .session_lock = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "main", null);
    try w.lock();
    try w.unlock();
    try w.lock();
    try testing.expectEqual(.locking, w.lockState());
    try settle(&w);
    try settle(&w);
    try testing.expectEqual(.locked, w.lockState());
    try testing.expectEqual(0, countLogged(&f, f.lock_id, 2));
    try testing.expectEqual(1, countLogged(&f, f.lock_manager_id, 1));
    w.close();
    f.join();
}

test "#925: connect: no toplevel, ever; a layer surface on the connection takes the keyboard and closes" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3, .layer_shell = 4, .layer_size = .{ 1280, 0 } };
    defer f.closePool();
    try f.init();
    var w = try Window.connect(testing.allocator, f.client, null);
    try testing.expect(w.retired);
    try testing.expectEqual(0, w.surface);
    try testing.expectEqual(null, w.nextEvent());
    try testing.expect(w.canLayer());
    const o = try w.openLayer(.{ .anchor = .{ .top = true, .left = true, .right = true }, .height = 30, .keyboard = .exclusive });
    try settle(&w);
    try testing.expectEqual(1280, o.width);
    try testing.expectEqual(30, o.height);
    // One wl_surface, the layer's; no xdg_surface nor toplevel asked.
    try testing.expectEqual(1, countLogged(&f, f.compositor, 0));
    try testing.expectEqual(0, countLogged(&f, f.wm_base, 2));
    try testing.expectEqual(0, f.toplevel);
    var tries: usize = 0;
    while (w.keyboard == 0 and tries < 50) : (tries += 1) _ = try w.wait(20);
    try sendKeymap(&f, w.keyboard, 1, test_keymap, test_keymap.len);
    try sendKeyboardEnter(&f, w.keyboard, o.surface);
    try settle(&w);
    try testing.expect(o.activated);
    try testing.expectEqual(null, w.nextEvent()); // nothing the first's
    while (o.nextEvent()) |_| {}
    try f.server.request(o.layer_surface, 1, .{}); // closed
    try settle(&w);
    try testing.expect(o.gone);
    try testing.expect(o.nextEvent().? == .close);
    o.close();
    w.close();
    f.join();
}

test "#925: connect: a lock and its surfaces with no toplevel; xdg_wm_base still needed" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .session_lock = true, .output2 = true };
    defer f.closePool();
    try f.init();
    var w = try Window.connect(testing.allocator, f.client, null);
    try w.lock();
    try settle(&w);
    try testing.expectEqual(.locked, w.lockState());
    const a = (try w.openLockSurface()).?;
    const b = (try w.openLockSurface()).?;
    try settle(&w);
    try testing.expect(a.canDraw() and b.canDraw());
    try testing.expectEqual(1920, a.width);
    try testing.expectEqual(2, countLogged(&f, f.compositor, 0));
    try testing.expectEqual(0, countLogged(&f, f.wm_base, 2));
    try w.unlock();
    a.close();
    b.close();
    try settle(&w);
    try testing.expect(f.find(0, f.lock_id, 2) != null); // unlocked
    w.close();
    f.join();

    testing.log_level = .err; // its warning is expected
    var g: Fake = .{ .server = undefined, .client = undefined, .with_wm_base = false };
    try g.init();
    var diag: Diagnostics = .{};
    try testing.expectError(error.MissingGlobal, Window.connect(testing.allocator, g.client, &diag));
    g.join();
    try testing.expectEqualStrings("xdg_wm_base", diag.missing_global orelse return error.TestNoName);
}

test "#925: Ui.run on connect: no toplevel nor decoration asked; the layer drawn; the compositor closing it ends run" {
    const Ui = @import("../../core/Ui.zig");
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .layer_shell = 4, .decoration = true, .activation = true };
    defer f.closePool();
    try f.init();
    var w = try Window.connect(testing.allocator, f.client, null);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fake: *Fake,
        ui: *Ui,
        main: u32 = 0,
        layer: u32 = 0,
        surface: u32 = 0,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            if (fr.window_id == .main) {
                app.main += 1;
                return;
            }
            try fr.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = fr.width, .h = fr.height }, .color = .hex(0x336699) } });
            const o = app.ui.platformWindow(Window, fr.window_id).?;
            if (app.layer == 0) try app.fake.server.request(o.layer_surface, 1, .{}); // closed
            app.layer = o.layer_surface;
            app.surface = o.surface;
        }
    };
    var app: App = .{ .fake = &f, .ui = &ui };
    _ = try ui.openWindow(.{ .layer = .{ .width = 200, .height = 30 } });
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqual(0, app.main);
    try testing.expect(app.layer != 0);
    try testing.expectEqual(0, w.others.items.len);
    w.close();
    f.join();
    try testing.expectEqual(0, f.toplevel);
    try testing.expectEqual(0, countLogged(&f, f.wm_base, 2)); // no xdg_surface
    try testing.expectEqual(0, countLogged(&f, f.decoration_manager, op.decoration_manager_get_toplevel_decoration));
    try testing.expectEqual(0, countLogged(&f, f.activation_id, op.activation_activate));
    try testing.expect(f.find(0, app.surface, op.surface_attach) != null); // drawn
    try testing.expect(f.find(0, app.layer, 7) != null); // destroyed
}

test "#925: connect: activate and raise send nothing, there is no surface to name" {
    var f: Fake = .{ .server = undefined, .client = undefined, .activation = true, .seat_caps = 1 };
    defer f.closePool();
    try f.init();
    var w = try Window.connect(testing.allocator, f.client, null);
    try w.activate("launcher-token");
    try w.raise();
    try settle(&w);
    w.close();
    f.join();
    try testing.expect(f.activation_id != 0);
    try testing.expectEqual(0, countLogged(&f, f.activation_id, op.activation_activate));
    try testing.expectEqual(0, countLogged(&f, f.activation_id, op.activation_get_token));
}

test "#925: connect and a layer on it out of memory: an error, nothing leaked" {
    var i: usize = 0;
    while (true) : (i += 1) {
        var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3, .layer_shell = 4, .decoration = true, .activation = true };
        defer f.closePool();
        try f.init();
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        // connect itself allocates nothing: it can't fail for memory.
        var w = try Window.connect(failing.allocator(), f.client, null);
        const done = if (w.openLayer(.{ .width = 200, .height = 30 })) |o| blk: {
            o.close();
            break :blk true;
        } else |err| blk: {
            try testing.expectEqual(error.OutOfMemory, err);
            break :blk false;
        };
        w.close();
        f.join();
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (done) break;
    }
    try testing.expect(i > 0);
}

/// How many requests to (object, opcode) the fake has seen.
fn countLogged(f: *Fake, object: u32, opcode: u16) usize {
    var n: usize = 0;
    var at: usize = 0;
    while (f.find(at, object, opcode)) |i| : (at = i + 1) n += 1;
    return n;
}

test "#810: without a window list, nothing is bound and nothing can be focused" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try testing.expect(!w.canListForeign());
    try w.watchForeign();
    try testing.expectEqual(.none, w.foreign.kind);
    try testing.expect(!try w.activateForeign(@fromBackingInt(@intCast(1))));
    w.close();
    f.join();
}

test "#810: ext's list: a window listed at its done, changed at the next, gone at closed (destroyed)" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .foreign_list = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try settle(&w);
    try testing.expect(w.canListForeign());
    try testing.expect(!w.canActivateForeign());
    try testing.expectEqual(0, f.foreign_list_id); // not bound until asked
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try watchedForeign(&w, &f.foreign_list_id);
    const h: u32 = 0xff000010;
    try f.server.request(list, 0, .{h}); // toplevel
    try f.server.request(h, 2, .{"Editor"}); // title
    try f.server.request(h, 3, .{"org.example.Edit"}); // app_id
    try f.server.request(h, 4, .{"abc"}); // identifier
    try testing.expectEqual(0, (try listed(&w, arena.allocator())).len); // no done yet
    const before = w.foreignChanges();
    try f.server.request(h, 1, .{}); // done
    var got = try listed(&w, arena.allocator());
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("Editor", got[0].title);
    try testing.expectEqualStrings("org.example.Edit", got[0].app_id);
    try testing.expect(w.foreignChanges() != before);
    try f.server.request(h, 2, .{"Editor — notes"});
    try testing.expectEqualStrings("Editor", (try listed(&w, arena.allocator()))[0].title);
    try f.server.request(h, 1, .{});
    got = try listed(&w, arena.allocator());
    try testing.expectEqualStrings("Editor — notes", got[0].title);
    try testing.expect(!try w.activateForeign(got[0].id)); // ext: no activation
    try f.server.request(h, 0, .{}); // closed
    try testing.expectEqual(0, (try listed(&w, arena.allocator())).len);
    // Each destroy is sent while its event is handled, after the sync: it may
    // land after any number of roundtrips.
    _ = try loggedSoon(&w, &f, h, 0);
    // finished: the list destroyed, a second watch binds nothing.
    try f.server.request(list, 1, .{});
    const destroyed = try loggedSoon(&w, &f, list, 1);
    try f.server.request(list, 1, .{}); // again: nothing more sent
    try settle(&w);
    try testing.expectEqual(null, f.find(destroyed + 1, list, 1));
    try w.watchForeign();
    try testing.expectEqual(list, w.foreign.id);
    w.close();
    f.join();
}

test "#810: wlr's manager preferred: state, two windows' events interleaved, activation with the seat" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .foreign_list = true, .foreign_manager = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    try settle(&w);
    try testing.expect(w.canActivateForeign());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const manager = try watchedForeign(&w, &f.foreign_manager_id);
    try testing.expectEqual(0, f.foreign_list_id); // ext's not bound too
    const a: u32 = 0xff000020;
    const b: u32 = 0xff000021;
    try f.server.request(manager, 0, .{a});
    try f.server.request(manager, 0, .{b});
    try f.server.request(a, 0, .{"A"});
    try f.server.request(b, 0, .{"B"});
    const st = [_]u32{ 2, 1, 99 };
    try f.server.request(a, 4, .{Connection.Array{ .bytes = std.mem.sliceAsBytes(&st) }}); // state
    try f.server.request(a, 5, .{}); // a's done only
    var got = try listed(&w, arena.allocator());
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("A", got[0].title);
    try testing.expectEqual(ForeignWindow.Flags{ .activated = true, .minimized = true }, got[0].state);
    try f.server.request(b, 5, .{});
    got = try listed(&w, arena.allocator());
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("B", got[1].title);
    try testing.expect(try w.activateForeign(got[1].id));
    try settle(&w);
    const i = f.find(0, b, 4) orelse return error.TestExpectedActivate;
    var rd = try f.logged(i, b, 4);
    try testing.expectEqual(f.seat, try rd.uint());
    // Closed: no longer focusable; finished: nothing sent (the
    // compositor destroys the manager).
    try f.server.request(b, 6, .{});
    try settle(&w);
    try testing.expect(!try w.activateForeign(got[1].id));
    const n = f.log_len;
    try f.server.request(manager, 1, .{});
    try settle(&w);
    try testing.expectEqual(null, f.find(n, manager, 0));
    try testing.expectEqual(null, f.find(n, manager, 1));
    w.close();
    f.join();
}

test "#810: hostile strings and arrays: cut on a character, not UTF-8 empty, a ragged state array's tail ignored; unknown handles ignored" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 1, .foreign_manager = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const manager = try watchedForeign(&w, &f.foreign_manager_id);
    const h: u32 = 0xff000030;
    try f.server.request(0xff0000ff, 5, .{}); // a done for no handle
    try f.server.request(manager, 0, .{@as(u32, 0)}); // not the compositor's ids
    try f.server.request(manager, 0, .{w.surface});
    try f.server.request(manager, 0, .{h});
    try f.server.request(manager, 0, .{h}); // twice
    var long: [ForeignWindow.max_title + 1]u8 = @splat('a');
    long[ForeignWindow.max_title - 1] = 0xc3; // é split by the cut
    long[ForeignWindow.max_title] = 0xa9;
    try f.server.request(h, 0, .{@as([]const u8, &long)});
    try f.server.request(h, 1, .{"bad\xff"});
    const ragged = [_]u8{ 3, 0, 0, 0, 2, 0 };
    try f.server.request(h, 4, .{Connection.Array{ .bytes = &ragged }});
    try f.server.request(h, 5, .{});
    const got = try listed(&w, arena.allocator());
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(1, w.foreign.entries.items.len);
    try testing.expectEqual(.wl_surface, w.link().objects.get(w.surface).?);
    try testing.expectEqual(ForeignWindow.max_title - 1, got[0].title.len);
    try testing.expectEqualStrings("", got[0].app_id);
    try testing.expectEqual(ForeignWindow.Flags{ .fullscreen = true }, got[0].state);
    w.close();
    f.join();
}

test "#810: past max_listed, and closed before its first done: never listed, destroyed" {
    var f: Fake = .{ .server = undefined, .client = undefined, .foreign_list = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try watchedForeign(&w, &f.foreign_list_id);
    const early: u32 = 0xff000040;
    try f.server.request(list, 0, .{early});
    try f.server.request(early, 0, .{}); // closed, never done
    for (0..ForeignWindow.max_listed + 1) |k| {
        const h: u32 = 0xff001000 + @as(u32, @intCast(k));
        try f.server.request(list, 0, .{h});
        try f.server.request(h, 1, .{});
        // Read as they come: a socket holds a few hundred small messages.
        if (k % 32 == 31) try settle(&w);
    }
    try testing.expectEqual(ForeignWindow.max_listed, (try listed(&w, arena.allocator())).len);
    try testing.expect(f.find(0, early, 0) != null);
    const dropped: u32 = 0xff001000 + ForeignWindow.max_listed;
    try testing.expect(f.find(0, dropped, 0) != null);
    // Its events afterwards change nothing.
    try f.server.request(dropped, 2, .{"late"});
    try f.server.request(dropped, 1, .{});
    try testing.expectEqual(ForeignWindow.max_listed, (try listed(&w, arena.allocator())).len);
    w.close();
    f.join();
}

test "#810: wlr's manager without a seat: windows listed, none focusable" {
    var f: Fake = .{ .server = undefined, .client = undefined, .foreign_manager = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(!w.canActivateForeign());
    const manager = try watchedForeign(&w, &f.foreign_manager_id);
    try f.server.request(manager, 0, .{@as(u32, 0xff000060)});
    try f.server.request(@as(u32, 0xff000060), 5, .{});
    const got = try listed(&w, arena.allocator());
    try testing.expectEqual(1, got.len);
    const n = f.log_len;
    try testing.expect(!try w.activateForeign(got[0].id));
    try settle(&w);
    try testing.expectEqual(null, f.find(n, 0xff000060, 4));
    w.close();
    f.join();
}

test "#810: another window of the app sees the first's list" {
    var f: Fake = .{ .server = undefined, .client = undefined, .foreign_list = true };
    defer f.closePool();
    try f.init();
    var w = try Window.open(testing.allocator, f.client, "t", null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const o = try w.openWindow("second", 30, 20);
    const list = try watchedForeign(o, &f.foreign_list_id);
    try f.server.request(list, 0, .{@as(u32, 0xff000050)});
    try f.server.request(@as(u32, 0xff000050), 1, .{});
    try settle(&w);
    try testing.expectEqual(1, (try o.foreignWindows(arena.allocator())).len);
    try testing.expect(o.canListForeign());
    o.close();
    w.close();
    f.join();
}

/// Waits until the fake compositor has handled every request sent.
fn settle(w: *Window) !void {
    var g: Globals = .{};
    try w.roundtrip(&g);
}

/// Shows popup `key`'s frame as the app would: drawn, presented.
fn showPopup(w: *Window, key: u64) !void {
    const pf = (try w.popupFrame(key)).?;
    @memset(pf.frame.pixels, 0xff336699);
    try w.presentPopup(key, pf.frame, null);
}

const Place = WindowFrame.Place;
const menu_ask: WindowFrame.Popup = .{ .key = 1, .anchor = .{ .x = 10, .y = 5, .w = 20, .h = 8 }, .width = 40, .height = 30, .gap = 2, .grab = true, .margin = 4 };

test "#392: a popup: an xdg_positioner with its size, anchor, gravity, offset and constraints, opened from the window, grabbed with the press's serial; placed where the compositor says" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3, .popup_shift = .{ 5, 0 } };
    defer f.closePool();
    var w = try popupWindow(&f);
    try testing.expect(w.canPopup());
    // A press: the serial a grab needs.
    try f.server.request(w.pointer, 0, .{ @as(u32, 1), w.surface, fx(10), fx(10) }); // enter
    try f.server.request(w.pointer, 3, .{ @as(u32, 77), @as(u32, 6), @as(u32, 0x110), @as(u32, 1) }); // left down
    try waitFor(&w, .pointer_button);
    const from = f.log_len;
    try w.syncPopups(&.{menu_ask});
    const place = try waitPlaced(&w, 1);
    try testing.expectEqual(Place{ .key = 1, .box = .{ .x = 15, .y = 15, .w = 40, .h = 30 } }, place);
    const p = f.positioner;
    try testing.expectEqual([2]i32{ 40, 30 }, p.size);
    try testing.expectEqual([4]i32{ 10, 5, 20, 8 }, p.rect);
    try testing.expectEqual(6, p.anchor); // bottom_left
    try testing.expectEqual(8, p.gravity); // bottom_right: down and right of it
    try testing.expectEqual(1 | 8 | 16 | 32, p.constraint); // slide_x, flip_y, resize_x, resize_y
    try testing.expectEqual([2]i32{ 0, 2 }, p.offset);
    try testing.expect(p.reactive);
    const o = f.others[0];
    try testing.expectEqual(f.xdg_surface, o.over); // opened from the window
    var r = try f.logged(f.find(from, o.popup, op.popup_grab).?, o.popup, op.popup_grab);
    try testing.expectEqual(f.seat, try r.uint());
    try testing.expectEqual(77, try r.uint());
    _ = f.find(from, p.id, op.positioner_destroy).?;
    try testing.expectEqual(1, w.popup_changes); // its configure: the app builds again

    // Its frame: the box and the margin around it, at the surface's place.
    const pf = (try w.popupFrame(1)).?;
    try testing.expectEqual(48, pf.frame.width);
    try testing.expectEqual(38, pf.frame.height);
    try testing.expectEqual(11, pf.x);
    try testing.expectEqual(11, pf.y);
    try showPopup(&w, 1);
    try settle(&w);
    const geometry = f.find(from, o.xdg_surface, op.xdg_surface_set_window_geometry).?;
    r = try f.logged(geometry, o.xdg_surface, op.xdg_surface_set_window_geometry);
    try testing.expectEqual([4]i32{ 4, 4, 40, 30 }, [4]i32{ try r.int(), try r.int(), try r.int(), try r.int() });
    try testing.expect(f.find(geometry, o.surface, op.surface_attach).? < f.find(geometry, o.surface, op.surface_commit).?);
    try testing.expectEqual(null, f.find(from, o.surface, op.surface_frame)); // paced by the window's frames
    w.close();
    f.join();
    // Its objects went before the window's.
    try testing.expect(f.find(from, o.popup, op.popup_destroy).? < f.find(from, f.toplevel, op.toplevel_destroy).?);
}

test "#440: a popup aligned with its anchor's end: anchored at its bottom right, growing left" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    const tip: WindowFrame.Popup = .{ .key = 2, .anchor = .{ .x = 50, .y = 0, .w = 10, .h = 10 }, .width = 30, .height = 10, .end = true };
    try w.syncPopups(&.{tip});
    const place = try waitPlaced(&w, 2);
    try testing.expectEqual(8, f.positioner.anchor); // bottom_right
    try testing.expectEqual(6, f.positioner.gravity); // bottom_left: down and left of it
    try testing.expectEqual(60, place.box.?.x + place.box.?.w);
    w.close();
    f.join();
}

test "#392: popup_done: the place says done; a grabbing popup still asked isn't made again, a tooltip is; one not asked is destroyed" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    const tip: WindowFrame.Popup = .{ .key = 2, .anchor = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .width = 30, .height = 10 };
    try w.syncPopups(&.{ menu_ask, tip });
    _ = try waitPlaced(&w, 1);
    _ = try waitPlaced(&w, 2);
    try testing.expectEqual(null, f.find(0, f.others[1].popup, op.popup_grab)); // a tooltip takes no grab
    const changes = w.popup_changes;
    try f.server.request(f.others[0].popup, 1, .{}); // popup_done
    try f.server.request(f.others[1].popup, 1, .{});
    var tries: usize = 0;
    while (!(try waitPlaced(&w, 1)).done and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect((try waitPlaced(&w, 1)).done);
    tries = 0;
    while (!(try waitPlaced(&w, 2)).done and tries < 50) : (tries += 1) _ = try w.wait(20);
    try testing.expect(w.popup_changes != changes);
    const from = f.log_len;
    try w.syncPopups(&.{ menu_ask, tip });
    try settle(&w);
    try testing.expectEqual(null, f.find(from, f.others[0].popup, op.popup_destroy)); // the menu's widget closes it
    _ = f.find(from, f.others[1].popup, op.popup_destroy).?; // the tooltip's shows again
    try testing.expectEqual(3, f.others_len);
    try w.syncPopups(&.{});
    try settle(&w);
    _ = f.find(from, f.others[0].popup, op.popup_destroy).?;
    _ = f.find(from, f.others[2].popup, op.popup_destroy).?;
    const places = try w.popupPlaces(testing.allocator);
    defer testing.allocator.free(places);
    try testing.expectEqual(0, places.len);
    try testing.expectEqual(0, w.others.items.len);
    w.close();
    f.join();
}

test "#392: a submenu: a popup opened from a popup once that one shows, its anchor relative to it; closed first" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    // The submenu's anchor: a row of the menu, in the window's pixels.
    const sub: WindowFrame.Popup = .{ .key = 9, .parent = 1, .side = .right, .anchor = .{ .x = 14, .y = 20, .w = 32, .h = 6 }, .width = 25, .height = 20, .gap = 1, .grab = true, .margin = 4 };
    try w.syncPopups(&.{ menu_ask, sub });
    const menu = try waitPlaced(&w, 1);
    try testing.expectEqual(WindowFrame.Rect{ .x = 10, .y = 15, .w = 40, .h = 30 }, menu.box.?);
    try testing.expectEqual(1, f.others_len); // the menu alone: it isn't shown yet
    try w.syncPopups(&.{ menu_ask, sub });
    try settle(&w);
    try testing.expectEqual(1, f.others_len); // configured, not shown: still alone
    try showPopup(&w, 1);
    try w.syncPopups(&.{ menu_ask, sub });
    const placed = try waitPlaced(&w, 9);
    try testing.expectEqual(2, f.others_len);
    const s = f.others[1];
    try testing.expectEqual(f.others[0].xdg_surface, s.over);
    const p = f.positioner;
    try testing.expectEqual([4]i32{ 4, 5, 32, 6 }, p.rect); // in the menu's box
    try testing.expectEqual(7, p.anchor); // top_right
    try testing.expectEqual(8, p.gravity); // bottom_right
    try testing.expectEqual(2 | 4 | 16 | 32, p.constraint); // slide_y, flip_x, resize_x, resize_y
    try testing.expectEqual([2]i32{ 1, 0 }, p.offset);
    // Its box in the window: the menu's place plus its own.
    try testing.expectEqual(WindowFrame.Rect{ .x = 10 + 37, .y = 15 + 5, .w = 25, .h = 20 }, placed.box.?);
    // The menu closes: the submenu goes first.
    const from = f.log_len;
    try w.syncPopups(&.{});
    try settle(&w);
    try testing.expect(f.find(from, s.popup, op.popup_destroy).? < f.find(from, f.others[0].popup, op.popup_destroy).?);
    try testing.expectEqual(0, w.others.items.len);
    w.close();
    f.join();
}

test "#921 review: a popup whose anchor lies outside the popup it names opens from the window, where it was asked, without a grab" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    try f.server.request(w.pointer, 0, .{ @as(u32, 1), w.surface, fx(10), fx(10) }); // enter
    try f.server.request(w.pointer, 3, .{ @as(u32, 77), @as(u32, 6), @as(u32, 0x110), @as(u32, 1) }); // left down
    try waitFor(&w, .pointer_button);
    // The menu at (10, 15, 40, 30); the other names it but is anchored far
    // to its right: xdg-shell says an anchor mustn't leave its parent.
    const odd: WindowFrame.Popup = .{ .key = 9, .parent = 1, .anchor = .{ .x = 200, .y = 5, .w = 20, .h = 8 }, .width = 25, .height = 20, .gap = 1, .grab = true, .margin = 4 };
    try w.syncPopups(&.{ menu_ask, odd });
    _ = try waitPlaced(&w, 1);
    try showPopup(&w, 1);
    const from = f.log_len;
    try w.syncPopups(&.{ menu_ask, odd });
    _ = try waitPlaced(&w, 9);
    try testing.expectEqual(2, f.others_len);
    try testing.expectEqual(f.others[0].over, f.others[1].over); // the window's, as the menu
    try testing.expectEqual([4]i32{ 200, 5, 20, 8 }, f.positioner.rect); // where it was asked
    try testing.expectEqual(null, f.find(from, f.others[1].popup, op.popup_grab));
    w.close();
    f.join();
}

test "#921 review: a submenu whose anchor moves out of its menu is opened again from the window" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    var sub: WindowFrame.Popup = .{ .key = 9, .parent = 1, .side = .right, .anchor = .{ .x = 14, .y = 20, .w = 32, .h = 6 }, .width = 25, .height = 20, .gap = 1, .margin = 4 };
    try w.syncPopups(&.{ menu_ask, sub });
    _ = try waitPlaced(&w, 1);
    try showPopup(&w, 1);
    try w.syncPopups(&.{ menu_ask, sub });
    _ = try waitPlaced(&w, 9);
    try testing.expectEqual(f.others[0].xdg_surface, f.others[1].over);
    const first_sub = f.others[1].popup;
    const from = f.log_len;
    sub.anchor.x = 300;
    try w.syncPopups(&.{ menu_ask, sub });
    try settle(&w);
    try testing.expect(f.find(from, first_sub, op.popup_destroy) != null);
    try testing.expectEqual(null, f.find(from, first_sub, op.popup_reposition));
    try testing.expectEqual([4]i32{ 300, 20, 32, 6 }, f.positioner.rect);
    w.close();
    f.join();
}

test "#921: a grabbing popup asked to open from anything but the end of the grab chain opens without the grab" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    try f.server.request(w.pointer, 0, .{ @as(u32, 1), w.surface, fx(10), fx(10) }); // enter
    try f.server.request(w.pointer, 3, .{ @as(u32, 77), @as(u32, 6), @as(u32, 0x110), @as(u32, 1) }); // left down
    try waitFor(&w, .pointer_button);
    const from = f.log_len;
    var beside = menu_ask;
    beside.key = 2;
    try w.syncPopups(&.{ menu_ask, beside });
    _ = try waitPlaced(&w, 2);
    try testing.expectEqual(2, f.others_len);
    try testing.expect(f.find(from, f.others[0].popup, op.popup_grab) != null);
    try testing.expectEqual(null, f.find(from, f.others[1].popup, op.popup_grab));
    w.close();
    f.join();
}

test "#921 review: a grab asked for but never sent (no press yet) isn't in the grab chain: a later root popup still grabs" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    // Opened from code before any input: no serial, so no grab.
    const from = f.log_len;
    try w.syncPopups(&.{menu_ask});
    _ = try waitPlaced(&w, 1);
    try testing.expectEqual(null, f.find(from, f.others[0].popup, op.popup_grab));
    // A press, then another root popup asking to grab: nothing holds a
    // grab, so it grabs.
    try f.server.request(w.pointer, 0, .{ @as(u32, 1), w.surface, fx(10), fx(10) }); // enter
    try f.server.request(w.pointer, 3, .{ @as(u32, 77), @as(u32, 6), @as(u32, 0x110), @as(u32, 1) }); // left down
    try waitFor(&w, .pointer_button);
    const later = f.log_len;
    var beside = menu_ask;
    beside.key = 2;
    try w.syncPopups(&.{ menu_ask, beside });
    _ = try waitPlaced(&w, 2);
    try testing.expectEqual(2, f.others_len);
    try testing.expect(f.find(later, f.others[1].popup, op.popup_grab) != null);
    w.close();
    f.join();
}

test "#392: input on a popup goes to its window, at the popup's place there; crossing between them is a motion, not a leave" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    try sendKeymap(&f, w.keyboard, 1, test_keymap, test_keymap.len);
    try f.server.request(w.keyboard, 5, .{ @as(i32, 0), @as(i32, 600) }); // no repeat
    try sendKeyboardEnter(&f, w.keyboard, w.surface);
    try f.server.request(w.pointer, 0, .{ @as(u32, 1), w.surface, fx(12), fx(10) }); // enter
    try f.server.request(w.pointer, 5, .{});
    try expectEvents(&w, &.{ .keyboard_enter, .{ .pointer_enter = .{ .x = 12, .y = 10 } } });
    try w.syncPopups(&.{menu_ask});
    _ = try waitPlaced(&w, 1);
    try showPopup(&w, 1);
    const popup_surface = f.others[0].surface;
    // The pointer goes from the window onto the popup (its surface at 6, 11).
    try f.server.request(w.pointer, 1, .{ @as(u32, 2), w.surface }); // leave
    try f.server.request(w.pointer, 0, .{ @as(u32, 3), popup_surface, fx(3), fx(4) }); // enter
    try f.server.request(w.pointer, 5, .{});
    try f.server.request(w.pointer, 3, .{ @as(u32, 4), @as(u32, 9), @as(u32, 0x110), @as(u32, 1) }); // left down
    // The grab takes the keyboard focus to the popup.
    try f.server.request(w.keyboard, 2, .{ @as(u32, 5), w.surface }); // leave
    try sendKeyboardEnter(&f, w.keyboard, popup_surface);
    try f.server.request(w.keyboard, 3, .{ @as(u32, 6), @as(u32, 100), @as(u32, 30), @as(u32, 1) }); // a down
    try expectEvents(&w, &.{
        .{ .pointer_motion = .{ .x = 9, .y = 15 } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 9, .y = 15, .time = 9 } },
        .{ .key = .{ .sym = .a, .code = 30, .pressed = true } },
        .{ .text = .init("a") },
    });
    // Out of the app: a leave, as ever.
    try f.server.request(w.pointer, 1, .{ @as(u32, 7), popup_surface });
    try f.server.request(w.pointer, 5, .{});
    try expectEvents(&w, &.{.pointer_leave});
    w.close();
    f.join();
}

test "#392: a popup whose anchor or size changed is repositioned, not made again; the compositor's answer moves it" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    try w.syncPopups(&.{menu_ask});
    _ = try waitPlaced(&w, 1);
    try showPopup(&w, 1);
    try settle(&w);
    const from = f.log_len;
    try w.syncPopups(&.{menu_ask}); // the same: nothing sent
    try settle(&w);
    try testing.expectEqual(from + 1, f.log_len); // the sync alone
    var taller = menu_ask;
    taller.height = 50;
    try w.syncPopups(&.{taller});
    try settle(&w);
    const at = f.find(from, f.others[0].popup, op.popup_reposition).?;
    var r = try f.logged(at, f.others[0].popup, op.popup_reposition);
    try testing.expectEqual(f.positioner.id, try r.uint());
    try testing.expectEqual(1, try r.uint()); // its token
    try testing.expectEqual(1, f.others_len);
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        const p = try waitPlaced(&w, 1);
        if (p.box.?.h == 50) break;
        _ = try w.wait(20);
    }
    const pf = (try w.popupFrame(1)).?;
    try testing.expectEqual(58, pf.frame.height);
    w.close();
    f.join();
}

test "#392: at a fractional scale the positioner gets logical pixels; the place comes back in the window's pixels" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3, .fractional_scale = 180 };
    defer f.closePool();
    var w = try popupWindow(&f);
    var ask = menu_ask;
    ask.anchor = .{ .x = 15, .y = 30, .w = 30, .h = 12 };
    ask.width = 60;
    ask.height = 45;
    ask.gap = 3;
    ask.margin = 6;
    try w.syncPopups(&.{ask});
    const place = try waitPlaced(&w, 1);
    try testing.expectEqual([4]i32{ 10, 20, 20, 8 }, f.positioner.rect);
    try testing.expectEqual([2]i32{ 40, 30 }, f.positioner.size);
    try testing.expectEqual([2]i32{ 0, 2 }, f.positioner.offset);
    try testing.expectEqual(WindowFrame.Rect{ .x = 15, .y = 45, .w = 60, .h = 45 }, place.box.?);
    const pf = (try w.popupFrame(1)).?;
    try testing.expectEqual(72, pf.frame.width); // (40 + 2 × 4) × 1.5
    try testing.expectEqual(9, pf.x); // (10 - 4) × 1.5
    try testing.expectEqual(39, pf.y); // (30 - 4) × 1.5
    w.close();
    f.join();
}

test "#548: the first window's close with a second window's popup open: the popup goes first, nothing freed is visited" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    var w = try popupWindow(&f);
    const o = try w.openWindow("second", 30, 20);
    try o.syncPopups(&.{menu_ask});
    try settle(&w); // the fake has the popup
    try testing.expectEqual(2, w.others.items.len); // the second window, then its popup
    const popup = f.others[1].popup;
    w.close();
    f.join();
    o.close();
    try testing.expect(f.find(0, popup, op.popup_destroy).? < f.find(0, f.others[0].toplevel, op.toplevel_destroy).?);
}

test "#392: without xdg_wm_base v3 (reposition) or a seat there are no popups of the compositor's" {
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3, .wm_base_version = 2 };
    defer f.closePool();
    var w = try popupWindow(&f);
    try testing.expect(!w.canPopup());
    w.close();
    f.join();
    var g: Fake = .{ .server = undefined, .client = undefined };
    defer g.closePool();
    try g.init();
    var v = try Window.open(testing.allocator, g.client, "main", null);
    try testing.expect(!v.canPopup());
    v.close();
    g.join();
}

test "#392: no memory for a popup leaves none half made; the next sync makes it" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3 };
    defer f.closePool();
    try f.init();
    var w = try Window.open(failing.allocator(), f.client, "main", null);
    // Each allocation in turn fails, until none does.
    var n: usize = 0;
    while (true) : (n += 1) {
        failing.fail_index = failing.alloc_index + n;
        w.syncPopups(&.{menu_ask}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(0, w.others.items.len);
            continue;
        };
        break;
    }
    try testing.expect(n > 0);
    failing.fail_index = std.math.maxInt(usize);
    _ = try waitPlaced(&w, 1);
    w.close();
    f.join();
}

test "#392: Ui.run: a menu on a popup surface of its own, drawn there with its shadow; closed when the compositor closes it" {
    const Ui = @import("../../core/Ui.zig");
    const widgets = @import("../../widgets/widgets.zig");
    var f: Fake = .{ .server = undefined, .client = undefined, .seat_caps = 3, .answer_frames = true };
    defer f.closePool();
    var w = try popupWindow(&f);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.reduced_motion = true; // no fade: drawn whole at once
    const App = struct {
        fake: *Fake,
        window: *Window,
        open: bool = true,
        shown: bool = false,
        closed: bool = false,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            try fr.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = fr.width, .h = fr.height }, .color = .hex(0x336699) } });
            try testing.expect(fr.popup_native);
            if (try widgets.beginPopup(fr, @src(), &app.open, .{ .x = 10, .y = 5, .w = 20, .h = 8 }, 40, 30, .{})) |pop| try pop.end();
            // Placed: this frame shows it; then the user clicks another app.
            for (fr.popup_places) |p| if (p.box != null and !app.shown) {
                app.shown = true;
                try app.fake.server.request(app.fake.others[0].popup, 1, .{}); // popup_done
            };
            // It closed: the window goes too.
            if (app.shown and !app.open and !app.closed) {
                app.closed = true;
                try app.fake.server.request(app.window.toplevel, 1, .{});
            }
        }
    };
    var app: App = .{ .fake = &f, .window = &w };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.closed);
    try testing.expectEqual(0, w.others.items.len);
    w.close();
    f.join();
    const o = f.others[0];
    const attach = f.find(0, o.surface, op.surface_attach).?;
    try testing.expect(attach < f.find(0, o.popup, op.popup_destroy).?);
    // Its pixels: the menu's surface in the middle, the margin around it
    // clear but for the shadow fading out.
    const rc = linux.mmap(null, f.pool_size, .{ .READ = true }, .{ .TYPE = .SHARED }, f.pool_fd, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(rc));
    const mem: [*]const u8 = @ptrFromInt(rc);
    defer _ = linux.munmap(mem, f.pool_size);
    const px: [*]align(1) const u32 = @ptrCast(mem);
    const margin = 25; // 1.5 × the 16 px blur, and a pixel
    const width = 40 + 2 * margin;
    try testing.expectEqual(@as(usize, width * (30 + 2 * margin) * 4 * 2), f.pool_size);
    try testing.expectEqual(0xff, px[(margin + 15) * width + margin + 20] >> 24);
    try testing.expect(px[0] >> 24 < 0x10);
}
