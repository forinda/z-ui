// SPDX-License-Identifier: MIT

//! The UI core: each frame the app describes its whole UI again into a
//! fresh draw list (immediate mode), and everything that frame allocates
//! lives in one arena that is reset, not freed, when the next frame
//! begins. After the first few frames, building a UI allocates nothing
//! from the system.
//!
//! The loop (`run`): wait for events; when one arrived (input, resize,
//! scale) or the app asked for another frame, build the frame (its
//! `events` say what happened), render it, present it. Otherwise sleep,
//! so an idle app uses no CPU.
//!
//! An app may have several windows (`openWindow`): one `Ui`, one loop,
//! one set of fonts, caches and theme; each window its own frames, draw
//! list, damage, input routing, widget state, semantic tree and title
//! (`PerWindow`, swapped into `Ui`'s fields while its frame is built).
//!
//! Design: https://zui.forinda.org/design (UI model: hybrid, per-frame arena).

const std = @import("std");
const builtin = @import("builtin");
const DrawList = @import("../render/DrawList.zig");
const subtree = @import("../render/transform.zig");
const Transform2D = @import("../render/path.zig").Transform;
const vpath = @import("../render/path.zig");
const platform_frame = @import("../platform/frame.zig");
/// zui's title bar and resize borders (`title_bar`): a widget the
/// frame loop draws itself.
const window_widgets = @import("../widgets/window.zig");
const Bitmap = @import("../render/Bitmap.zig");
const Rasterizer = @import("../render/Rasterizer.zig");
const Color = @import("../render/color.zig").Color;
const software = @import("../render/software.zig");
const Damage = @import("../render/damage.zig");
const GlyphCache = @import("../font/GlyphCache.zig");
const ImageCache = @import("../render/ImageCache.zig");
const TextContrast = @import("../render/TextContrast.zig");
const text_run = @import("../text/run.zig");
const icons = @import("../icons/icons.zig");
const fuzzy = @import("../text/fuzzy.zig");
const bidi = @import("../text/bidi.zig");
const Face = @import("../text/measure.zig").Face;
const event = @import("../platform/event.zig");
const touch = @import("touch.zig");
const time = @import("../time/time.zig");
const locales = @import("locale.zig");
const Event = event.Event;
const DebugServer = @import("../debug/Server.zig");
const Values = @import("../debug/Values.zig");
const Methods = @import("../debug/Methods.zig");
const DebugEvents = @import("../debug/events.zig");
/// The AT-SPI bridge on Linux; Windows' windows have their own UI
/// Automation provider (#331, `win32/uia_provider.zig`); macOS none yet
/// (#332). Linux's isn't compiled elsewhere.
const Bridge = if (builtin.os.tag == .linux) @import("../platform/atspi/Bridge.zig") else struct {
    pub const retry_ms = 10;
};
/// timedate1 on the system bus, on Linux (platform/dbus/Timedate.zig).
/// Elsewhere a stand-in: the zone isn't followed there (#584, #585).
const Timedate = if (builtin.os.tag == .linux) @import("../platform/dbus/Timedate.zig") else struct {
    pub fn deinit(_: *@This()) void {}
};
/// The desktop portals' connection on Linux (platform/portal/Desktop.zig);
/// on Windows its file dialogs and opens (platform/win32/Desktop.zig,
/// #1058). Elsewhere a stand-in: no portals there.
const Desktop = if (builtin.os.tag == .linux) @import("../platform/portal/Desktop.zig") else if (builtin.os.tag == .windows) @import("../platform/win32/Desktop.zig") else struct {
    opened: std.ArrayList(Opened) = .empty,
    actions: std.ArrayList(NotificationAction) = .empty,
    activations: std.ArrayList(Activation) = .empty,
    chosen: std.ArrayList(Chosen) = .empty,
    picked: std.ArrayList(PickedColor) = .empty,
    pick_color_news: bool = false,
    prepared: std.ArrayList(PrintSetup) = .empty,
    printed: std.ArrayList(Printed) = .empty,
    shortcuts: struct { activated: std.ArrayList(void) = .empty } = .{},
    tray: struct {
        events: std.ArrayList(TrayEvent) = .empty,
        pub fn clearEvents(_: *@This()) void {}
        pub fn shown(_: *const @This()) bool {
            return false;
        }
    } = .{},
    keyring: struct {
        answers: std.ArrayList(secrets.Answer) = .empty,
        pub fn takeAnswers(_: *@This(), _: std.mem.Allocator) error{OutOfMemory}![]const secrets.Answer {
            return &.{};
        }
        pub fn wipeHanded(_: *@This()) void {}
    } = .{},
    pub fn deinit(_: *@This()) void {}
    pub fn notify(_: *@This(), _: Notification) notification.Error!void {
        return error.NoPortal;
    }
    pub fn withdraw(_: *@This(), _: []const u8) notification.Error!void {
        return error.NoPortal;
    }
    pub fn openUri(_: *@This(), _: []const u8) open_uri.Error!u32 {
        return error.NoPortal;
    }
    pub const openFile = openUri;
    pub const openDirectory = openUri;
    pub fn clearActivations(_: *@This()) void {}
    pub fn chooseFile(_: *@This(), _: file_chooser.Mode, _: file_chooser.Options) file_chooser.Error!u32 {
        return error.NoPortal;
    }
    pub fn clearChosen(_: *@This()) void {}
    pub fn storeSecret(_: *@This(), _: secrets.Key, _: []const u8, _: []const u8) secrets.StartError!u32 {
        return error.NoKeyring;
    }
    pub fn lookUpSecret(_: *@This(), _: secrets.Key) secrets.StartError!u32 {
        return error.NoKeyring;
    }
    pub fn deleteSecret(_: *@This(), _: secrets.Key) secrets.StartError!u32 {
        return error.NoKeyring;
    }
    pub fn pickColor(_: *@This()) error{ OutOfMemory, NoPortal }!u32 {
        return error.NoPortal;
    }
    pub fn canPickColor(_: *@This()) error{OutOfMemory}!bool {
        return false;
    }
    pub fn clearPicked(_: *@This()) void {}
    pub fn preparePrint(_: *@This(), _: PrintOptions) print_portal.Error!u32 {
        return error.NoPortal;
    }
    pub fn printPdf(_: *@This(), _: []const u8, _: ?u32, _: bool, _: []const u8) print_portal.Error!u32 {
        return error.NoPortal;
    }
    pub fn clearPrints(_: *@This()) void {}
};
/// Secrets in the desktop's keyring (`Frame.storeSecret`, `Frame.secrets`).
const secrets = @import("../platform/portal/secrets.zig");
const launch = @import("../platform/launch.zig");
/// A launch token for another process (`Frame.launchToken`, #1040).
pub const LaunchToken = launch.Answer;
/// What the desktop says about how apps should look and behave
/// (`Ui.system`, `Frame.system`).
pub const System = @import("../platform/portal/settings.zig").System;
const open_uri = @import("../platform/portal/open_uri.zig");
/// How an open went (`Frame.opened`).
pub const Opened = open_uri.Opened;
const file_chooser = @import("../platform/portal/file_chooser.zig");
/// What a file dialog shows (`Frame.chooseFile`): title, filters, folder.
pub const FileChooser = file_chooser.Options;
/// Which file dialog (`Frame.chooseFile`): open, save or a folder.
pub const FileChooserMode = file_chooser.Mode;
/// What a file dialog chose (`Frame.chosen`).
pub const Chosen = file_chooser.Chosen;
/// A color picked from the screen (`Frame.picked_colors`).
pub const PickedColor = @import("../platform/portal/screenshot.zig").Picked;
const print_portal = @import("../platform/portal/print.zig");
const pdf_writer = @import("../render/pdf_writer.zig");
/// What the print dialog shows (`Frame.print`).
pub const PrintOptions = print_portal.Options;
/// What the user chose in the print dialog (`Frame.print_setups`): the
/// token, settings and page setup `Frame.printPages` prints with.
pub const PrintSetup = print_portal.Prepared;
/// How pages sent to print went (`Frame.printed`).
pub const Printed = print_portal.Printed;
/// What printing pages fails with (`Frame.printPages`).
pub const PrintError = print_portal.Error || pdf_writer.Error;
/// What saving pages as a PDF file fails with (`Frame.savePdf`).
pub const SavePdfError = pdf_writer.SaveError || error{ NoIo, InvalidOptions };
/// What a frame keeps the session from doing (`Frame.keepAwake`).
pub const Inhibit = @import("../platform/portal/inhibit.zig").Inhibit;
const notification = @import("../platform/portal/notification.zig");
/// A notification outside the window (`Frame.notify`).
pub const Notification = notification.Notification;
/// An action the user picked on a notification
/// (`Frame.notification_actions`).
pub const NotificationAction = notification.Action;
const application = @import("../platform/portal/application.zig");
/// A call from another launch of the app (`Frame.activations`).
pub const Activation = application.Activation;
/// What `singleInstance` found.
pub const Instance = application.Instance;
const tray_ = @import("tray.zig");
const action_ = @import("action.zig");
/// The tray icon a frame shows (`Frame.tray`).
pub const Tray = tray_.Tray;
/// What the user did with the tray icon (`Frame.tray_events`).
pub const TrayEvent = tray_.Event;
const Waker = @import("wake.zig");
const reactive = @import("state.zig");
pub const Assets = @import("Assets.zig");
const Net = @import("../net/Net.zig");
/// A request answered (`Frame.fetched`): its id and the response, or
/// why none came.
pub const Fetched = Net.Fetched;
/// A streamed body's next bytes (`Frame.chunks`, `FetchRequest.stream`).
pub const Chunk = Net.Chunk;
/// What happened to a listen (`Frame.listen`, `Frame.server_events`).
pub const ServerEvent = Net.ServerEvent;
/// What `Frame.listen` asks.
pub const Listen = Net.Listen;
/// What happened to a WebSocket (`Frame.socket`, `Frame.socket_events`).
pub const SocketEvent = Net.sockets.Event;
/// What `Frame.socket` opens.
pub const SocketOptions = Net.sockets.Options;
/// What `Frame.fetch` asks.
pub const FetchRequest = Net.Request;
/// A download answered (`Frame.downloaded`): its id and where the file
/// went, or why it didn't.
pub const Downloaded = Net.Downloaded;
/// What `Frame.download` asks besides its URL and path.
pub const DownloadOptions = Net.Download;
const SignIn = @import("../net/SignIn.zig");
/// What `Frame.signIn` asks.
pub const SignInOptions = SignIn.Options;
/// A sign-in that ended (`Frame.signed_in`).
pub const SignedIn = SignIn.SignedIn;
/// A sign-in in flight (`Frame.signing_in`).
pub const SignInPending = SignIn.Pending;
/// The app's timers, watched fds and posts (`Ui.sources`).
pub const Sources = @import("Sources.zig");
const stats_ = @import("stats.zig");
/// Theme tokens (core/theme.zig): `Ui.theme`, `Frame.theme`.
pub const Theme = @import("theme.zig").Theme;
const theme_ = @import("theme.zig");
const zui_styles = @import("styles.zig");
/// Overrides for some of a theme's tokens (`Frame.pushStyle`, widgets'
/// `Options.style`).
pub const Style = @import("theme.zig").Style;
const Id = @import("id.zig").Id;
const keys = @import("../platform/key.zig");
const Store = @import("store.zig").Store;
const diagnostic = @import("diagnostic.zig");
const counts_ = @import("counts.zig");
const profile_ = @import("profile.zig");
const inspect_ = @import("inspect.zig");
const dev_state = @import("dev_state.zig");
const scroll_ = @import("scroll.zig");
const animation = @import("animate.zig");
const routing = @import("input.zig");
/// Focus groups: one Tab stop, arrows inside (`Frame.beginFocusGroup`).
pub const focus_group = @import("focus_group.zig");
const drag = @import("drag.zig");
const log = std.log.scoped(.core);
const Semantics = @import("semantics.zig");
const Cursor = @import("../platform/cursor.zig").Cursor;
const formats = @import("../platform/formats.zig");
const png_file = @import("../render/png.zig");
const media_png = @import("../media/png.zig");
const media_jpeg = @import("../media/jpeg.zig");
const media_load = @import("../media/load.zig");

const Ui = @This();

gpa: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
/// Rasterized glyphs; add fonts here and use the ids in glyph commands.
glyphs: GlyphCache,
/// Images drawn shrunk past 2×, averaged once and kept (`ImageCache`):
/// at most `image_budget` bytes, entries for images a frame shown
/// doesn't draw dropped.
images: ImageCache,
/// Shaped text runs kept across frames (`Frame.textRun`).
runs: text_run.Cache,
/// Vector icons' outlines kept across frames (`Frame.iconPath`).
icon_paths: icons.Cache,
/// Fuzzy rankings kept across frames (`Frame.rank`): a palette's or a
/// combobox's, made again only when its query or items change.
ranks: fuzzy.Ranks,
/// The `State`s and `Derived`s the window's last frame read (#834): a
/// change to one builds that window again (`markReaders`). A window's
/// own (`PerWindow`).
reads: reactive.Reads,
/// Bumped by every `State.set` (#834), from any thread: the loop looks
/// at the windows' reads only when it moved since `epoch_seen`.
state_epoch: std.atomic.Value(u64) = .init(0),
epoch_seen: u64 = 0,
/// Things the loop polls each turn (#835: `Resource`s, `Persisted`s):
/// `addPoller`, `removePoller`.
pollers: std.ArrayList(Poller) = .empty,
/// The last sweep's mark (`sweepPollers`), and the frames begun then.
sweep_mark: u32 = 0,
swept_frames: u64 = 0,
/// The windows open then (the main one counted unless gone).
swept_windows: usize = 1,
/// A poller asks the next `sweepPollers` to sweep even with no frame
/// begun since (a `Resource` mutation ended: its key kept no longer).
sweep_owed: bool = false,
/// The tray icon's pixmaps (`Frame.tray`), drawn when it changes.
tray_icon: tray_.IconCache = .{},
/// Scratch canvas for shapes, created on first render.
rasterizer: ?Rasterizer = null,
/// How renders split across threads (`software.Threads`): one band of
/// rows per core by default, drawn at once with threads from `run`'s
/// Io (each run its own; an `io` the app sets is kept), the same pixels
/// sooner. Tests draw on one thread unless they set
/// `count`; so does a single-threaded build.
render_threads: software.Threads = .{ .count = if (builtin.is_test) 1 else null },
/// Events for the next frame (`addEvent`): bounded, motion merged.
pending: event.Queue = .{},
/// The first finger on a touchscreen and a fling going on (`touch.zig`):
/// `touch` events become taps and scrolling as they come in.
touches: touch.Touches = .{},
/// A frame built again without its input (`run`) takes no events.
hold_events: bool = false,
/// Pointer position as of the last frame's events (`Frame.pointer`).
pointer: ?Event.Point = null,
/// Window scale from the last resize event; 0 before the first.
scale: f32 = 0,
/// Widget state kept across frames (`Frame.state`).
store: Store,
/// Where events go: hover, press, focus, scroll targets (`Frame.interact`).
input: routing.Input,
/// What changed since the frames in the window's two buffers.
damage: Damage.Tracker = .{},
/// The same for each popup on a surface of its own, by key.
popup_damage: PopupDamage = .empty,
/// The glyph settings (`glyphs.contrast`, `glyphs.hint_max_px`) the
/// buffers were drawn with: when they change, the same glyph commands
/// draw differently, so `run` repaints everything.
drawn_glyphs: ?DrawnGlyphs = null,
/// The semantic tree of the last frame `run` built: what each widget is,
/// says, how it is and where. Valid until the next `begin`.
semantics: []const Semantics.Node = &.{},
/// The size (pixels) and scale `semantics` was built at: what its
/// bounds are in, until the next frame's tree replaces it.
semantics_size: Event.Size = .{ .width = 0, .height = 0, .scale = 1 },
/// The draw list of the last frame `run` built (popups on surfaces of
/// their own aside): what `zui.testing.audit` checks text against.
/// Valid until the next `begin`.
drawn: []const DrawList.Command = &.{},
/// The popups on surfaces of their own of that frame (`Frame.native_layers`).
drawn_popups: []const NativeLayer = &.{},
/// #1038: that frame's `Frame.inactive_until`.
drawn_inactive: usize = 0,
/// The title last sent to the window (`Frame.title`).
title: std.ArrayList(u8) = .empty,
/// The debug server, when the app started one: `run` handles its
/// requests (see `debug/Server.zig`).
debug: ?*DebugServer = null,
/// The debug server `run` started for `ZUI_DEBUG` (#944), at
/// `$XDG_RUNTIME_DIR/zui/<app_id>-<pid>.sock`: `deinit` ends it.
debug_owned: ?*DebugServer = null,
/// `run` looked at `ZUI_DEBUG` already: once a `Ui`.
debug_tried: bool = false,
/// The app's values a debug client reads and sets (#946,
/// `zui.debug.Values`): `run` hands them to the debug server.
values: Values,
/// The app's own debug-server methods (#1027, `zui.debug.Methods`):
/// `run` hands them to the debug server; zui-mcp lists them as tools.
methods: Methods,
/// Debug clients may look but not change the app (#1029,
/// `DebugServer.read_only`): `run` hands it to the debug server.
debug_read_only: bool = false,
/// The app's id (reverse DNS, as its `.desktop` file is named), borrowed:
/// what the debug socket is named by (#944; empty, the program's name).
/// `singleInstance` sets it to a copy of its own when empty.
app_id: []const u8 = "",
/// `singleInstance`'s copy of its id (`deinit` frees it).
app_id_copy: []u8 = &.{},
/// The widget focused when the debug server was last told (#943), so a
/// change is noted once; each window's own.
debug_focus: Id = .none,
/// It had a node then: one that hadn't is noted again once it has.
debug_focus_found: bool = false,
/// The window with the keyboard when the debug server was last told
/// (`Windows.focused`).
debug_keyboard: ?WindowId = .main,
/// The AT-SPI bridge, when the app opened one (`zui.atspi.Bridge.open`):
/// `run` answers screen readers from the last frame's tree, sends them
/// what each frame shown changed (`Bridge.frame`) and does what they ask
/// (`Bridge.takeRequests`: clicks, focus, values) through the app's
/// input. Linux only.
accessibility: ?*Bridge = null,
/// Where screen readers read a large text outside the window its node
/// holds (`Semantics.TextWindow`, #747): the app's, asked on the frame's
/// thread while `run` polls `accessibility`. None: only the window.
text_source: ?Semantics.TextSource = null,
/// Large texts' edits (`TextWindow.edits`) of frames built but not shown
/// (built again after input, or off screen), owned: the next frame of
/// the window puts them before its own, so screen readers hear each
/// once (review of #762).
edit_carry: std.ArrayList(Carried) = .empty,
/// Another window's frame was shown, or one closed: screen readers hear
/// it once the turn of every window is done.
a11y_others: bool = false,
/// Values screen readers set for widgets, for the next frame built with
/// events (`Frame.requestedValue`).
value_requests: ValueRequests = .{},
/// Wakes `run` from other threads (`wake`).
waker: Waker,
/// `run`'s Io while it runs (`Frame.io`).
running_io: ?std.Io = null,
/// HTTP requests from frames (`Frame.fetch`), run off the frame thread
/// on `run`'s `Io` (set when null); answers in `Frame.fetched`. Their
/// timeouts count on the frame clock. `deinit` ends those in flight.
net: Net,
/// Media by name, loaded once and shared across frames and windows
/// (#880, `Frame.asset`).
assets: Assets,
/// Sign-ins from frames (`Frame.signIn`): their listeners run on `run`'s
/// `Io`, their device polls through `net`; results in
/// `Frame.signed_in`.
sign_in: SignIn,
/// The app's timers (`Sources.addTimer`) and watched fds
/// (`Sources.watchFd`), and what other threads posted (`post`): `run`
/// waits on them with the window and each frame hears what came
/// (`Frame.timers`, `Frame.fds`, `Frame.posts`). Also `Frame.sources`.
sources: Sources,
/// The drag in progress (`Frame.dragSource`, `Frame.dropTarget`).
drags: drag.Drags,
/// #795: the app's own drag one of its windows handed to the platform,
/// for its other windows to see when it comes over them (a copy of the
/// payload, owned); null once that window's drag ended.
own_drag: ?OwnDrag = null,
/// The theme frames are built with (`Frame.theme`; in high contrast,
/// its `highContrast`: `high_contrast`): set it to switch. While
/// `follow_system` is on and a desktop is connected (`connectDesktop`),
/// it is replaced whenever the desktop's color scheme or accent changes.
theme: Theme = .dark,
/// Whether `theme` follows the desktop (`system`): dark or light by its
/// color scheme (dark when it has no preference: zui's default), with
/// its accent (`Theme.withAccent`, made readable). Off keeps the app's.
follow_system: bool = true,
/// What the desktop says (color scheme, accent, contrast, reduced
/// motion, caret blink, double-click time), from `connectDesktop`, kept
/// current by `run`; all null without one. `Frame.system`.
system: System = .{},
/// Whether to cut motion out (`Frame.animate` snaps to its target): true
/// or false is the app's choice (a setting of its own); null, the
/// default, follows the desktop (`system.reduceMotion()`).
/// `Frame.reduceMotion`.
reduced_motion: ?bool = null,
/// When focused controls show their focus ring (`Frame.focusVisible`):
/// `auto` only once the keyboard is in use, `always` after a click too.
focus_visible: enum { auto, always } = .auto,
/// Which way frames flow (`Frame.direction`): the app's choice, else
/// null, the user's language's (`locale`).
direction: ?locales.Direction = null,
/// The user's locale: the app's, else read by `run` once from its
/// window's environment (`LC_ALL`, `LC_MESSAGES`, `LANG`:
/// `zui.locale.fromEnv`); null for none (`C`), left to right.
locale: ?locales.Locale = null,
/// Whether frames draw in high contrast (`theme.highContrast()`: text at
/// 7:1, edges at 4.5:1): true or false is the app's choice (a setting
/// of its own); null, the default, follows the desktop
/// (`system.contrast`). `theme` stays the app's; `Frame.theme` is the
/// one drawn with.
high_contrast: ?bool = null,
/// `theme` and its `highContrast`, made once while `theme` stays.
high_contrast_theme: ?[2]Theme = null,
/// The session bus connection the desktop portals are reached over, when
/// `connectDesktop` made one; `run` polls it. Linux only.
desktop: ?Desktop = null,
/// URL schemes this app handles: reverse DNS names it controls (RFC
/// 8252 §7.1: `com.example.App`), as its `.desktop` file declares them
/// (`MimeType=x-scheme-handler/com.example.app;`, `Exec=app %U`). Set
/// before `singleInstance`, which then hands a later launch's URIs with
/// these schemes to the running app as they came, the scheme lowercased
/// (`Frame.activations`' `files`); a first launch reads its own argv
/// (`zui.portal.application.isAppUri`). Borrowed: they must outlive the
/// Ui. One that isn't valid (`application.validScheme`) is ignored,
/// logged at warn. Any app can claim a scheme (RFC 8252 §8.6): what
/// comes with one is untrusted.
url_schemes: []const []const u8 = &.{},
/// #666: a second launch hands its whole environment to the running
/// instance with its files (`Activation.environ`), for an app that
/// starts tools as the user launched it (an editor's per-project
/// tools). Off by default, as GApplication's `SEND_ENVIRONMENT`: the
/// environment may hold secrets and goes to whoever owns the app's
/// name on the session bus. The working folder goes either way.
send_environment: bool = false,
/// The window another launch's activation token brings to the front
/// (`singleInstance`, #564): null for the one hearing what no window
/// owns (`Windows.hearer`: the main one, or once it closed the first
/// still open); a window no longer open, the same.
activation_window: ?WindowId = null,
/// What this window's last frame asked to hold off (`Frame.keepAwake`)
/// and its reason (in this window's arena, kept until its next frame);
/// per window (`PerWindow`): the desktop holds what any window asks.
keep_awake: Inhibit = .{},
awake_reason: []const u8 = "",
/// The theme last audited for contrast (`auditTheme`): a failing theme
/// is warned about once, not every frame.
audited_theme: ?Theme = null,
/// Contrast findings of pushed themes and styles warned of already
/// (`Frame.pushTheme`, `pushStyle`): each once.
contrast_warned: theme_.Warned = .{},
/// The app's named styles and, when the file has one, its theme
/// (`zui.Styles`, #957): the theme frames are built with in place of
/// `theme`, and what `Frame.style` names. Borrowed; `zui.LiveStyles`
/// swaps in the set it read last (`show`). Null for none.
styles: ?*const zui_styles.Styles = null,
/// The names `Frame.style` didn't find, warned of once each.
style_missing: Missing = .{},
/// #1141: the development checks warned of (`Frame.devWarn`), once each;
/// `dev_warnings` counts them (a test's way to see one).
dev_warned: Missing = .{},
dev_warnings: u32 = 0,
/// #1140: the diagnostics raised lately (the Debug checks'), for the
/// debug server's `diagnostics`.
diagnostics: diagnostic.Recent = .{},
/// #1143: build counts per builder node, off until asked
/// (`Counts.set`, the debug server's `counts`).
counts: counts_.Counts,
/// #1149: where `zui dev`'s restart state goes (`ZUI_DEBUG=dev`), owned;
/// empty when not started so.
dev_state_path: []u8 = &.{},
/// #1149: the focus `zui dev` saved, given once a frame built a region of
/// it (none has any before the first); dropped after `dev_focus_frames`.
dev_focus: ?Id = null,
dev_focus_frames: u8 = 0,
/// #1146: the inspector's pick mode (the debug server's `inspect`).
inspector: inspect_.Inspector,
/// #1144: the profile being taken (`Profile.start`, the debug server's
/// `profile`): spans for each frame's phases and the builder's nodes.
profile: profile_.Profile,
/// #1143: outlines drawn over each frame shown (the debug server's
/// `overlay`): what it repainted, the widgets it built.
overlay: Overlay = .{},
/// #1143: whole frames still to draw once the overlay is off (the two
/// buffers each had outlines).
overlay_clear: u8 = 0,
/// The text area last sent to the window (`Frame.text_area`).
text_area: ?Event.Area = null,
/// Frames `run` has shown, and how long the last one took: for
/// benchmarks and the numbers an app reports about itself.
frames_shown: u64 = 0,
/// Frames begun (`begin`), counting those built and not shown: each
/// frame's `Frame.serial`.
frames_begun: u64 = 0,
last_frame: FrameTime = .{},
/// The times of the last frames shown, for `stats`.
frame_times: stats_.FrameTimes = .{},
/// What the app adds to `stats` (its caches, its background jobs).
stats_hook: ?stats_.Hook = null,
/// The fonts widgets draw text with (`Frame.faces`): a fallback chain,
/// primary first, registered in `glyphs`. Set by the app; widgets draw
/// no text without them.
faces: []const Face = &.{},
/// #888: zui's bundled sans, set up by `run` when the app set no
/// `faces`; owned, freed by `deinit`.
default_sans: ?*@import("../font/sans.zig").Sans = null,
/// The missing fonts warned of (bundled sans off, no `faces`).
warned_no_faces: bool = false,
/// The time frames are built at (`Frame.time_ms`), in ms; `run` sets it.
clock_ms: i64 = 0,
/// The app's sign-in (#836), for screens to read as `Frame.session`;
/// null: none. The app keeps it and calls its `update`.
session: ?*const @import("Session.zig") = null,
/// The wall clock frames are built at (`Frame.now`): a headless
/// window's (`wall_ns` moved by its clock), else the system's real-time
/// clock; `run` sets it.
wall: time.Instant = .{ .ns = 0 },
/// The frame being built hears `Frame.zone_changed` (its window's
/// `Loop.zone_changed`, set by `run`).
zone_news: bool = false,
/// The system's time zone (`Frame.zone`): read by `run` from its
/// window's environment (`openFromEnv`'s `TZ`, `TZDIR`) unless the app
/// read it first (`loadLocalZone`); null is UTC. Owned; freed by
/// `deinit`.
local_zone: ?time.local.Local = null,
/// Where the system's zone files are (`/etc/localtime`, the tz
/// database); tests point them at a tree of their own.
zone_options: time.local.Options = .{},
/// The local zone comes from `/etc/localtime` (`TZ` unset when it was
/// read): `run` follows its changes, through timedate1 on the system bus
/// (`timedate`) or, without it, by checking the file every
/// `zone_recheck_ms` (with the bus too: a link moved by hand, a bus
/// without timedated).
zone_follows: bool = false,
/// timedate1 on the system bus: `run` connects once, on a system
/// window, when the zone is followed; null without a bus (logged at
/// info). Polled by `run`.
timedate: ?Timedate = null,
timedate_tried: bool = false,
/// The zone was read again (`loadLocalZone`, by the app or followed):
/// `run` has every window built in it, hearing `Frame.zone_changed`.
zone_reloaded: bool = false,
/// `/etc/localtime`'s link and file as last read (`time.local.stamp`),
/// and when it was last checked on the frame clock.
zone_stamp: u64 = 0,
zone_checked_ms: ?i64 = null,
/// Who draws the window's title bar when the system doesn't (GNOME):
/// zui or the app (`TitleBar`).
title_bar: TitleBar = .auto,
/// Whether the app answers a close ("save changes?"): the frame hears
/// `Frame.close_requested` and the window stays open until the app calls
/// `Frame.closeWindow`, now or in a later frame. Off, a close closes the
/// window after one last frame (built, not shown), so an app that
/// doesn't look can't keep its window open by mistake; `run` returns
/// once no window is open.
confirm_close: bool = false,
/// A frame asked for other apps' windows (`Frame.foreignWindows`): the
/// window list is watched from then on. Logged once when there's none.
foreign_asked: bool = false,
foreign_logged: bool = false,
/// The outputs are watched: a frame listed them (`Frame.outputs`) and
/// the system could.
outputs_asked: bool = false,
/// The events taken this turn of `run` hold a close the user asked for
/// (`Frame.close_requested`).
close_asked: bool = false,
/// The app's other windows (`openWindow`): those open and those asked
/// for. Fonts, caches, the theme and the desktop are shared; each window
/// has its own frames, input, widget state, semantic tree, title and
/// damage (`PerWindow`). The fields above that are a window's hold the
/// main window's (the one `run` was given), or, while a frame of
/// another is built, that one's.
windows: Windows,
/// The window the frame being built is for (`Frame.window_id`).
building: WindowId = .main,
/// The main window's zoom, apart from the system's scale (Ctrl+Plus in
/// browsers and editors): frames are built at the window's scale times
/// it (`Frame.scale`), so text and widgets stay sharp. Clamped to
/// `min_zoom`–`max_zoom`; a change builds a frame.
zoom: f32 = 1,
/// The zoom of the window being built when it has its own
/// (`WindowOptions.zoom`), else null: the main window's. Set it for that
/// window from its frames.
window_zoom: ?f32 = null,
/// #1138: an input method's preedit was showing as the last frame
/// ended: shortcuts wait until it's done.
composing: bool = false,
/// #1137: the window whose frame is being built is a splash screen
/// (`WindowOptions.splash`): no title bar or borders of zui's.
splash: bool = false,
/// What the focused widget took in the last frame (`Frame.canEdit`).
edit_caps: EditCaps = .empty,

pub const min_zoom: f32 = 0.5;
pub const max_zoom: f32 = 3;

/// The zoom the window being built is drawn at: its own or the main
/// window's, clamped; not a number is 1.
pub fn zoomNow(ui: *const Ui) f32 {
    const z = ui.window_zoom orelse ui.zoom;
    return if (std.math.isNan(z)) 1 else std.math.clamp(z, min_zoom, max_zoom);
}

/// Who draws the title bar when the system leaves it to the app
/// (`Ui.title_bar`). `run` asks the system for its own decorations
/// with `.auto`, for none with `.app`; what it gave is
/// `Frame.window.decorations`.
pub const TitleBar = enum {
    /// The system's when it offers them (KDE, Sway), zui's otherwise:
    /// a title bar above `Frame.client`, and resize borders.
    auto,
    /// The app's: it builds its own title bar (widgets/window.zig:
    /// `titleBar`, or `dragArea` with `windowControlsStart` and
    /// `windowControls` at its two ends, around its tabs or menus)
    /// anywhere in the window, which is all content. zui keeps
    /// the resize borders. zui asks for client-side decorations, but a
    /// compositor may draw its own anyway: skip the app's title bar when
    /// `Frame.window.decorations` is `.server`.
    app,
};

/// The window's frame as the system reports it: who draws the title bar
/// (`Ui.title_bar`), the window's state and what it can do
/// (`Frame.window`).
pub const WindowFrame = struct {
    /// `.server` in frames built by hand: no title bar of zui's.
    decorations: platform_frame.Decorations = .server,
    state: platform_frame.State = .{},
    capabilities: platform_frame.Capabilities = .{},
    /// The size limits the app set on the window (`setLimits`): zui's
    /// resize borders leave out the sides that can't change.
    limits: platform_frame.Limits = .{},
};

/// Which of the app's windows (`Frame.window_id`): `main`, the one
/// `run` was given, or one `openWindow` opened. Ids aren't reused: a
/// closed window's id stays closed (`Frame.windowOpen`).
pub const WindowId = enum(u32) { main = 0, _ };

/// What a window `openWindow` opens starts with.
/// What an app's Edit menu asks of the widget with the keys
/// (`Frame.edit`, `Frame.canEdit`).
pub const EditOp = enum { cut, copy, paste, select_all, undo, redo };
const EditCaps = std.EnumSet(EditOp);

/// What the focused widget takes (`Frame.canEdit`), from its node in
/// `nodes`: a text field's. Focus in a menu (or on a region with no node
/// of its id, as a menu's popup) keeps `before`: the keys go back where
/// they were when it closes.
// ponytail: a focusable region left undescribed keeps the field's too;
// an `edit` then sends keys it ignores. Mark menus' focus if that bites.
fn editCaps(nodes: []const Semantics.Node, focused: Id, before: EditCaps) EditCaps {
    if (focused == .none) return .empty;
    const n = for (nodes) |n| {
        if (n.id == focused) break n;
    } else return before;
    switch (n.role) {
        .menubar, .menu, .menuitem => return before,
        .text_input, .password_input, .search_input, .document, .spinbutton => {},
        .combobox => if (n.caret == null) return .empty,
        else => return .empty,
    }
    const editable = !n.state.read_only;
    const selected = if (n.caret) |c| c.at != c.anchor else false;
    const private = n.role == .password_input;
    var caps: EditCaps = .empty;
    caps.setPresent(.cut, editable and selected and !private);
    caps.setPresent(.copy, selected and !private);
    caps.setPresent(.paste, editable);
    caps.setPresent(.select_all, n.value.len > 0);
    caps.setPresent(.undo, editable and !private);
    caps.setPresent(.redo, editable and !private);
    return caps;
}

/// The key a text field takes for `op`, as `Frame.edit` sends it.
fn editKey(op: EditOp) Event {
    const ctrl: keys.Mods = .{ .ctrl = true };
    const k: keys.Key, const mods: keys.Mods = switch (op) {
        .cut => .{ .x, ctrl },
        .copy => .{ .c, ctrl },
        .paste => .{ .v, ctrl },
        .select_all => .{ .a, ctrl },
        .undo => .{ .z, ctrl },
        .redo => .{ .z, .{ .ctrl = true, .shift = true } },
    };
    return .{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = true } };
}

pub const WindowOptions = struct {
    /// Its title, until a frame of it sets one (`Frame.title`).
    title: []const u8 = "",
    /// Its size in logical pixels, where the system leaves it to the app
    /// (`setSize`).
    width: i32 = 640,
    height: i32 = 480,
    /// Its size limits (`setLimits`); none by default.
    limits: platform_frame.Limits = .{},
    /// Its zoom (`Ui.zoom`); null follows the main window's.
    zoom: ?f32 = null,
    /// The window it is a dialog of (`.main` or another open one), kept
    /// above it by the compositor; null: a window of its own. A parent
    /// not open when it opens: none.
    parent: ?WindowId = null,
    /// Modal to `parent` (xdg-dialog-v1: GNOME attaches it and dims the
    /// parent); nothing without a parent or the protocol.
    modal: bool = false,
    /// A layer surface instead (#807: a panel, dock, launcher or
    /// on-screen display; `Frame.canLayer`): its edges, layer and size,
    /// `width`/`height`, `limits`, `parent` and `modal` unused. Where the
    /// system has none it doesn't open (`Frame.windowOpen` false). Its
    /// strings are copied.
    layer: ?platform_frame.Layer = null,
    /// #1137: a splash screen while the app loads: fixed at its size,
    /// undecorated (no title bar of the system's or zui's), never taking
    /// the focus where the system can say so (X11's
    /// `_NET_WM_WINDOW_TYPE_SPLASH`); closed by `run` as soon as another
    /// window (not a splash) shows a frame. A fast first frame stays the
    /// better start: open one only when loading takes seconds.
    splash: bool = false,
};

/// The app's windows besides the main one (`Ui.windows`): those asked
/// for (`openWindow`), opened by `run` on its next turn, and those open.
/// Closing one closes it alone, the main one too (#563): its platform
/// window keeps the connection for the others (`retire`); `run` returns
/// once no window is open.
// ponytail: the app always ends with its last window; a tray app that
// keeps running with none (#390) needs a way to say so.
pub const Windows = struct {
    gpa: std.mem.Allocator,
    /// The next id handed out.
    next: u32 = 1,
    /// Asked for and not open yet, oldest first; titles owned.
    queued: std.ArrayList(Queued) = .empty,
    /// Open, in the order opened.
    open: std.ArrayList(*Other) = .empty,
    /// The window with the keyboard focus as of the last turn of `run`;
    /// null when none of the app's has it.
    focused: ?WindowId = .main,
    /// A frame of another window closed the main one (`closeWindowOf`).
    close_main: bool = false,
    /// The main window closed while others stayed open (#563): its
    /// platform window keeps the connection (`retire`), nothing of its
    /// own is built; `run` goes on until the last one closes.
    main_gone: bool = false,
    /// `Frame.raiseWindow(.main)` asked: raised after this turn's frames.
    raise_main: bool = false,
    /// #1040: launch tokens frames asked for (`Frame.launchToken`), sent
    /// after this turn's frames, and the answers waiting for a frame.
    launch_next: u32 = 1,
    launch_asked: [launch.max_pending]u32 = undefined,
    launch_asked_n: usize = 0,
    launch_answers: launch.Answers = .{},
    /// Sent to the platform window and not yet answered: with those asked
    /// and those waiting, never more than `launch.max_pending`, so every
    /// answer has room (review of #1040).
    launch_inflight: usize = 0,
    /// A frame asked to lock the session (true) or end the lock (false),
    /// done on `run`'s next turn; where the lock is as of that turn.
    lock_ask: ?bool = null,
    lock_state: platform_frame.LockState = .none,
    /// A frame asked for the window list (`Frame.foreignWindows`).
    foreign_want: bool = false,
    /// A frame listed the outputs (`Frame.outputs`).
    outputs_want: bool = false,

    /// Most windows open or asked for at once, besides the main one.
    pub const max = 16;
    /// Longest title kept from `WindowOptions.title`, in bytes.
    pub const max_title = 1024;

    /// Asks for a window: `run` opens it on its next turn (before then
    /// it is already `isOpen`), and builds its frames with the app's
    /// `build`, `Frame.window_id` saying which. `TooManyWindows` past
    /// `max`. The title is copied (cut at `max_title`).
    pub fn openWindow(ws: *Windows, opts: WindowOptions) error{ OutOfMemory, TooManyWindows }!WindowId {
        var open: usize = 0;
        for (ws.open.items) |x| open += @intFromBool(!x.lock); // lock surfaces apart
        if (ws.queued.items.len + open >= max) return error.TooManyWindows;
        try ws.queued.ensureUnusedCapacity(ws.gpa, 1);
        var o = opts;
        o.title = try ws.gpa.dupe(u8, opts.title[0..@min(opts.title.len, max_title)]);
        errdefer ws.gpa.free(o.title);
        if (opts.layer) |l| {
            var copy = l;
            copy.namespace = try ws.gpa.dupe(u8, cutOnChar(l.namespace, platform_frame.Layer.max_namespace));
            errdefer ws.gpa.free(copy.namespace);
            copy.output = if (l.output) |out| try ws.gpa.dupe(u8, cutOnChar(out, platform_frame.Layer.max_output)) else null;
            copy.title = o.title;
            o.layer = copy;
        }
        const id: WindowId = @fromBackingInt(@intCast(ws.next));
        ws.next += 1;
        ws.queued.appendAssumeCapacity(.{ .id = id, .options = o });
        return id;
    }

    /// Whether `id` is open, or asked for and not closed: the main
    /// window always is (while `run` runs).
    /// Whether a modal dialog window of `id` is open: `id` then takes
    /// no input.
    pub fn modalOver(ws: *const Windows, id: WindowId) bool {
        for (ws.open.items) |x| if (x.modal and x.parent == id and !x.close_now) return true;
        return false;
    }

    /// The window whose frames hear what isn't any window's own: timers,
    /// posts, fds, portal answers, requests, sign-ins, the tray. The main
    /// one, or once it closed (#563) the first still open.
    pub fn hearer(ws: *const Windows) WindowId {
        if (!ws.main_gone) return .main;
        for (ws.open.items) |x| if (!x.close_now) return x.id;
        return .main;
    }

    pub fn isOpen(ws: *const Windows, id: WindowId) bool {
        if (id == .main) return !ws.main_gone;
        for (ws.queued.items) |q| if (q.id == id) return true;
        for (ws.open.items) |x| if (x.id == id and !x.close_now) return true;
        return false;
    }

    /// Closes `id` on `run`'s next turn, with no last frame (its own
    /// frame's `Frame.closeWindow` gives one); one asked for and not
    /// open yet never opens. The main window closes as another does
    /// (#563): `run` returns once no window is open. Nothing for one
    /// closed already, nor for a main window that never was (#925).
    pub fn close(ws: *Windows, id: WindowId) void {
        if (id == .main) {
            if (!ws.main_gone) ws.close_main = true;
            return;
        }
        for (ws.queued.items, 0..) |q, i| if (q.id == id) {
            freeQueued(ws.gpa, q);
            _ = ws.queued.orderedRemove(i);
            return;
        };
        // A lock surface isn't the app's to close: `unlockSession` ends it.
        for (ws.open.items) |x| if (x.id == id and !x.lock) {
            x.close_now = true;
        };
    }

    /// The other window `id`, open; null for the main one or a closed one.
    fn find(ws: *const Windows, id: WindowId) ?*Other {
        for (ws.open.items) |x| if (x.id == id) return x;
        return null;
    }

    /// Closes the open window at `i` (its platform window too) and
    /// frees what it had.
    fn closeAt(ws: *Windows, i: usize) void {
        const x = ws.open.orderedRemove(i);
        x.close_fn(x.window);
        x.state.deinit(ws.gpa);
        ws.gpa.destroy(x);
    }

    fn deinit(ws: *Windows) void {
        for (ws.queued.items) |q| freeQueued(ws.gpa, q);
        ws.queued.deinit(ws.gpa);
        while (ws.open.items.len > 0) ws.closeAt(ws.open.items.len - 1);
        ws.open.deinit(ws.gpa);
    }
};

/// A window asked for (`Windows.openWindow`).
const Queued = struct { id: WindowId, options: WindowOptions, raise: bool = false };

/// `s` cut to at most `max` bytes, before a UTF-8 character.
fn cutOnChar(s: []const u8, max: usize) []const u8 {
    var n = @min(s.len, max);
    while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}

/// Frees what `Windows.openWindow` copied of a window's options.
fn freeQueued(gpa: std.mem.Allocator, q: Queued) void {
    gpa.free(q.options.title);
    if (q.options.layer) |l| {
        gpa.free(l.namespace);
        if (l.output) |out| gpa.free(out);
    }
}

/// One of the app's other windows, open: its platform window (of the
/// type `run` drives, `kind`), its state and its turn of the loop.
const Other = struct {
    id: WindowId,
    window: *anyopaque,
    kind: *const anyopaque,
    close_fn: *const fn (*anyopaque) void,
    state: PerWindow,
    loop: Loop,
    /// `Windows.close` asked: closed on the next turn.
    close_now: bool = false,
    /// `Frame.raiseWindow` asked: raised after this turn's frames.
    raise_now: bool = false,
    /// The window it is a dialog of, set (`WindowOptions.parent`), and
    /// whether modal to it: while open, the parent takes no input.
    parent: ?WindowId = null,
    modal: bool = false,
    /// A lock surface (#808), one an output while the session is locked.
    lock: bool = false,
};

/// What each window has of its own: the fields of `Ui` by these names,
/// swapped into `Ui` while a frame of that window is built
/// (`swapWindow`): the main window's live there between frames.
const PerWindow = struct {
    arena: std.heap.ArenaAllocator,
    pending: event.Queue = .{},
    touches: touch.Touches = .{},
    pointer: ?Event.Point = null,
    scale: f32 = 0,
    store: Store,
    input: routing.Input,
    damage: Damage.Tracker = .{},
    drawn_glyphs: ?DrawnGlyphs = null,
    semantics: []const Semantics.Node = &.{},
    semantics_size: Event.Size = .{ .width = 0, .height = 0, .scale = 1 },
    drawn: []const DrawList.Command = &.{},
    drawn_popups: []const NativeLayer = &.{},
    drawn_inactive: usize = 0,
    title: std.ArrayList(u8) = .empty,
    drags: drag.Drags,
    text_area: ?Event.Area = null,
    close_asked: bool = false,
    value_requests: ValueRequests = .{},
    popup_damage: PopupDamage = .empty,
    keep_awake: Inhibit = .{},
    awake_reason: []const u8 = "",
    window_zoom: ?f32 = null,
    splash: bool = false,
    edit_caps: EditCaps = .empty,
    debug_focus: Id = .none,
    debug_focus_found: bool = false,
    reads: reactive.Reads,
    /// #1138: each window's input method its own.
    composing: bool = false,
    /// #1143: each window's buffers cleared of the overlay on their own.
    overlay_clear: u8 = 0,

    fn init(gpa: std.mem.Allocator) PerWindow {
        return .{ .arena = .init(gpa), .store = .init(gpa), .input = .init(gpa), .drags = .init(gpa), .reads = .{ .gpa = gpa } };
    }

    fn deinit(p: *PerWindow, gpa: std.mem.Allocator) void {
        p.arena.deinit();
        p.store.deinit();
        p.input.deinit();
        p.drags.deinit();
        p.damage.deinit(gpa);
        p.title.deinit(gpa);
        p.reads.deinit();
        deinitPopupDamage(&p.popup_damage, gpa);
    }
};

/// Damage per popup on a surface of its own (`showPopups`), by key.
const PopupDamage = std.AutoArrayHashMapUnmanaged(u64, Damage.Tracker);

fn deinitPopupDamage(d: *PopupDamage, gpa: std.mem.Allocator) void {
    for (d.values()) |*t| t.deinit(gpa);
    d.deinit(gpa);
}

/// Puts `p`'s state in `ui` and `ui`'s in `p`: a window's frames are
/// built with its own state in `ui`'s fields.
fn swapWindow(ui: *Ui, p: *PerWindow) void {
    const info = @typeInfo(PerWindow).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        std.mem.swap(T, &@field(ui, name), &@field(p, name));
    }
}

/// Where a window is in `run`'s loop.
const Loop = struct {
    /// It needs a new frame.
    dirty: bool = true,
    /// A frame was built off screen (for the debug server) since the
    /// last input: it has seen everything, so the app is idle.
    built_hidden: bool = false,
    focused: bool = true,
    window_frame: WindowFrame = .{},
    /// When a frame asked to be built next (`Frame.redrawIn`).
    deadline: ?i64 = null,
    /// When on the wall clock a frame asked to be built (`Frame.redrawAt`),
    /// in ns since 1970.
    wall_deadline: ?i96 = null,
    /// The zone or the wall clock changed since its last frame shown
    /// (`Frame.zone_changed`).
    zone_changed: bool = false,
    /// The window's `popup_changes` last heard: a popup placed or closed
    /// by the system needs a frame.
    popup_changes: u32 = 0,
    /// The window list's changes last heard (`foreignChanges`): a frame
    /// shows each.
    foreign_changes: u32 = 0,
    /// The outputs' changes last heard (`outputChanges`, #924).
    output_changes: u32 = 0,
    /// The last frame took input (or an answer): the app's state may
    /// have changed, so its other windows are built again too.
    acted: bool = false,
    /// The zoom its last frame was built at: another builds a frame.
    zoom: f32 = 0,
    /// The window got the focus back: its text area goes to the window
    /// again (input methods follow the focused window), changed or not.
    resend_text_area: bool = false,
    /// #1142: why it needs its next frame, gathered until one is shown.
    why: stats_.Reasons = .{ .first = true },

    /// Needs a frame for something new (input, an answer): one built
    /// off screen for the debug server hasn't seen it.
    fn touch(l: *Loop) void {
        l.dirty = true;
        l.built_hidden = false;
    }
};

/// A tag unique to the type `W`: `run` drives windows of one type.
fn kindOf(comptime W: type) *const anyopaque {
    return &struct {
        const Of = W;
        var byte: u8 = 0;
    }.byte;
}

/// Glyph cache memory budget.
const glyph_budget = 16 << 20;
/// Image cache memory budget: a 2048 × 2048 picture shrunk once.
const image_budget = 16 << 20;

/// One frame being built. Everything in it, the draw list included, is
/// valid until the next `begin`.
pub const Frame = struct {
    /// Scratch memory for this frame; freed all at once next frame.
    arena: std.mem.Allocator,
    /// This frame's number, one past the last begun (`Ui.frames_begun`;
    /// 1 for the first): tells a frame from the next one built, for
    /// state an app keeps per frame (a form's fields built).
    serial: u64 = 0,
    /// `run`'s Io, for a widget's own work off the frame's thread (a
    /// PDF view's pages); null outside `run`: do it on the frame's thread.
    io: ?std.Io = null,
    /// Wakes the loop when that work is done (`Waker.begin`, `done`);
    /// null with `io`.
    waker: ?*Waker = null,
    /// What the frame draws. While a layer is being built (`pushLayer`),
    /// that layer's commands; after `end`, the base and every layer.
    list: DrawList = .{},
    /// Layers built this frame, in the order pushed (`pushLayer`).
    layers: std.ArrayList(Layered) = .empty,
    /// Layers being built, innermost last.
    open_layers: std.ArrayList(OpenLayer) = .empty,
    /// The clips pushed (`push_clip`) and not yet popped, each cut to the
    /// ones before it in its layer: what's drawn now is cut to the last.
    clips: std.ArrayList(DrawList.Rect) = .empty,
    /// #831: where input goes is cut to (`pushInputClip`, a scroll
    /// view's viewport), each cut to the ones before it in its layer.
    input_clips: std.ArrayList(InputClip) = .empty,
    /// #954: the transforms pushed (`pushTransform`) and not yet popped.
    transforms: std.ArrayList(OpenTransform) = .empty,
    /// #953: the regions where each `beginWithin` not yet ended began.
    withins: std.ArrayList(usize) = .empty,
    /// #953: an end that can't fail ran out of memory (a style's,
    /// `widgets.common.Styled.end`): `end` fails with it.
    out_of_memory: bool = false,
    /// The popups being built, innermost last: their state, for
    /// widgets/popup.zig (a submenu tells its menus where it is).
    popups: std.ArrayList(*anyopaque) = .empty,
    /// Dialogs being built (widgets/dialog.zig), innermost last.
    dialogs: std.ArrayList(*anyopaque) = .empty,
    /// Whether popups go on surfaces of their own (`pushPopup`), placed
    /// by the system and free to pass the window's edge: set by `run`
    /// from the window (Wayland's, when the compositor can). False on
    /// the headless window and in frames built by hand: popups are
    /// layers in the window.
    popup_native: bool = false,
    /// Where the window put the popups (`popupPlace`), as of this frame.
    // ponytail: until the system has placed a popup (a round trip), it
    // is built where it would go in the window, its input regions there
    // too though nothing shows yet; leave them out if a click ever lands
    // in that moment.
    popup_places: []const platform_frame.Place = &.{},
    /// The popups this frame asked the window for (`pushPopup`), in the
    /// order built: one opening from another after it.
    popup_asks: std.ArrayList(platform_frame.Popup) = .empty,
    /// What `end` kept out of `list`: each popup's layer, drawn on its
    /// own surface.
    native_layers: std.ArrayList(NativeLayer) = .empty,
    /// #1038: set by `end`: the commands of `list` before this index lie
    /// under the topmost modal layer (a dialog's backdrop and panel),
    /// inactive; 0 with no modal open.
    inactive_until: usize = 0,
    /// An Escape pressed this frame closed something already (a popup,
    /// a dialog): the topmost takes it, the rest leave it.
    escape_taken: bool = false,
    /// Widgets built now take no input (`beginInert`): drawn, their
    /// regions kept, but no hover, press, click, focus or key reaches
    /// them, this frame's events included.
    inert: bool = false,
    /// While a page is drawn (`beginPage`): where its semantic nodes
    /// start (`describeBy`, `relate` and `setBusy` look no further back);
    /// `focus` (and so `focusAfter`) does nothing then.
    page_nodes: ?usize = null,
    /// Pages begun this frame: each page's ids are under one of its own.
    pages: u32 = 0,
    /// Size in pixels, and pixels per logical unit: the window's scale
    /// times the zoom.
    width: f32,
    height: f32,
    scale: f32,
    /// The zoom the frame is built at (`Ui.zoom`), in `scale` already.
    zoom: f32 = 1,
    /// Set by `setZoom`.
    zoom_to: ?f32 = null,
    /// What the widget with the keys took as of the last frame
    /// (`canEdit`), and what `edit` sent it.
    edit_caps: EditCaps = .empty,
    edits: EditCaps = .empty,
    /// Set by the app to get another frame after this one (animation).
    /// The next frame is still paced by the window: it's built when the
    /// compositor's frame callback says one can be shown (vsync), not at
    /// once.
    redraw: bool = false,
    /// #1142: time the builder spent laying out this frame, in ns.
    layout_ns: u64 = 0,
    /// #1143: where the builder counts its nodes, while counting is on.
    counts: ?*counts_.Counts = null,
    /// #1144: where the builder puts its nodes' spans, while profiling.
    profile: ?*profile_.Profile = null,
    /// #1146: where the builder records its nodes for the inspector.
    inspector: ?*inspect_.Inspector = null,
    /// #1154: the groups open (`beginGroup`), innermost last.
    groups: std.ArrayList(Group) = .empty,
    /// Set by `redrawIn`: a frame this many milliseconds from now.
    redraw_in: ?u32 = null,
    /// Set by `redrawAt`: a frame at this wall-clock time.
    redraw_at: ?time.Instant = null,
    /// The local zone was read again (the system's changed) or the wall
    /// clock was set (NTP, the user) while a frame waited on `redrawAt`,
    /// since this window's last frame: what was worked out from `now` or
    /// `zone` may be stale.
    zone_changed: bool = false,
    /// When the frame is built, in milliseconds from an arbitrary start
    /// (`Ui.clock_ms`): a headless window's clock, else the system's.
    time_ms: i64 = 0,
    /// The wall clock when the frame is built (`Ui.wall`); `now` reads it.
    wall: time.Instant = .{ .ns = 0 },
    /// The local time zone (`Ui.local_zone`, else UTC); `zone` reads it.
    local_zone: *const time.Zone = &time.Zone.utc,
    /// The colors, spacings, radii and text sizes to draw with
    /// (`Ui.theme`, or its `highContrast` when `Ui.high_contrast` or
    /// the desktop asks).
    theme: *const Theme = &Theme.dark,
    /// The theme `theme` was made from: the same but before high
    /// contrast. What a style is laid over (`pushStyle`); null when it
    /// is `theme` itself. Used only while `theme` is still
    /// `theme_made`: an app that sets `theme` itself has its theme
    /// styled, not the one it replaced.
    theme_source: ?*const Theme = null,
    /// The `theme` that `theme_source` made.
    theme_made: ?*const Theme = null,
    /// Whether themes pushed in this frame (`pushTheme`, `pushStyle`)
    /// are made high contrast, as `theme` is (`Ui.high_contrast`).
    high_contrast: bool = false,
    /// The desktop's accent a theme pushed in this frame takes
    /// (`Theme.withAccent`), while `Ui.follow_system`; null for none.
    accent: ?Color = null,
    /// The themes `pushTheme` and `pushStyle` replaced, innermost last,
    /// each with its source: `pop` puts the last back.
    themes: std.ArrayList([3]?*const Theme) = .empty,
    /// Contrast findings warned of already, kept across frames (`Ui`'s);
    /// null in frames built by hand, which don't warn.
    contrast_warned: ?*theme_.Warned = null,
    /// The app's named styles (`Ui.styles`), for `style`; null for none.
    styles: ?*const zui_styles.Styles = null,
    /// `Ui.styles` itself, for `zui.LiveStyles` to swap in the set it
    /// read; null in frames built by hand.
    styles_slot: ?*?*const zui_styles.Styles = null,
    /// The names `style` didn't find (`Ui.style_missing`); null in frames
    /// built by hand, which don't warn.
    style_missing: ?*Missing = null,
    /// `Ui.dev_warned` and its count; null in frames built by hand.
    dev: ?struct { warned: *Missing, count: *u32, recent: *diagnostic.Recent } = null,
    /// What the desktop says (`Ui.system`): reduced motion, caret blink,
    /// double-click time... All null in frames built by hand.
    system: *const System = &.{},
    /// The app's choice about motion (`Ui.reduced_motion`): null follows
    /// `system`. Read it through `reduceMotion`.
    reduced_motion: ?bool = null,
    /// `Ui.focus_visible` is `always`. Read it through `focusVisible`.
    focus_visible_always: bool = false,
    /// Which way this frame flows: right to left for Arabic, Hebrew,
    /// Persian, Urdu... (`Ui.direction`, else `Ui.locale`'s). Give it to
    /// a `layout.Layout` (`.direction`) to mirror rows; labels put
    /// `start` text on the right, popups line up with their anchor's
    /// right edge, chevrons point left.
    direction: locales.Direction = .ltr,
    /// Set by the app: the window's title; null keeps it. Sent to the
    /// window only when it changes.
    title: ?[]const u8 = null,
    /// Set by the app: where text is being typed (the caret), in pixels,
    /// for input methods; null when nothing takes text. Sent to the
    /// window only when it changes.
    text_area: ?Event.Area = null,
    /// The window's clipboard (`copy`, `paste`); null in frames built by
    /// hand, where copying does nothing and nothing pastes.
    clipboard: ?Clipboard = null,
    /// The window's primary selection (`copyPrimary`, `pastePrimary`):
    /// selected text, pasted by a middle click; null in frames built by
    /// hand and on backends without one.
    primary: ?Clipboard = null,
    /// Whether the window is the focused one (activated, on Wayland):
    /// carets and selection colors show it.
    focused: bool = true,
    /// The client area, where the app draws, in pixels: the whole window, less
    /// zui's title bar when zui draws one (`Ui.title_bar`).
    client: DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// The window's frame as the system reports it: who draws the title
    /// bar and borders, maximized or tiled, which controls it supports.
    window: WindowFrame = .{},
    /// Set by a title bar or border (widgets/window.zig): what to ask
    /// the window for, sent once the frame is built.
    window_request: ?platform_frame.Request = null,
    /// Where the window's maximize (or restore) button was drawn this
    /// frame, in pixels (widgets/window.zig), told to a window that
    /// wants it (`setMaximizeButton`: on Windows, Snap Layouts at it;
    /// #228).
    maximize_button: ?DrawList.Rect = null,
    /// Other apps' windows (`foreignWindows`): the platform window that
    /// lists them (null without a list) and its reader, so only a frame
    /// that asks copies them; the copy, once made; whether they can be
    /// focused.
    foreign_window: ?*const anyopaque = null,
    foreign_read: *const fn (*const anyopaque, std.mem.Allocator) error{OutOfMemory}![]const platform_frame.ForeignWindow = undefined,
    foreign_list: ?[]const platform_frame.ForeignWindow = null,
    foreign_activatable: bool = false,
    /// Whether layer surfaces open here (`canLayer`), and session locks
    /// (`canLock`).
    layer_capable: bool = false,
    lock_capable: bool = false,
    /// This frame asked for them, and which to focus after it.
    foreign_asked: bool = false,
    foreign_activate: ?platform_frame.ForeignWindow.Id = null,
    /// The compositor's outputs (`outputs`): as `foreign_window`.
    outputs_window: ?*const anyopaque = null,
    outputs_read: *const fn (*const anyopaque, std.mem.Allocator) error{OutOfMemory}![]const platform_frame.Output = undefined,
    outputs_list: ?[]const platform_frame.Output = null,
    outputs_asked: bool = false,
    /// The user asked to close the window since the last frame: the
    /// compositor (Alt+F4, its title bar) or zui's close button. With
    /// `Ui.confirm_close` the window stays until `closeWindow`; without,
    /// this is the last frame. A close asked again (while a "save
    /// changes?" dialog shows) comes again the same way.
    close_requested: bool = false,
    /// Set by `closeWindow`: the window closes once this frame is built.
    close_window: bool = false,
    /// What happened since the last frame, oldest first.
    events: []const Event = &.{},
    /// Opens (`openUri`, `openFile`, `openDirectory`) the portal answered
    /// since the last frame, oldest first.
    opened: []const Opened = &.{},
    /// File dialogs (`chooseFile`) answered since the last frame, oldest
    /// first, with the paths chosen; in the frame's arena.
    chosen: []const Chosen = &.{},
    /// Colors picked from the screen (`pickColor`) answered since the
    /// last frame, oldest first.
    picked_colors: []const PickedColor = &.{},
    /// #1040: launch tokens answered since the last frame
    /// (`launchToken`), by request id; `token` null when none could be
    /// made. Each once, to the frames that hear what no window owns.
    launch_tokens: []const LaunchToken = &.{},
    /// Print dialogs (`print`) answered since the last frame, oldest
    /// first: what the user chose, to draw the pages by
    /// (`PrintSetup.page_setup`) and print (`printPages`); in the
    /// frame's arena: one kept past the frame (`PrintOptions.last`) is
    /// a `PrintSetup.dupe` into memory of the app's own.
    print_setups: []const PrintSetup = &.{},
    /// Pages sent to print (`printPages`) answered since the last frame,
    /// oldest first.
    printed: []const Printed = &.{},
    /// The glyph cache text is drawn from (`Ui.glyphs`), for `printPages`;
    /// null in frames built by hand.
    glyphs: ?*GlyphCache = null,
    /// Actions the user picked on the app's notifications (`notify`)
    /// since the last frame, oldest first: each heard once.
    notification_actions: []const NotificationAction = &.{},
    /// What other launches of the app asked since the last frame, oldest
    /// first, each heard once (`Ui.singleInstance`): come to the front,
    /// open files or URIs of the app's schemes (`Ui.url_schemes`), run
    /// an action.
    activations: []const Activation = &.{},
    /// The desktop portals, when `Ui.connectDesktop` reached them.
    desktop: ?*Desktop = null,
    /// Requests (`fetch`) answered since the last frame, oldest first,
    /// each id once: a response of any status, or why none came; in the
    /// frame's arena.
    fetched: []const Fetched = &.{},
    /// Streamed bodies' bytes (`FetchRequest.stream`) since the last
    /// frame, oldest first, each stream's in order and at most its
    /// `frame_bytes` (the rest in the next frames), its first chunk with
    /// its status and headers; in the frame's arena. A stream's answer
    /// comes in `fetched` in the frame of its last chunk or a later one,
    /// with an empty body.
    chunks: []const Chunk = &.{},
    /// Server-Sent Events of the frame's listens (`listen`) since the
    /// last frame, oldest first: opened, each event, lost and
    /// reconnecting, closed; in the frame's arena.
    server_events: []const ServerEvent = &.{},
    /// WebSocket events (`socket`) since the last frame, oldest first:
    /// open, each message, closed; in the frame's arena.
    socket_events: []const SocketEvent = &.{},
    /// Downloads (`download`) answered since the last frame, oldest
    /// first, each id once; in the frame's arena.
    downloaded: []const Downloaded = &.{},
    /// Every request in flight as this frame began (`fetch` and
    /// `download`; zui's own never), whichever window started it
    /// (`progressOf`): bytes received and sent so far.
    transfers: []const Net.Progress = &.{},
    /// The downloads among `transfers`.
    downloading: []const Net.Progress = &.{},
    /// Where `fetch` sends requests; null in frames built by hand.
    net: ?*Net = null,
    /// The app's sign-in (`Ui.session`, #836): its status and token for
    /// screens to read; null when the app set none.
    session: ?*const @import("Session.zig") = null,
    /// Sign-ins (`signIn`) that ended since the last frame, oldest first,
    /// each id once; in the frame's arena.
    signed_in: []const SignedIn = &.{},
    /// Every sign-in in flight as this frame began (`signInOf`): a
    /// device flow's user code to show once it came.
    signing_in: []const SignInPending = &.{},
    sign_in: ?*SignIn = null,
    /// `Ui.url_schemes`, for `signIn`.
    url_schemes: []const []const u8 = &.{},
    /// What the user did with the tray icon (`tray`) since the last
    /// frame, oldest first: clicks, middle clicks, scrolls, menu entries
    /// chosen (whose actions `action.dispatch` also gives).
    tray_events: []const TrayEvent = &.{},
    /// The keyring's answers to `storeSecret`, `lookUpSecret` and
    /// `deleteSecret` since the last frame, in the order asked; a
    /// look-up's secret is zeroed and freed when the next frame begins
    /// (copy what's kept).
    secrets: []const secrets.Answer = &.{},
    /// The tray icon this frame asked for (`tray`), borrowed.
    tray_item: ?Tray = null,
    /// The names of the actions whose system-wide shortcuts
    /// (`globalShortcuts`) were pressed since the last frame, oldest
    /// first, while another window had the keyboard too; `action.dispatch`
    /// gives them as their actions.
    global_shortcuts: []const []const u8 = &.{},
    /// The actions this frame asked to bind system wide, borrowed.
    global_ask: []const action_.Action = &.{},
    /// The app's timers that fired since the last frame, each heard
    /// once (`Ui.sources`).
    timers: []const Sources.Timer = &.{},
    /// The app's child processes that ended since the last frame
    /// (`Sources.spawn`), each heard once, reaped: `kill` them once
    /// their output is read.
    exits: []const Sources.Exit = &.{},
    /// The app's watched fds that became ready since the last frame,
    /// each heard once (`Sources.watchFd`): read or write them now.
    fds: []const Sources.Fd = &.{},
    /// What other threads posted since the last frame (`Ui.post`),
    /// oldest first.
    posts: []const Sources.Post = &.{},
    /// Where timers start and fds are watched (`Ui.sources`); null in
    /// frames built by hand.
    sources: ?*Sources = null,
    /// What this frame asked to hold off (`keepAwake`), all its calls
    /// joined.
    keep_awake: Inhibit = .{},
    /// The first reason given to `keepAwake` (in the arena).
    awake_reason: []const u8 = "",
    /// Where the pointer is (pixels), or null when it isn't over the
    /// window, after this frame's events.
    pointer: ?Event.Point = null,
    /// Where it was before them; follow `events` from here (with
    /// `trackPointer`) to know where each event happened.
    pointer_before: ?Event.Point = null,
    /// The scale `pointer_before` is in (differs from `scale` when this
    /// frame's events include a scale change).
    scale_before: f32 = 1,
    /// Set by the app: the mouse cursor while the pointer is over the
    /// window, applied after the frame is built (not for the last frame,
    /// the one with `close`).
    // ponytail: on enter the window shows the previous frame's cursor
    // until the next frame is built; with hover-dependent cursors that is
    // one frame of the old shape. Pick the cursor from the enter position
    // then.
    cursor: Cursor = .default,
    /// Where widget state lives; null only in frames built by hand
    /// (tests), where `state` asserts.
    store: ?*Store = null,
    /// Where input routing lives; null only in frames built by hand
    /// (tests), which can't use `interact`.
    input: ?*routing.Input = null,
    /// The app's drag in progress (`dragSource`, `dropTarget`).
    drags: ?*drag.Drags = null,
    /// Where shaped runs are kept; null only in frames built by hand
    /// (tests), where `textRun` asserts.
    runs: ?*text_run.Cache = null,
    /// Where icons' outlines are kept; null in frames built by hand,
    /// where `iconPath` decodes into the arena.
    icon_paths: ?*icons.Cache = null,
    /// Where fuzzy rankings are kept; null in frames built by hand, where
    /// `rank` ranks into the arena.
    ranks: ?*fuzzy.Ranks = null,
    /// Where the window's reads of `State`s are recorded (#834,
    /// `State.get`); null in frames built by hand: nothing recorded.
    reads: ?*reactive.Reads = null,
    /// `Ui.assets` (#880).
    assets: ?*Assets = null,
    /// For each of `events`, the widget it was routed to: for a scroll,
    /// the topmost scroll region under the pointer; for a left press,
    /// the widget pressed (so an app can take presses in order with keys
    /// and text); for keys, text, preedits and pastes, the widget focused
    /// when it came (a Tab in the frame moves the rest); none for others.
    /// Same length as `events`, or empty in frames built by hand.
    targets: []const Id = &.{},
    /// IDs of the widgets being built, innermost last (`pushId`).
    scopes: std.ArrayList(Id) = .empty,
    /// What the widgets built so far are (`describe`, `beginNode`).
    semantics: Semantics.Tree = .{},
    /// The fonts widgets draw text with (`Ui.faces`).
    faces: []const Face = &.{},
    /// Values asked for widgets from outside the app (a screen reader
    /// setting a slider): read with `requestedValue`.
    value_requests: ValueRequests = .{},
    /// Names of the actions surfaces chose this frame (`fire`), oldest
    /// first, until `action.dispatch` takes them.
    fired: std.ArrayList([]const u8) = .empty,
    /// A debug client fired actions for this frame (#946, review): `run`
    /// builds it again without them before it's shown, as for input
    /// (`fired` itself is emptied by `action.dispatch`).
    debug_fired: bool = false,
    /// `action.dispatch` ran: this frame's shortcuts and activations
    /// were heard.
    dispatched: bool = false,
    /// #1138: an input method was composing as the frame began
    /// (`Ui.composing`): shortcuts don't fire while it does.
    composing: bool = false,
    /// #1134: key events a scope's actions took (`action.dispatchWithin`):
    /// the app's `dispatch` passes them by, so the nearest scope wins.
    taken_keys: std.ArrayList(usize) = .empty,
    /// The focus group being built (`beginFocusGroup`), or null.
    focus_group: ?focus_group.Open = null,
    /// Which of the app's windows this frame is for: `.main`, or one
    /// `openWindow` opened. `run` calls the app's `build` for each.
    window_id: WindowId = .main,
    /// The debug server told what the frame does (#943: actions fired,
    /// the builder's messages); null without one, and in a frame built
    /// again without its events (it heard nothing).
    debug: ?*DebugServer = null,
    /// Widgets whose input the debug server is never told (#943 review:
    /// a password field marks itself, disabled or not), in the arena.
    sensitive: std.ArrayList(Id) = .empty,
    /// Which of the app's windows has the keyboard focus; null for none.
    focused_window: ?WindowId = .main,
    /// Large texts' edits from frames built and not shown (`Ui.edit_carry`).
    carried: []const Carried = &.{},
    /// The app's windows (`Ui.windows`); null in frames built by hand
    /// without a `Ui`.
    windows: ?*Windows = null,

    /// Whether a window asked for with `WindowOptions.layer` opens (#807):
    /// wlroots compositors (sway, Hyprland, niri), KWin and COSMIC make
    /// layer surfaces; GNOME doesn't.
    pub fn canLayer(f: *const Frame) bool {
        return f.layer_capable;
    }

    /// Whether the session can be locked here (#808): sway, Hyprland,
    /// niri, KWin and COSMIC let a client lock it; GNOME doesn't.
    pub fn canLock(f: *const Frame) bool {
        return f.lock_capable;
    }

    /// Asks to lock the session (#808), done after this frame: then the
    /// compositor shows only the app's lock surfaces, a window on every
    /// output that `run` opens and builds with the app's `build`
    /// (`isLockSurface` says which frames are theirs), until a frame
    /// calls `unlockSession`. `lockState` follows it; where the system
    /// can't lock (`canLock`) it stays `none`, logged. A lock outlives
    /// the app: one that quits locked leaves the session locked.
    pub fn lockSession(f: *Frame) void {
        const ws = f.windows orelse return;
        ws.lock_ask = true;
        f.redrawIn(0);
    }

    /// Ends the session lock (#808) after this frame: unlocked, its lock
    /// surfaces closed.
    pub fn unlockSession(f: *Frame) void {
        const ws = f.windows orelse return;
        ws.lock_ask = false;
        f.redrawIn(0);
    }

    /// Where the session lock is: `locking` asked, `locked` once the
    /// compositor shows only the app's lock surfaces.
    pub fn lockState(f: *const Frame) platform_frame.LockState {
        const ws = f.windows orelse return .none;
        return ws.lock_state;
    }

    /// Whether this frame's window is a lock surface: what the app draws
    /// there is all a locked session shows.
    pub fn isLockSurface(f: *const Frame) bool {
        const ws = f.windows orelse return false;
        const x = ws.find(f.window_id) orelse return false;
        return x.lock;
    }

    /// Asks for another window of the app (a settings window, a second
    /// view): opened before the next turn's frames, its frames built by
    /// the same `build` with its `window_id`. See `Windows.openWindow`.
    pub fn openWindow(f: *Frame, opts: WindowOptions) error{ OutOfMemory, TooManyWindows }!WindowId {
        return f.windows.?.openWindow(opts);
    }

    /// Whether window `id` is open (or asked for): false once it closed,
    /// by the user or the app.
    pub fn windowOpen(f: *const Frame, which: WindowId) bool {
        const ws = f.windows orelse return which == .main;
        return ws.isOpen(which);
    }

    /// Other apps' windows, as the compositor lists them (#810): what a
    /// dock or a task bar shows, in the order they opened, the app's own
    /// included (filter by app id). The first call starts the list, so
    /// it's empty until the compositor sends it (a frame is built at
    /// each change). Null when the compositor lists none (GNOME), logged
    /// at info once. Wayland: wlr-foreign-toplevel-management where
    /// offered (wlroots compositors; titles, app ids, state), else
    /// ext-foreign-toplevel-list (KWin, COSMIC; no state). Titles are
    /// other apps' and may be private: Wayland's debug log shows them.
    /// Out of memory: none listed this frame.
    pub fn foreignWindows(f: *Frame) ?[]const platform_frame.ForeignWindow {
        f.foreign_asked = true;
        // Kept past this build: a frame built again without asking (one
        // that took input is) still starts the list.
        if (f.windows) |ws| ws.foreign_want = true;
        const window = f.foreign_window orelse return null;
        if (f.foreign_list == null) f.foreign_list = f.foreign_read(window, f.arena) catch &.{};
        return f.foreign_list;
    }

    /// Asks the compositor to focus listed window `which` after this frame
    /// (wlr-foreign-toplevel-management's activate): false when it
    /// can't (ext's list alone, not listed). The last asked wins.
    pub fn activateForeign(f: *Frame, which: platform_frame.ForeignWindow.Id) bool {
        if (!f.foreign_activatable) return false;
        for (f.foreignWindows() orelse &.{}) |x| if (x.id == which) {
            f.foreign_activate = which;
            return true;
        };
        return false;
    }

    /// The compositor's outputs (#924, monitors): connector name (what
    /// `WindowOptions.layer`'s `output` takes), description, logical
    /// size, scale. The first call starts listing them, so it's empty
    /// until the compositor sends them; a frame is built at each change
    /// (one added, removed or changed). Null where the platform can't say
    /// (X11 without RandR 1.3). Wayland: wl_output, logical sizes from
    /// xdg-output where offered; `primary` null. X11 (#958): RandR's lit
    /// CRTCs, each its first output's name, no description, logical
    /// sizes at the monitor's scale (`Xft.dpi`'s when set), `primary`
    /// from GetOutputPrimary. Out of memory: none listed this frame.
    pub fn outputs(f: *Frame) ?[]const platform_frame.Output {
        f.outputs_asked = true;
        if (f.windows) |ws| ws.outputs_want = true;
        const window = f.outputs_window orelse return null;
        if (f.outputs_list == null) f.outputs_list = f.outputs_read(window, f.arena) catch &.{};
        return f.outputs_list;
    }

    /// #1040: asks a launch token for another process the app is about to
    /// start, so the window it opens comes to the front: answered in a
    /// later frame's `launch_tokens` by the id returned (null: more than
    /// `launch.max_pending` waiting). Put `token.text()` in the child's
    /// environment as `token.kind.env()` names (`XDG_ACTIVATION_TOKEN`
    /// on Wayland, `DESKTOP_STARTUP_ID` on X11; `Sources.SpawnOptions`
    /// passes an environment). A platform without them answers none.
    pub fn launchToken(f: *Frame) ?u32 {
        const ws = f.windows orelse return null;
        if (ws.launch_asked_n + ws.launch_answers.len + ws.launch_inflight >= launch.max_pending) return null;
        const req = ws.launch_next;
        ws.launch_next +%= 1;
        if (ws.launch_next == 0) ws.launch_next = 1;
        ws.launch_asked[ws.launch_asked_n] = req;
        ws.launch_asked_n += 1;
        return req;
    }

    /// Asks the system to bring window `which` to the front and focus it
    /// (#564; Wayland: xdg-activation with the latest input's serial),
    /// after this frame. Without a recent input the compositor may only
    /// mark it as wanting attention: it decides. Nothing for a window not
    /// open.
    pub fn raiseWindow(f: *Frame, which: WindowId) void {
        const ws = f.windows orelse return;
        if (!ws.isOpen(which)) return;
        if (which == .main) ws.raise_main = true else if (ws.find(which)) |x| {
            x.raise_now = true;
        } else for (ws.queued.items) |*q| if (q.id == which) {
            q.raise = true; // raised once it opens
        };
    }

    /// Whether this frame's window hears what is no window's own (timers,
    /// posts, portal answers): the main one, or once it closed the first
    /// still open (`Windows.hearer`).
    pub fn hears(f: *const Frame) bool {
        const ws = f.windows orelse return f.window_id == .main;
        return f.window_id == ws.hearer();
    }

    /// Closes window `id`: this frame's own as `closeWindow`; another on
    /// the next turn, with no last frame; the main one as the others
    /// (#563).
    pub fn closeWindowOf(f: *Frame, which: WindowId) void {
        if (which == f.window_id) return f.closeWindow();
        if (f.windows) |ws| ws.close(which);
    }

    /// Starts focus group `group`: the focusable widgets built until
    /// `endFocusGroup` are one Tab stop, and the arrow keys move between
    /// them (see `focus_group`). Its semantic node (`opts.role`) holds
    /// theirs. One group at a time.
    pub fn beginFocusGroup(f: *Frame, group: Id, opts: focus_group.Options) error{OutOfMemory}!void {
        return focus_group.begin(f, group, opts);
    }

    /// Ends the group `beginFocusGroup` started.
    pub fn endFocusGroup(f: *Frame) void {
        focus_group.end(f);
    }

    /// Says `member` is the open group's chosen one (the checked radio):
    /// Tab lands on it. Nothing without an open group.
    pub fn focusGroupCurrent(f: *Frame, member: Id) void {
        if (f.focus_group) |*g| if (member != .none) {
            g.current = member;
        };
    }

    /// Whether the arrow keys moved focus to `member` of the open group
    /// this frame: a radio takes that as a choice, a toolbar button
    /// doesn't.
    pub fn focusMovedTo(f: *const Frame, member: Id) bool {
        const g = f.focus_group orelse return false;
        return member != .none and g.moved == member;
    }

    /// Fires the action named `name` (`Action.name`): a menu item, a
    /// palette row or any widget the app builds ran it. The app hears it
    /// from `action.dispatch`, with the other ways it can come. Borrows
    /// `name` for the frame.
    pub fn fire(f: *Frame, name: []const u8) error{OutOfMemory}!void {
        try f.fired.append(f.arena, name);
    }

    /// The value asked for `widget` this frame, by a screen reader
    /// setting it (AT-SPI's Value): a widget holding a value in a range
    /// takes it as if the user had set it (clamped, snapped, reported as
    /// changed). Null when none was asked.
    pub fn requestedValue(f: *const Frame, widget: Id) ?f64 {
        return if (widget == .none) null else f.value_requests.get(widget);
    }

    /// Appends a draw command to the frame's list (the current layer's).
    pub fn draw(f: *Frame, c: DrawList.Command) error{OutOfMemory}!void {
        var cmd = c;
        // #1158: a path's gradient stops and dashes, small and often built
        // on the caller's stack, copied into the frame: the list borrows
        // what it's given until it's rendered, and a dangling slice drew
        // nothing, silently. Its segments stay borrowed (they can be large).
        if (cmd == .path) try f.ownSmall(&cmd.path);
        if (builtin.mode == .debug and cmd == .path) {
            // #1141: what it still borrows, on the caller's stack, is gone
            // once the caller returns: the render reads garbage.
            if (onStack(cmd.path.segments.ptr)) f.devWarn(.stack_borrow, 0x5e9, "", "a path's segments", .{});
        }
        try f.list.add(f.arena, cmd);
        switch (c) {
            .push_clip => |r| try f.clips.append(f.arena, if (f.clip()) |outer| cut(outer, r) else r),
            .pop_clip => if (f.clip() != null) {
                _ = f.clips.pop();
            },
            else => {},
        }
    }

    /// #1141: two nodes of one id in the frame: one widget built twice
    /// with the same `@src()` and key (a loop without a key), whose state,
    /// focus and screen reader path the two then share.
    fn checkIds(f: *Frame) void {
        if (f.dev == null) return;
        var seen: std.AutoHashMapUnmanaged(Id, void) = .empty;
        for (f.semantics.nodes.items) |n| {
            if (n.id == .none) continue;
            const got = seen.getOrPut(f.arena, n.id) catch return;
            if (got.found_existing) f.devWarn(.duplicate_id, @backingInt(n.id), n.label, "a {t}", .{n.role});
        }
    }

    /// #1139: every pointer motion of the frame that went to `widget`
    /// (held, else under the pointer), in the window's pixels, in order:
    /// a canvas drawing with them all, not the frame's last place.
    pub fn samples(f: *const Frame, widget: Id) error{OutOfMemory}![]const Event.Point {
        var out: std.ArrayList(Event.Point) = .empty;
        if (widget == .none or f.targets.len != f.events.len) return out.items;
        for (f.events, f.targets) |e, t| if (e == .pointer_motion and t == widget) try out.append(f.arena, .{ .x = e.pointer_motion.x, .y = e.pointer_motion.y });
        return out.items;
    }

    /// #1141: a development check's message, once per `key` a run, in
    /// Debug builds only (`core`, warn): what the type system can't see,
    /// worded to say the fix. Nothing in other builds.
    pub fn devWarn(f: *Frame, code: diagnostic.Code, key: u64, node: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (builtin.mode != .debug) return;
        const d = f.dev orelse return;
        var k: [8]u8 = undefined;
        std.mem.writeInt(u64, &k, key ^ @backingInt(code), .little);
        if (!d.warned.first(&k)) return;
        d.count.* += 1;
        var buf: [diagnostic.Recent.max_text]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        // #1140: one record, a line in the log, kept for tools.
        const dg: diagnostic.Diagnostic = .{ .code = code, .message = message, .where = .{ .node = node, .window = @backingInt(f.window_id) } };
        d.recent.add(dg);
        log.warn("{f}", .{dg});
    }

    /// Slices a path command borrows, at most this long, copied by `draw`.
    pub const max_copied = 64;

    fn ownSmall(f: *Frame, p: *vpath.Path) error{OutOfMemory}!void {
        switch (p.paint) {
            .solid => {},
            inline .linear, .radial, .conic => |*g| if (g.gradient.stops.len <= max_copied) {
                g.gradient.stops = try f.arena.dupe(vpath.Stop, g.gradient.stops);
            },
        }
        if (p.stroke) |*st| if (st.dashes.len <= max_copied) {
            st.dashes = try f.arena.dupe(f32, st.dashes);
        };
    }

    /// From here until `popInputClip`, widgets take the pointer only
    /// inside `r` (and the input clips around it): a scroll view's
    /// viewport, so what's scrolled under a fixed header or out of sight
    /// takes no click, and a screen reader's hit test finds only what's
    /// shown (`Node.shown`). Keys and Tab still reach a widget scrolled
    /// out: a scroll view brings it into view where it does so itself
    /// (the About dialog's pages).
    ///
    /// The cut is made at `popInputClip`, so a widget between them still
    /// sees its own whole region (a scroll view bringing the focused
    /// control into view reads it).
    pub fn pushInputClip(f: *Frame, r: DrawList.Rect) error{OutOfMemory}!void {
        try f.input_clips.append(f.arena, .{
            .rect = r,
            .regions_from = if (f.input) |in| in.next.items.len else 0,
            .nodes_from = f.semantics.nodes.items.len,
            .layer = f.currentLayer(),
        });
    }

    /// Ends what `pushInputClip` began: the regions added since cut to
    /// it (wholly outside: empty, a Tab stop still, no pointer), and the
    /// nodes described since in its layer given their shown part
    /// (`Node.shown`; a popup's nodes, in a layer of their own, aren't).
    pub fn popInputClip(f: *Frame) void {
        const from = if (f.open_layers.items.len > 0) f.open_layers.items[f.open_layers.items.len - 1].input_clips_from else 0;
        if (f.input_clips.items.len <= from) return;
        const c = f.input_clips.pop().?;
        if (f.input) |in| for (in.next.items[@min(c.regions_from, in.next.items.len)..]) |*r| {
            // #954: one drawn through a transform is cut where it's drawn.
            if (r.inverse != null) {
                r.clip = cut(c.rect, r.clip orelse c.rect);
            } else r.rect = cut(c.rect, r.rect);
        };
        for (f.semantics.nodes.items[@min(c.nodes_from, f.semantics.nodes.items.len)..]) |*n| {
            if (n.layer == c.layer) n.shown = cut(c.rect, n.shown orelse n.bounds);
        }
    }

    /// A `pushInputClip` not popped yet.
    pub const InputClip = struct { rect: DrawList.Rect, regions_from: usize, nodes_from: usize, layer: u32 };

    /// #954: from here until `popTransform`, what's drawn goes through
    /// `t` (`zui.transform.matrixAt` makes one from a `Style.Transform` and a
    /// widget's rect): drawn moved, scaled, turned or sheared, its layout
    /// unchanged (a transform is paint only, as CSS's). The widgets built
    /// between are hit where they're drawn (the pointer through `t`'s
    /// inverse) and their nodes' bounds are the box they're drawn in.
    /// Nest them as anything else; popups opened inside aren't turned.
    pub fn pushTransform(f: *Frame, t: Transform2D) error{OutOfMemory}!void {
        try f.transforms.append(f.arena, .{
            .t = t,
            .composed = if (f.openTransform()) |outer| t.then(outer) else t,
            .at = f.list.commands.items.len,
            .regions_from = if (f.input) |in| in.next.items.len else 0,
            .nodes_from = f.semantics.nodes.items.len,
            .layer = f.currentLayer(),
        });
        errdefer _ = f.transforms.pop();
        // What's drawn inside is in its own space: nothing culled by the
        // window's clips there.
        try f.clips.append(f.arena, everywhere);
        errdefer _ = f.clips.pop();
        try f.draw(.{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .transform = t } });
    }

    const everywhere: DrawList.Rect = .{ .x = -1e9, .y = -1e9, .w = 2e9, .h = 2e9 };

    /// Ends what `pushTransform` began: its group's bounds set to all it
    /// draws through it, the regions and nodes built since placed where
    /// they're drawn. Through a transform that can't be drawn through
    /// (`transform.usable`: not finite, flat, stretching past
    /// `max_stretch`), nothing inside draws, takes the pointer or has a
    /// box; its widgets are still Tab stops.
    pub fn popTransform(f: *Frame) error{OutOfMemory}!void {
        const o = f.transforms.pop() orelse return;
        _ = f.clips.pop();
        try f.draw(.pop_group);
        // Drawn through only when it and all of them together are (as
        // the renderer draws, `transform.flatten`).
        const ok = subtree.usable(o.t) and subtree.usable(o.composed);
        const cmds = f.list.commands.items;
        if (o.layer == f.currentLayer() and o.at < cmds.len and cmds[o.at] == .push_group) {
            const fonts = if (f.glyphs) |g| g.fonts.items else &.{};
            cmds[o.at].push_group.bounds = if (ok) subtree.groupBounds(o.t, cmds[o.at + 1 .. cmds.len - 1], fonts) else .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        }
        // Nodes drawn wholly outside the clip around it are clipped.
        const outer = f.clip();
        // Through all the transforms open around it in its layer, once.
        const least = subtree.leastStretch(o.composed);
        const inv = if (ok) o.t.inverse() else null;
        if (f.input) |in| for (in.next.items[@min(o.regions_from, in.next.items.len)..]) |*r| {
            if (inv) |i| {
                r.inverse = if (r.inverse) |e| i.then(e) else i;
                if (r.clip) |c| r.clip = subtree.rectThrough(o.t, c);
            } else {
                r.rect.w = 0;
                r.rect.h = 0;
                r.inverse = null;
                r.clip = null;
            }
        };
        for (f.semantics.nodes.items[@min(o.nodes_from, f.semantics.nodes.items.len)..]) |*n| {
            if (n.layer != o.layer) continue;
            if (!ok) {
                n.bounds.w = 0;
                n.bounds.h = 0;
                if (n.shown) |*sh| sh.* = n.bounds;
                n.target = .{ 0, 0 };
                n.state.clipped = true;
                continue;
            }
            // An inner transform's pop gave it its target through all of them.
            if (n.target == null) n.target = .{ n.bounds.w * least, n.bounds.h * least };
            n.bounds = subtree.rectThrough(o.t, n.bounds);
            if (n.shown) |sh| n.shown = subtree.rectThrough(o.t, sh);
            if (outer) |c| if (!overlaps(c, n.bounds)) {
                n.state.clipped = true;
            };
        }
    }

    /// A `pushTransform` not popped yet: where its group starts, and the
    /// regions and nodes since.
    /// `composed`: it and those open around it in its layer, from its
    /// space to the layer's pixels.
    pub const OpenTransform = struct { t: Transform2D, composed: Transform2D, at: usize, regions_from: usize, nodes_from: usize, layer: u32 };

    /// #954: from the space widgets are built in now to their layer's
    /// pixels: the transforms open in the current layer, all together;
    /// null when none is.
    pub fn openTransform(f: *const Frame) ?Transform2D {
        const open = f.transforms.items;
        if (open.len == 0 or open[open.len - 1].layer != f.currentLayer()) return null;
        return open[open.len - 1].composed;
    }

    /// #954: `r` (where something is laid out now) as drawn: the box
    /// holding it through the transforms open in the current layer. A
    /// popup's anchor, a tooltip's widget.
    pub fn drawnRect(f: *const Frame, r: DrawList.Rect) DrawList.Rect {
        const t = f.openTransform() orelse return r;
        return subtree.rectThrough(t, r);
    }

    /// Review of #997: `p`, a point in the layer's pixels (an event's,
    /// `pointer`), in the space widgets are built in now: through the
    /// inverses of the transforms open in the current layer that move
    /// input (a state's, drawn only, doesn't). Null under one that
    /// can't be drawn through (`transform.usable`): nothing there takes
    /// the pointer. Where a widget works out a place from the pointer
    /// (a caret, a row, a drop's gap).
    pub fn layoutPoint(f: *const Frame, p: Event.Point) ?Event.Point {
        const layer = f.currentLayer();
        var q: DrawList.Point = .{ .x = p.x, .y = p.y };
        for (f.transforms.items) |o| {
            if (o.layer != layer or o.regions_from == std.math.maxInt(usize)) continue;
            if (!subtree.usable(o.t) or !subtree.usable(o.composed)) return null;
            q = (o.t.inverse() orelse return null).apply(q);
        }
        return .{ .x = q.x, .y = q.y };
    }

    /// #954 test helper: a frame with a button at `r` built through `t`
    /// (its rect drawn too, a node described), after `events`.
    fn transformedButton(ui: *Ui, r: DrawList.Rect, t: Transform2D, events: []const event.Event) !struct { clicked: bool, group: DrawList.Rect, node: DrawList.Rect } {
        for (events) |e| ui.addEvent(e);
        var f = try ui.begin(200, 100, 1);
        try f.pushTransform(t);
        const w = f.id(@src(), 0);
        const got = try f.interact(w, r, .{ .click = true, .focus = true });
        try f.draw(.{ .rect = .{ .bounds = r, .color = .hex(0xffffff) } });
        try f.describe(.{ .id = w, .role = .button, .label = "OK", .bounds = r });
        try f.popTransform();
        try f.end();
        var group: ?DrawList.Rect = null;
        for (f.list.commands.items) |c| if (c == .push_group) {
            group = c.push_group.bounds;
        };
        return .{ .clicked = got.clicked, .group = group.?, .node = f.semantics.nodes.items[0].bounds };
    }

    fn clickAt954(x: f32, y: f32) [3]event.Event {
        return .{ .{ .pointer_motion = .{ .x = x, .y = y } }, .{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } }, .{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } } };
    }

    fn expectRect954(want: DrawList.Rect, got: DrawList.Rect, tol: f32) !void {
        try std.testing.expectApproxEqAbs(want.x, got.x, tol);
        try std.testing.expectApproxEqAbs(want.y, got.y, tol);
        try std.testing.expectApproxEqAbs(want.w, got.w, tol);
        try std.testing.expectApproxEqAbs(want.h, got.h, tol);
    }

    test "#954: a button built scaled about its middle is hit where it's drawn; its group and its node hold the drawn box" {
        var ui = Ui.init(std.testing.allocator);
        defer ui.deinit();
        const r: DrawList.Rect = .{ .x = 50, .y = 20, .w = 40, .h = 20 };
        const grown = subtree.matrixAt(.{ .scale = .{ 1.5, 1.5 } }, r, 1); // 40..100 × 15..45
        _ = try transformedButton(&ui, r, grown, &.{});
        var got = try transformedButton(&ui, r, grown, &clickAt954(42, 17));
        try std.testing.expect(got.clicked);
        try expectRect954(.{ .x = 40, .y = 15, .w = 60, .h = 30 }, got.node, 0.01);
        try std.testing.expect(got.group.x <= 40 and got.group.y <= 15 and got.group.x + got.group.w >= 100 and got.group.y + got.group.h >= 45);
        try std.testing.expect(got.group.x >= 38 and got.group.x + got.group.w <= 102);
        // Shrunk to half (60..80 × 25..35): its laid-out corner misses.
        const shrunk = subtree.matrixAt(.{ .scale = .{ 0.5, 0.5 } }, r, 1);
        _ = try transformedButton(&ui, r, shrunk, &.{});
        got = try transformedButton(&ui, r, shrunk, &clickAt954(52, 22));
        try std.testing.expect(!got.clicked);
        got = try transformedButton(&ui, r, shrunk, &clickAt954(62, 27));
        try std.testing.expect(got.clicked);
        // Turned a quarter about its middle: 20 wide, 40 tall.
        got = try transformedButton(&ui, r, subtree.matrixAt(.{ .rotate = 90 }, r, 1), &.{});
        try expectRect954(.{ .x = 60, .y = 10, .w = 20, .h = 40 }, got.node, 0.01);
        got = try transformedButton(&ui, r, subtree.matrixAt(.{ .rotate = 90 }, r, 1), &clickAt954(70, 12));
        try std.testing.expect(got.clicked);
    }

    test "review of #997: a node's target size is its sides through the transforms composed, not each one's least in turn" {
        var ui = Ui.init(std.testing.allocator);
        defer ui.deinit();
        var f = try ui.begin(200, 100, 1);
        try f.pushTransform(.scaling(0.5, 2));
        try f.pushTransform(.scaling(2, 0.5)); // together: none
        try f.describe(.{ .id = f.id(@src(), 0), .role = .button, .label = "OK", .bounds = .{ .x = 0, .y = 0, .w = 48, .h = 48 } });
        try f.popTransform();
        try f.popTransform();
        const t = f.semantics.nodes.items[0].target.?;
        try f.end();
        try std.testing.expectApproxEqAbs(48, t[0], 0.01);
        try std.testing.expectApproxEqAbs(48, t[1], 0.01);
    }

    test "#954: built through a transform that can't be drawn through: no pointer, no box, nothing drawn; still a Tab stop" {
        var ui = Ui.init(std.testing.allocator);
        defer ui.deinit();
        const r: DrawList.Rect = .{ .x = 50, .y = 20, .w = 40, .h = 20 };
        for ([_]Transform2D{ .{ .a = std.math.nan(f32) }, .scaling(0, 0), .scaling(1e30, 1e30), .{ .e = std.math.inf(f32) } }) |t| {
            _ = try transformedButton(&ui, r, t, &.{});
            const got = try transformedButton(&ui, r, t, &clickAt954(70, 30));
            try std.testing.expect(!got.clicked);
            try std.testing.expectEqual(0, got.node.w * got.node.h);
            try std.testing.expectEqual(0, got.group.w * got.group.h);
            try std.testing.expect(ui.input.next.items[0].sense.focus and ui.input.next.items[0].tab_stop);
        }
    }

    test "#954: an input clip around a transform cuts where it's drawn; one inside cuts where it's laid out" {
        var ui = Ui.init(std.testing.allocator);
        defer ui.deinit();
        const r: DrawList.Rect = .{ .x = 50, .y = 20, .w = 40, .h = 20 };
        const S = struct {
            fn frame(u: *Ui, rr: DrawList.Rect, inside: bool, events: []const event.Event) !bool {
                for (events) |e| u.addEvent(e);
                var f = try u.begin(200, 100, 1);
                if (!inside) try f.pushInputClip(.{ .x = 0, .y = 0, .w = 45, .h = 100 });
                try f.pushTransform(subtree.matrixAt(.{ .scale = .{ 1.5, 1.5 } }, rr, 1)); // 40..100
                if (inside) try f.pushInputClip(.{ .x = 50, .y = 20, .w = 5, .h = 20 });
                const got = try f.interact(f.id(@src(), 0), rr, .{ .click = true });
                if (inside) f.popInputClip();
                try f.popTransform();
                if (!inside) f.popInputClip();
                try f.end();
                return got.clicked;
            }
        };
        for ([_]bool{ false, true }) |inside| {
            _ = try S.frame(&ui, r, inside, &.{});
            try std.testing.expect(try S.frame(&ui, r, inside, &clickAt954(42, 30)));
            _ = try S.frame(&ui, r, inside, &.{});
            try std.testing.expect(!try S.frame(&ui, r, inside, &clickAt954(70, 30)));
        }
    }

    test "review of #954: a node built through a transform is clipped where it's drawn; through one that can't be drawn through, clipped" {
        var ui = Ui.init(std.testing.allocator);
        defer ui.deinit();
        const r: DrawList.Rect = .{ .x = 10, .y = 20, .w = 40, .h = 20 };
        const S = struct {
            fn clippedIn(u: *Ui, rr: DrawList.Rect, ts: []const Transform2D) !bool {
                var f = try u.begin(200, 100, 1);
                try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 60, .h = 100 } });
                for (ts) |t| try f.pushTransform(t);
                try f.describe(.{ .role = .button, .label = "OK", .bounds = rr });
                for (ts) |_| try f.popTransform();
                try f.draw(.pop_clip);
                try f.end();
                return f.semantics.nodes.items[0].state.clipped;
            }
        };
        // Laid out in the clip, drawn there: not clipped.
        try std.testing.expect(!try S.clippedIn(&ui, r, &.{.translation(5, 0)}));
        // Moved out of it: clipped; so too nested.
        try std.testing.expect(try S.clippedIn(&ui, r, &.{.translation(100, 0)}));
        try std.testing.expect(try S.clippedIn(&ui, r, &.{ .translation(50, 0), .translation(50, 0) }));
        // Through a transform that can't be drawn through: clipped, at
        // any level, and when each level can be but all of them can't.
        try std.testing.expect(try S.clippedIn(&ui, r, &.{.scaling(0, 0)}));
        try std.testing.expect(try S.clippedIn(&ui, r, &.{ .identity, .scaling(0, 0) }));
        const big = Transform2D.scaling(150, 150);
        try std.testing.expect(try S.clippedIn(&ui, r, &.{ big, big }));
        var f = try ui.begin(200, 100, 1);
        try f.pushTransform(big);
        try f.pushTransform(big);
        try f.describe(.{ .role = .button, .label = "OK", .bounds = r });
        try f.popTransform();
        try f.popTransform();
        try f.end();
        try std.testing.expectEqual(0, f.semantics.nodes.items[0].bounds.w);
    }

    test "review of #954: drawnRect takes a rect through the transforms open in its layer" {
        var ui = Ui.init(std.testing.allocator);
        defer ui.deinit();
        var f = try ui.begin(200, 100, 1);
        const r: DrawList.Rect = .{ .x = 10, .y = 20, .w = 40, .h = 20 };
        try std.testing.expectEqual(r, f.drawnRect(r));
        try f.pushTransform(.translation(5, 0));
        try f.pushTransform(.scaling(2, 2));
        try expectRect954(.{ .x = 25, .y = 40, .w = 80, .h = 40 }, f.drawnRect(r), 1e-4);
        try f.popTransform();
        try f.popTransform();
        try f.end();
    }

    test "#954: out of memory pushing and popping transforms leaks nothing" {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
            fn f(gpa: std.mem.Allocator) !void {
                var ui = Ui.init(gpa);
                defer ui.deinit();
                var fr = try ui.begin(200, 100, 1);
                const r: DrawList.Rect = .{ .x = 50, .y = 20, .w = 40, .h = 20 };
                try fr.pushTransform(subtree.matrixAt(.{ .rotate = 30 }, r, 1));
                try fr.pushTransform(subtree.matrixAt(.{ .scale = .{ 2, 2 } }, r, 1));
                _ = try fr.interact(fr.id(@src(), 0), r, .{ .click = true });
                try fr.draw(.{ .rect = .{ .bounds = r, .color = .hex(0xffffff) } });
                try fr.describe(.{ .role = .label, .label = "x", .bounds = r });
                try fr.popTransform();
                try fr.popTransform();
                try fr.end();
            }
        }.f, .{});
    }

    /// The `Node.layer` a node described now is given.
    fn currentLayer(f: *const Frame) u32 {
        if (f.open_layers.items.len == 0) return 0;
        const at = f.open_layers.items[f.open_layers.items.len - 1].index;
        return @as(u32, @backingInt(f.layers.items[at].z)) << 16 | @as(u32, @intCast(@min(at + 1, 0xffff)));
    }

    /// What's drawn now is cut to; null when nothing is (a layer starts
    /// unclipped).
    fn clip(f: *const Frame) ?DrawList.Rect {
        const from = if (f.open_layers.items.len > 0) f.open_layers.items[f.open_layers.items.len - 1].clips_from else 0;
        return if (f.clips.items.len > from) f.clips.items[f.clips.items.len - 1] else null;
    }

    /// Puts `text` on the clipboard. A platform failure is logged, not
    /// returned: copying is never worth stopping the app for.
    /// Where the text went: other apps see it (`published`), only this
    /// window does (`local`), or nowhere (`failed`, logged; also without
    /// a clipboard). Cut deletes only what was published.
    pub fn copy(f: *Frame, text: []const u8) error{OutOfMemory}!Clipboard.Copied {
        const c = f.clipboard orelse return .failed;
        return c.set(c.window, text);
    }

    /// The clipboard's text (in the frame's arena), or null when it has
    /// none, and while another app's text is read in the background: a
    /// `paste` event says it is in (paste again then).
    pub fn paste(f: *Frame) error{OutOfMemory}!?[]const u8 {
        const c = f.clipboard orelse return null;
        return c.read(c.window, f.arena);
    }

    /// Makes `text` the primary selection: text fields call it when the
    /// user selects (never for a password). Failures are logged, as
    /// `copy`'s; where it went, as `copy`.
    pub fn copyPrimary(f: *Frame, text: []const u8) error{OutOfMemory}!Clipboard.Copied {
        const c = f.primary orelse return .failed;
        return c.set(c.window, text);
    }

    /// The primary selection's text (in the frame's arena), as `paste`:
    /// null when there is none and while another app's is read (a
    /// `paste` event says it is in). The clipboard is left as it is.
    pub fn pastePrimary(f: *Frame) error{OutOfMemory}!?[]const u8 {
        const c = f.primary orelse return null;
        return c.read(c.window, f.arena);
    }

    /// Puts the same thing on the clipboard in several formats, so each
    /// app pasting takes the richest it understands: HTML with its plain
    /// text (`zui.clipboard.html`, `.text`), a PNG with its file name.
    /// Where it went, as `copy`; `failed` (logged) for an invalid item
    /// (`zui.clipboard.valid`, at most `max_items`) or a backend without
    /// formats.
    pub fn copyData(f: *Frame, items: []const formats.Item) error{OutOfMemory}!Clipboard.Copied {
        const c = f.clipboard orelse return .failed;
        const set = c.set_data orelse return .failed;
        return set(c.window, items);
    }

    /// The clipboard's data (in the frame's arena) in the first of
    /// `wanted` (MIME types, best first; plain text's names stand for
    /// each other) it has; null when it has none of them, and while
    /// another app's data is read in the background: a `paste` event
    /// says it is in (paste again then, asking the same). Ask for every
    /// type you'd take in one call: one read goes at a time, so asking
    /// for another type waits for the read in progress (null until a
    /// `paste` event, then ask again).
    pub fn pasteData(f: *Frame, wanted: []const []const u8) error{OutOfMemory}!?formats.Data {
        const c = f.clipboard orelse return null;
        const read = c.read_data orelse return null;
        return read(c.window, f.arena, wanted);
    }

    /// Copies `image` as a PNG (`image/png`; written uncompressed by
    /// `render/png.zig`), as `copyData`. An empty image or one over
    /// 64 Mi pixels is `failed`.
    pub fn copyImage(f: *Frame, image: Bitmap) error{OutOfMemory}!Clipboard.Copied {
        const file = png_file.encode(f.arena, image) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.warn("copying an image failed: {t}", .{err});
            return .failed;
        };
        return f.copyData(&.{.{ .mime = formats.png, .data = file }});
    }

    /// The clipboard's image (a PNG, else a JPEG), decoded into the
    /// frame's arena, as `pasteData`: null when there is none and while
    /// it is read. One that doesn't decode, or is over
    /// `Clipboard.max_image_pixels`, is null too (logged at info); the
    /// size is checked before pixels are allocated.
    pub fn pasteImage(f: *Frame) error{OutOfMemory}!?media_png.Image {
        const got = try f.pasteData(&.{ formats.png, formats.jpeg }) orelse return null;
        const decoded = if (std.mem.eql(u8, got.mime, formats.png))
            media_png.decode(f.arena, got.data, .{ .max_pixels = Clipboard.max_image_pixels })
        else
            media_jpeg.decode(f.arena, got.data, .{ .max_pixels = Clipboard.max_image_pixels });
        return decoded catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.info("the clipboard's {s} doesn't paste: {t}", .{ got.mime, err });
            return null;
        };
    }

    /// Opens `uri` in the app the user picked for it (a browser, a mail
    /// app; a `file:` URI as `openFile`) through the desktop's OpenURI
    /// portal. Returns at once with the open's id; how it went (opened,
    /// cancelled, failed) comes in a later frame's `opened`. Only
    /// `http`, `https`, `mailto` and `file` links open (`UnsafeUri`
    /// otherwise: `open_uri.check` says why); `NoPortal` without
    /// `Ui.connectDesktop` or off Linux.
    pub fn openUri(f: *Frame, uri: []const u8) open_uri.Error!u32 {
        if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.NoPortal;
        const d = f.desktop orelse return error.NoPortal;
        return d.openUri(uri);
    }

    /// Starts an HTTP request off the frame thread (`request` is copied)
    /// and returns its id at once; a later frame's `fetched` has the
    /// answer with that id: any status (404 is an answer, not an error;
    /// `Response.ok` for 2xx), or why none came (`zui.net.Error`:
    /// network, TLS, timeout, too large, cancelled, too many redirects,
    /// bad response). Timeouts (on the frame clock) and size limits are
    /// on by default (`Request.timeouts`, `Request.limits`). Refused at
    /// once (nothing sent) as `zui.net.FetchError` says. `Ui.gpa` must be
    /// thread-safe: requests allocate from other threads. With
    /// `request.stream` the body comes as it arrives, in frames'
    /// `chunks`: a chat's reply, an AI completion, a feed. Frames
    /// meanwhile have its progress (`progressOf`: bytes received of
    /// the total when the server said it, bytes of the body sent,
    /// `Progress.sentFraction` for an upload), asked every
    /// `zui.net.progress_ms` while bytes move.
    pub fn fetch(f: *Frame, request: FetchRequest) Net.FetchError!u32 {
        const n = f.net orelse return error.NoIo;
        return n.fetch(request, f.time_ms);
    }

    /// Downloads `url` to `path` off the frame thread, as `fetch` sends
    /// a request, and returns its id at once: the body goes to
    /// `path.part`, synced, checked against `opts.sha256` when given and
    /// renamed to `path`. A later frame's `downloaded` has the answer
    /// (`Saved`: its status, size, SHA-256; `ok` when the file is in
    /// place); frames meanwhile have its progress (`progressOf`), asked
    /// every `zui.net.progress_ms` while it moves. `opts.resumable`
    /// keeps the `.part` of one that fails or is cancelled and asks for
    /// the rest next time. Show its progress with `widgets.progress(f,
    /// rect, p.fraction(), .{ .label = <the file's name> })` and a
    /// Cancel button (`cancel`); when `downloaded` has its answer, say
    /// so in the window, for screen readers too: a `Toasts` message
    /// when it worked, an `infoBar` `.err` when it failed.
    pub fn download(f: *Frame, url: []const u8, path: []const u8, opts: DownloadOptions) Net.FetchError!u32 {
        const n = f.net orelse return error.NoIo;
        return n.download(url, path, opts, f.time_ms);
    }

    /// Starts a sign-in through the system browser (OAuth 2.0 for native
    /// apps, RFC 8252) and returns its id at once: PKCE S256 and a random
    /// `state` always. The browser opens the authorization URL through
    /// the OpenURI portal (a code flow); the redirect comes back to a
    /// loopback listener on `127.0.0.1` (`.flow = .{ .loopback = "/cb" }`,
    /// the default), or as a URI of one of the app's `Ui.url_schemes`
    /// (`.scheme`), which zui takes out of `activations`. The device
    /// grant (`.device`, RFC 8628) needs no browser here: show
    /// `signInOf(id).?.device`'s user code and URL (a selectable label
    /// and a link button; a `status` node so screen readers hear it).
    /// A later frame's `signed_in` has the result: a code flow's code,
    /// verifier and redirect URI to exchange (`Grant.Code.exchangeBody`
    /// sent with `fetch` to the token endpoint), the device flow's
    /// token response body, or why none came (`zui.net.SignIn.Error`:
    /// denied, refused, expired, timed out, the browser failing...).
    /// Pending sign-ins time out (`timeout_ms`, 5 min). A callback for
    /// no pending `state` is dropped. Codes, verifiers and tokens are
    /// never logged; don't log them either.
    pub fn signIn(f: *Frame, opts: SignInOptions) SignIn.StartError!u32 {
        const si = f.sign_in orelse return error.NoIo;
        const n = f.net orelse return error.NoIo;
        if (opts.flow == .device) return si.start(n, f.url_schemes, opts, f.time_ms);
        const d = f.desktop orelse return error.NoPortal;
        const sid = try si.start(n, f.url_schemes, opts, f.time_ms);
        const open_id = d.openUri(si.urlOf(sid)) catch |e| {
            // Heard as the portal failing later would be.
            log.info("sign-in {d}: the browser can't be opened ({t})", .{ sid, e });
            si.browserFailed(n, sid);
            return sid;
        };
        si.setOpen(sid, open_id);
        return sid;
    }

    /// Sign-in `sign_in_id` as this frame began; null once it ended (or never
    /// was).
    pub fn signInOf(f: *const Frame, sign_in_id: u32) ?SignInPending {
        for (f.signing_in) |p| if (p.id == sign_in_id) return p;
        return null;
    }

    /// Ends sign-in `sign_in_id`: a later frame hears `error.Cancelled`.
    pub fn cancelSignIn(f: *Frame, sign_in_id: u32) void {
        if (f.sign_in) |si| if (f.net) |n| si.cancel(n, sign_in_id);
    }

    /// Stores `secret` for `key` (the app's id and an account) in the
    /// desktop's keyring (the Secret Service API: GNOME Keyring,
    /// KWallet, KeePassXC), in its default collection, replacing one
    /// filed under the same key; `label` names it in the keyring's UI
    /// ("Example: alice's token"). Returns the op's id at once; a later
    /// frame's `secrets` answers. A locked keyring is unlocked through
    /// the desktop's prompt (`Dismissed` when the user says no). Refused
    /// at once: `InvalidKey`, `TooLarge`, `Busy` (`zui.secrets` says
    /// why); `NoKeyring` without `Ui.connectDesktop` or off Linux, and
    /// as an answer when no keyring service runs (then tell the user the
    /// secret isn't kept: never write it to a file). Never log a secret.
    pub fn storeSecret(f: *Frame, key: secrets.Key, secret: []const u8, label: []const u8) secrets.StartError!u32 {
        if (builtin.os.tag != .linux) return error.NoKeyring;
        const d = f.desktop orelse return error.NoKeyring;
        return d.storeSecret(key, secret, label);
    }

    /// Looks up `key`'s secret in the desktop's keyring; a later frame's
    /// `secrets` has it (null when none is stored), its bytes valid for
    /// that frame only. As `storeSecret`.
    pub fn lookUpSecret(f: *Frame, key: secrets.Key) secrets.StartError!u32 {
        if (builtin.os.tag != .linux) return error.NoKeyring;
        const d = f.desktop orelse return error.NoKeyring;
        return d.lookUpSecret(key);
    }

    /// Deletes `key`'s secret from the desktop's keyring (signing out);
    /// none stored is no error. As `storeSecret`.
    pub fn deleteSecret(f: *Frame, key: secrets.Key) secrets.StartError!u32 {
        if (builtin.os.tag != .linux) return error.NoKeyring;
        const d = f.desktop orelse return error.NoKeyring;
        return d.deleteSecret(key);
    }

    /// Request `request_id`'s progress (a `fetch`'s or a `download`'s) as this
    /// frame began; null when it isn't in flight (not started, or
    /// answered).
    pub fn progressOf(f: *const Frame, request_id: u32) ?Net.Progress {
        for (f.transfers) |p| if (p.id == request_id) return p;
        return null;
    }

    /// Ends request `id` (`fetch`), its body too: a later frame hears it
    /// as `error.Cancelled`, even if its answer had already come. An id
    /// already heard does nothing. Downloads too (`download`), except
    /// one whose file is already in place.
    pub fn cancel(f: *Frame, request_id: u32) void {
        if (f.net) |n| n.cancel(request_id);
    }

    /// Listens to Server-Sent Events at `opts.url` off the frame thread
    /// and returns its id at once: what comes is in later frames'
    /// `server_events`. Lost connections are made again with the last
    /// event ID, after the server's reconnection time (failures backing
    /// off), until the server closes it or `unlisten`. As `fetch`, `Ui.gpa`
    /// must be thread-safe.
    pub fn listen(f: *Frame, opts: Listen) Net.FetchError!u32 {
        const n = f.net orelse return error.NoIo;
        return n.listen(opts, f.time_ms);
    }

    /// Opens a WebSocket to `opts.url` (`ws:` or `wss:`) off the frame
    /// thread and returns its id at once: its open, messages and close
    /// come in later frames' `socket_events`. As `fetch`, `Ui.gpa` must
    /// be thread-safe.
    pub fn socket(f: *Frame, opts: SocketOptions) Net.sockets.OpenError!u32 {
        const n = f.net orelse return error.NoIo;
        return Net.sockets.open(n, opts, f.time_ms);
    }

    /// Sends a message on open socket `socket_id`: text is checked as
    /// UTF-8.
    pub fn sendSocket(f: *Frame, socket_id: u32, kind: Net.sockets.Message, bytes: []const u8) Net.sockets.SendError!void {
        const n = f.net orelse return error.NotOpen;
        return Net.sockets.send(n, socket_id, kind, bytes);
    }

    /// Closes socket `socket_id` with `code` (1000: done) and a reason;
    /// its `closed` event follows once the server answers, or after
    /// `SocketOptions.close_ms`.
    pub fn closeSocket(f: *Frame, socket_id: u32, code: u16, reason: []const u8) void {
        if (f.net) |n| Net.sockets.close(n, socket_id, code, reason, f.time_ms);
    }

    /// Ends listen `listen_id`: none of its events after this frame.
    pub fn unlisten(f: *Frame, listen_id: u32) void {
        if (f.net) |n| n.unlisten(listen_id);
    }

    /// Opens the file at `path` in the app the user picked for its type;
    /// as `openUri`. `CantOpenFile` when it can't be opened here.
    pub fn openFile(f: *Frame, path: []const u8) open_uri.Error!u32 {
        if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.NoPortal;
        const d = f.desktop orelse return error.NoPortal;
        return d.openFile(path);
    }

    /// Shows the folder holding `path` in the file manager, `path`
    /// selected ("show in folder"); as `openFile`.
    pub fn openDirectory(f: *Frame, path: []const u8) open_uri.Error!u32 {
        if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.NoPortal;
        const d = f.desktop orelse return error.NoPortal;
        return d.openDirectory(path);
    }

    /// Shows the desktop's own file dialog (GTK's, KDE's) through the
    /// FileChooser portal: `.open` existing files (several with
    /// `multiple`), `.save` a path to write, `.folder` folders. Returns at
    /// once with the dialog's id; a later frame's `chosen` has the
    /// absolute paths (or cancelled, failed). `InvalidOptions` when a
    /// string isn't UTF-8 without NULs or `current_folder` isn't absolute
    /// (nothing sent); `NoPortal` without `Ui.connectDesktop` or off Linux.
    pub fn chooseFile(f: *Frame, mode: FileChooserMode, options: FileChooser) file_chooser.Error!u32 {
        if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.NoPortal;
        const d = f.desktop orelse return error.NoPortal;
        return d.chooseFile(mode, options);
    }

    /// The file dialog (`chooseFile`) for one picture or document
    /// `zui.media` reads (#883): filtered to its formats unless `options`
    /// has filters of its own, one file (`multiple` ignored). The file
    /// chosen is added to `Ui.assets` as `name` (`Assets.addFile`,
    /// replacing one by that name) before the frame that hears it, whose
    /// `chosen` has the answer by the id returned, as `chooseFile`'s;
    /// `asset(name)` then gives it, loading or failed (`Assets.Failure`:
    /// a file that isn't one it reads is `Unsupported`). Errors as
    /// `chooseFile`'s.
    pub fn openMedia(f: *Frame, name: []const u8, options: FileChooser) file_chooser.Error!u32 {
        const a = f.assets orelse return error.NoPortal;
        var opts = options;
        opts.multiple = false;
        if (opts.filters.len == 0) opts.filters = &media_filters;
        try a.opens.ensureUnusedCapacity(a.gpa, 1);
        const owned = try a.gpa.dupe(u8, name);
        errdefer a.gpa.free(owned);
        const dialog = try f.chooseFile(.open, opts);
        a.opens.appendAssumeCapacity(.{ .id = dialog, .name = owned });
        return dialog;
    }

    /// A drop target over `rect` for a picture or document (#883): a
    /// file (`text/uri-list`: its first local file, `Assets.addFile`) or
    /// an image's data (`media_drops`: PNG and JPEG from other apps, any
    /// of them from the app's own drags; a copy, `Assets.addCopy`),
    /// added to `Ui.assets` as `name` when dropped here. As
    /// `dropTarget`: the drag while over it, `dropped` the frame it
    /// lands. A drop of no local file adds nothing (logged at info).
    pub fn dropMedia(f: *Frame, rect: DrawList.Rect, name: []const u8) error{OutOfMemory}!?drag.Drop {
        const d = f.dropTarget(rect, &media_drops) orelse return null;
        if (d.dropped) _ = try f.takeMedia(name, d.payload.kind, d.payload.data);
        return d;
    }

    /// Pastes a picture or document (#883): a copied file (a file
    /// manager's `text/uri-list`), else an image's data (`media_drops`'
    /// types), added to `Ui.assets` as `name`, as `dropMedia`. True when
    /// one was; false when the clipboard has none, and while another
    /// app's data is read (a `paste` event says it's in: paste again).
    pub fn pasteMedia(f: *Frame, name: []const u8) error{OutOfMemory}!bool {
        const got = try f.pasteData(&media_drops) orelse return false;
        return f.takeMedia(name, got.mime, got.data);
    }

    /// `data` of MIME `kind` (`media_drops`) as asset `name`: a URI
    /// list's first local file, else the bytes copied. False when it
    /// names no local file.
    fn takeMedia(f: *Frame, name: []const u8, kind: []const u8, data: []const u8) error{OutOfMemory}!bool {
        const a = f.assets orelse return false;
        if (!std.mem.eql(u8, kind, drag.Drags.uri_kind)) {
            try a.addCopy(name, data);
            return true;
        }
        var it = drag.uris(data);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        while (it.next(&buf) catch unreachable) |u| if (u.path) |path| {
            try a.addFile(name, path);
            return true;
        };
        log.info("a drop or paste named no local file", .{});
        return false;
    }

    /// Whether a color can be picked from the screen (`pickColor`): the
    /// desktop's Screenshot portal is there and new enough. The first
    /// call asks it (false until it answers; its answer brings a frame).
    /// False without `Ui.connectDesktop`, off Linux, and in windows but
    /// the main one, whose frames alone hear the picks.
    // ponytail: picks are heard by the main window's frames, as other
    // portal answers are; routing them to the window that asked would
    // let other windows pick too.
    pub fn canPickColor(f: *Frame) error{OutOfMemory}!bool {
        if (builtin.os.tag != .linux or !f.hears()) return false;
        const d = f.desktop orelse return false;
        return d.canPickColor();
    }

    /// Lets the user pick a color from anywhere on screen with the
    /// desktop's own eyedropper (the Screenshot portal's `PickColor`).
    /// Returns at once with the pick's id; a later frame's
    /// `picked_colors` has the color (opaque), or cancelled, failed.
    /// `NoPortal` without `Ui.connectDesktop`, off Linux or in a window
    /// but the main one (`canPickColor`).
    pub fn pickColor(f: *Frame) error{ OutOfMemory, NoPortal }!u32 {
        if (builtin.os.tag != .linux or !f.hears()) return error.NoPortal;
        const d = f.desktop orelse return error.NoPortal;
        return d.pickColor();
    }

    /// Shows the desktop's print dialog (GTK's, KDE's) through the Print
    /// portal. Returns at once with the dialog's id; a later frame's
    /// `print_setups` has what the user chose (or cancelled, failed):
    /// draw the pages at its `page_setup.pageSize()` (`beginPage`) and
    /// send them with `printPages`. `InvalidOptions` when a string isn't
    /// UTF-8 without NULs (nothing sent); `NoPortal` without
    /// `Ui.connectDesktop` or off Linux and Windows (#1063: Windows'
    /// print dialog, the pages drawn on its printer).
    pub fn print(f: *Frame, options: PrintOptions) print_portal.Error!u32 {
        if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.NoPortal; // #1063: Windows' own dialog
        const d = f.desktop orelse return error.NoPortal;
        return d.preparePrint(options);
    }

    /// Prints `pages` (`beginPage`'s) as one PDF through the Print
    /// portal, with the `token` of a print dialog's answer
    /// (`PrintSetup.token`: printed as the user chose there, without
    /// asking again), or null to let the portal ask. Returns at once with
    /// the job's id; a later frame's `printed` says how it went.
    /// `InvalidOptions` with no pages (nothing written); `NoPortal`
    /// without `Ui.connectDesktop`, off Linux, the bus gone or where it
    /// can't pass files (asked before the PDF is written).
    // ponytail: the PDF is written on the frame's thread; a long
    // document stalls a frame, so move it to `io` if they get long.
    // Every page goes: the printer applies the ranges, copies and
    // layout the user chose.
    pub fn printPages(f: *Frame, token: ?u32, title: []const u8, pages: []const pdf_writer.Page) PrintError!u32 {
        if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.NoPortal;
        const d = f.desktop orelse return error.NoPortal;
        const glyphs = f.glyphs orelse return error.NoPortal;
        if (pages.len == 0) return error.InvalidOptions;
        if (!d.canPrint()) return error.NoPortal; // before the PDF is made
        var out: std.Io.Writer.Allocating = .init(d.gpa);
        defer out.deinit();
        try pdf_writer.write(d.gpa, &out.writer, pages, glyphs, .{});
        return d.printPdf(title, token, true, out.written());
    }

    /// Shows the desktop's save dialog for a PDF (#813): `chooseFile`'s
    /// `.save` with a "PDF" filter (`*.pdf`, `application/pdf`) first,
    /// before `options`' own, and "Untitled.pdf" suggested unless
    /// `current_name` says otherwise. Returns the dialog's id; the frame
    /// whose `chosen` has it, chosen, writes the pages there with
    /// `savePdf`: the path as the portal chose it, a name typed without
    /// ".pdf" kept so (GTK's dialog doesn't add it, and the user
    /// confirmed that name, an overwrite included: never save beside it
    /// under a name they didn't see). Errors as `chooseFile`'s.
    pub fn exportPdf(f: *Frame, options: FileChooser) file_chooser.Error!u32 {
        var opts = options;
        if (opts.current_name.len == 0) opts.current_name = "Untitled.pdf";
        const filters = try f.arena.alloc(file_chooser.Filter, 1 + options.filters.len);
        filters[0] = pdf_filter;
        @memcpy(filters[1..], options.filters);
        opts.filters = filters;
        return f.chooseFile(.save, opts);
    }

    const pdf_filter: file_chooser.Filter = .{ .name = "PDF", .globs = &.{"*.pdf"}, .mimes = &.{"application/pdf"} };

    /// Writes `pages` (`beginPage`'s) as a PDF file at `path` (an
    /// `exportPdf` dialog's choice), atomically (`pdf_writer.save`):
    /// on failure the file there is as it was; a symlink there is
    /// followed, the file it names replaced keeping its mode. On the frame's thread,
    /// through `io`; `NoIo` outside `Ui.run`, `InvalidOptions` for no
    /// pages.
    // ponytail: written on the frame's thread, as `printPages`; a long
    // document stalls a frame.
    pub fn savePdf(f: *Frame, path: []const u8, pages: []const pdf_writer.Page, options: pdf_writer.Options) SavePdfError!void {
        if (pages.len == 0) return error.InvalidOptions; // no reader takes a PDF of no pages
        const io = f.io orelse return error.NoIo;
        const glyphs = f.glyphs orelse return error.NoIo;
        return pdf_writer.save(io, glyphs.gpa, path, pages, glyphs, options); // Ui's allocator: the document needn't outlive the call
    }

    /// Starts a page to print, `width` × `height` pixels at 96 to the
    /// inch (`print_portal.PageSetup.pageSize`): what is drawn until
    /// `PageView.end` goes on the page, not the window, at scale 1, its
    /// client area the whole page, in the light theme (its high contrast
    /// in high contrast), motion cut. Widgets built on it take no input,
    /// move no focus, leave no input regions, Tab stops or semantic nodes
    /// behind, ask no frames, and have ids (and so state) of their own
    /// under the page's; its layers (a dialog, toasts) are drawn on it.
    /// One page at a time. Give it up with `PageView.cancel` (an
    /// `errdefer`) when building it fails.
    pub fn beginPage(f: *Frame, width: f32, height: f32) error{OutOfMemory}!PageView {
        std.debug.assert(f.page_nodes == null); // one page at a time
        var v: PageView = .{ .f = f, .width = width, .height = height, .saved = .{
            .list = f.list,
            .clips = f.clips,
            .input_clips = f.input_clips,
            .transforms = f.transforms,
            .withins = f.withins,
            .out_of_memory = f.out_of_memory,
            .open_layers = f.open_layers,
            .scale = f.scale,
            .zoom = f.zoom,
            .width = f.width,
            .height = f.height,
            .client = f.client,
            .inert = try f.beginInert(),
            .events = f.events,
            .dialogs = f.dialogs,
            .focus_group = f.focus_group,
            .nodes_from = f.semantics.nodes.items.len,
            .regions_from = if (f.input) |in| in.next.items.len else 0,
            .layers_from = f.layers.items.len,
            .popups_from = f.popups.items.len,
            .open_from = f.semantics.open.items.len,
            .scopes_from = f.scopes.items.len,
            .themes_from = f.themes.items.len,
            .theme = .{ f.theme, f.theme_source, f.theme_made },
            .popup_native = f.popup_native,
            .escape_taken = f.escape_taken,
            .reduced_motion = f.reduced_motion,
            .redraw = f.redraw,
            .redraw_in = f.redraw_in,
            .redraw_at = f.redraw_at,
        } };
        f.list = .{};
        f.clips = .empty;
        f.input_clips = .empty;
        // Review of #997: the window's transforms, cards and a deferred
        // out of memory aren't the page's.
        f.transforms = .empty;
        f.withins = .empty;
        f.out_of_memory = false;
        f.open_layers = .empty;
        // The window's input isn't the page's (a toast's Escape), nor its
        // dialogs (an inner one's end ending theirs) or focus group.
        f.events = &.{};
        f.targets = &.{};
        f.dialogs = .empty;
        f.focus_group = null;
        f.scale = 1;
        f.zoom = 1;
        f.width = width;
        f.height = height;
        f.client = .{ .x = 0, .y = 0, .w = width, .h = height };
        // Its popups on it, not on surfaces of their own; drawn as they
        // end up (a fade's first frame would print faded).
        f.popup_native = false;
        f.reduced_motion = true;
        f.page_nodes = v.saved.nodes_from;
        errdefer v.cancel();
        // Its widgets' ids, and so their state, its own: not the window's.
        try f.pushId(f.id(@src(), f.pages));
        f.pages +%= 1;
        // On paper: dark text on white.
        try f.enterTheme(Theme.light);
        return v;
    }

    /// A page being drawn (`beginPage`).
    pub const PageView = struct {
        f: *Frame,
        width: f32,
        height: f32,
        saved: Saved,

        const Saved = struct {
            list: DrawList,
            clips: std.ArrayList(DrawList.Rect),
            input_clips: std.ArrayList(InputClip),
            transforms: std.ArrayList(OpenTransform),
            withins: std.ArrayList(usize),
            out_of_memory: bool,
            open_layers: std.ArrayList(OpenLayer),
            scale: f32,
            zoom: f32,
            width: f32,
            height: f32,
            client: DrawList.Rect,
            inert: Inert,
            events: []const Event,
            dialogs: std.ArrayList(*anyopaque),
            focus_group: ?focus_group.Open,
            nodes_from: usize,
            regions_from: usize,
            layers_from: usize,
            popups_from: usize,
            open_from: usize,
            scopes_from: usize,
            themes_from: usize,
            theme: [3]?*const Theme,
            popup_native: bool,
            escape_taken: bool,
            reduced_motion: ?bool,
            redraw: bool,
            redraw_in: ?u32,
            redraw_at: ?time.Instant,
        };

        /// Ends the page: the frame draws to the window again. Its layers
        /// (a dialog, toasts, popups built on it) go on the page over its
        /// own commands, as `Frame.end` puts a window's. The page's
        /// commands are in the frame's arena: print them this frame. Out
        /// of memory gives the page up (`cancel`), an end on it that
        /// couldn't fail running out too (`Frame.out_of_memory`).
        pub fn end(v: *PageView) error{OutOfMemory}!pdf_writer.Page {
            const f = v.f;
            errdefer v.cancel();
            if (f.out_of_memory) return error.OutOfMemory;
            std.debug.assert(f.open_layers.items.len == 0); // a pushLayer without popLayer
            const layers = f.layers.items[@min(v.saved.layers_from, f.layers.items.len)..];
            for (std.enums.values(Layer)) |z| for (layers) |layer| if (layer.z == z) {
                try f.list.commands.appendSlice(f.arena, layer.list.commands.items);
            };
            const page: pdf_writer.Page = .{ .commands = f.list.commands.items, .width = v.width, .height = v.height };
            v.cancel();
            return page;
        }

        /// Gives the page up (an `errdefer` after `beginPage`): the frame
        /// is as it was before it, whatever was left open on it.
        pub fn cancel(v: *PageView) void {
            const f = v.f;
            const o = v.saved;
            f.list = o.list;
            f.clips = o.clips;
            f.input_clips = o.input_clips;
            f.transforms = o.transforms;
            f.withins = o.withins;
            f.out_of_memory = o.out_of_memory;
            f.open_layers = o.open_layers;
            f.scale = o.scale;
            f.zoom = o.zoom;
            f.width = o.width;
            f.height = o.height;
            f.client = o.client;
            f.endInert(o.inert);
            f.events = o.events;
            f.dialogs = o.dialogs;
            f.focus_group = o.focus_group;
            cutTo(&f.layers, o.layers_from);
            cutTo(&f.popups, o.popups_from);
            cutTo(&f.semantics.open, o.open_from);
            cutTo(&f.scopes, o.scopes_from);
            cutTo(&f.themes, o.themes_from);
            f.theme = o.theme[0].?;
            f.theme_source = o.theme[1];
            f.theme_made = o.theme[2];
            f.popup_native = o.popup_native;
            f.escape_taken = o.escape_taken;
            f.reduced_motion = o.reduced_motion;
            // Not on screen: no frames for it.
            f.redraw = o.redraw;
            f.redraw_in = o.redraw_in;
            f.redraw_at = o.redraw_at;
            f.page_nodes = null;
            // Not on screen: nothing to read, point at or Tab to.
            cutTo(&f.semantics.nodes, o.nodes_from);
            if (f.input) |in| cutTo(&in.next, o.regions_from);
        }

        fn cutTo(list: anytype, n: usize) void {
            list.shrinkRetainingCapacity(@min(n, list.items.len));
        }
    };

    /// Shows `n` outside the window: a title, a body, an icon, a
    /// priority, up to 3 buttons. The same `id` again replaces it. When
    /// the user clicks it (`default_action`) or a button, a later frame's
    /// `notification_actions` says which, with the id. Through the
    /// notification server for an app on the host, the Notification
    /// portal in a Flatpak (`Ui.connectDesktop`). `InvalidNotification`
    /// past the limits `notification.check` names (nothing sent);
    /// `NoPortal` without a desktop or off Linux.
    pub fn notify(f: *Frame, n: Notification) notification.Error!void {
        try notification.check(n);
        const d = f.desktop orelse return error.NoPortal;
        return d.notify(n);
    }

    /// Takes the notification `notification_id` away (it's done, or no
    /// longer true); its actions are no longer heard. As `notify`.
    pub fn withdraw(f: *Frame, notification_id: []const u8) notification.Error!void {
        notification.check(.{ .id = notification_id, .title = "" }) catch return error.InvalidNotification;
        const d = f.desktop orelse return error.NoPortal;
        return d.withdraw(notification_id);
    }

    /// Keeps the session from what `what` says (`idle`: the screen stays
    /// on; `sleep`: no suspend; `logout`, `user_switch`) while frames
    /// keep asking, for `reason` (shown by the desktop: "Exporting
    /// video"). Call it in every frame while the work goes on, as a
    /// widget is drawn every frame: the first frame `run` builds without
    /// it lets the session go again, so nothing stays held after the
    /// work or the app. Each window holds its own: another window's
    /// frames take nothing from it, and a window closing lets go of its
    /// own. Calls in one frame are joined, the first reason
    /// kept. Through the Inhibit portal (`Ui.connectDesktop`); without
    /// one, or off Linux, nothing is held.
    // ponytail: the portal only; a compositor whose portal has no
    // Inhibit (wlroots' doesn't) won't hold idle off. Wayland's
    // idle-inhibit-unstable-v1 on the window's surface would, while the
    // window shows.
    /// Closes the window after this frame, which isn't shown: the answer
    /// to `close_requested`. The last window closed, `run` returns (an
    /// app's Quit closes each, `closeWindowOf`). The main window keeps
    /// its connection for the others (#563); its owner tears it down,
    /// `Window.close`, once `run` returned.
    pub fn closeWindow(f: *Frame) void {
        if (f.isLockSurface()) return; // `unlockSession` ends it
        f.close_window = true;
    }

    /// Sends `op` to the widget with the keys (an Edit menu's Cut acting
    /// on the find field): it reaches it as its key would (Ctrl+X…), in
    /// the next frame, after this frame's input. Nothing for a widget
    /// that doesn't take it (`canEdit`).
    pub fn edit(f: *Frame, op: EditOp) void {
        if (f.canEdit(op)) f.edits.insert(op);
    }

    /// Whether the widget with the keys takes `op`, as of the last frame:
    /// a text field (cut and copy with a selection, not a password's;
    /// paste, undo and redo when editable; select all with any text).
    /// For an app's Edit menu: enabled items, or its own document's.
    pub fn canEdit(f: *const Frame, op: EditOp) bool {
        return f.edit_caps.contains(op);
    }

    /// Zooms the window the frame is for (Ctrl+Plus): the main window's
    /// sets `Ui.zoom`, which the others follow unless they have their
    /// own (`WindowOptions.zoom`), which another window's sets. The next
    /// frame is built at it; clamped to `min_zoom`–`max_zoom`.
    pub fn setZoom(f: *Frame, zoom: f32) void {
        f.zoom_to = zoom;
    }

    pub fn keepAwake(f: *Frame, what: Inhibit, reason: []const u8) error{OutOfMemory}!void {
        if (f.awake_reason.len == 0) f.awake_reason = try f.arena.dupe(u8, reason);
        f.keep_awake = f.keep_awake.with(what);
    }

    /// Shows `t` in the desktop's tray (a StatusNotifierItem) while the
    /// main window's frames ask for it, as `keepAwake` holds: what
    /// changed since the last frame is sent after this one; the first
    /// frame without it takes the icon away. A later call in the same
    /// frame replaces an earlier one. Returns whether a tray shows it:
    /// false without `Ui.connectDesktop`, off Linux, before the tray
    /// answered, and on desktops without a StatusNotifierWatcher (stock
    /// GNOME; its AppIndicator extension brings one), logged at info.
    /// Clicks come in `tray_events`, menu choices as actions too.
    // ponytail: a frame is built only for the window: a tray app whose
    // window is closed (#563) or minimized keeps its last tray until a
    // frame is built again; its events wait for that frame.
    /// Binds the shortcuts of `actions` system wide while the frames of
    /// the window that hears the desktop ask for them, as `tray` shows
    /// its icon: their keys reach the app while another app has the
    /// keyboard, through the GlobalShortcuts portal (CreateSession, then
    /// BindShortcuts with each shortcut as the preferred trigger, the
    /// label as what it does). The desktop may ask the user and bind
    /// other keys. Presses come as `global_shortcuts` and through
    /// `action.dispatch`, by name; disabled actions stay bound but
    /// aren't fired. A changed list binds anew (a new session); the
    /// first frame without one unbinds. Nothing without
    /// `Ui.connectDesktop`, off Linux, or without the portal (GNOME before
    /// 48), logged at info. A later call in the same frame replaces an
    /// earlier one; at most `GlobalShortcuts.max_shortcuts`.
    pub fn globalShortcuts(f: *Frame, actions: []const action_.Action) void {
        f.global_ask = actions;
    }

    pub fn tray(f: *Frame, t: Tray) bool {
        f.tray_item = t;
        const d = f.desktop orelse return false;
        return d.tray.shown();
    }

    /// The ID of the widget created at `src` (pass `@src()`) with `key`
    /// (0, or what tells apart widgets created by the same call: a loop
    /// index, a record's id), inside the innermost pushed ID.
    pub fn id(f: *const Frame, comptime src: std.builtin.SourceLocation, key: u64) Id {
        const scope = if (f.scopes.items.len > 0) f.scopes.items[f.scopes.items.len - 1] else Id.none;
        return .of(scope, src, key);
    }

    /// Adds a widget to the frame's semantic tree, under the innermost
    /// `beginNode`. Its state (hovered, pressed, focused) comes from input
    /// routing for `d.id`.
    pub fn describe(f: *Frame, d: Semantics.Description) error{OutOfMemory}!void {
        _ = try f.addNode(d);
    }

    /// Gives `text` as the description of `widget`'s node, the last
    /// one described this frame (a tooltip describes the widget it's
    /// for). Nothing when the widget has no node.
    pub fn describeBy(f: *Frame, widget: Id, text: []const u8) error{OutOfMemory}!void {
        const n = f.lastNode(widget) orelse return;
        n.description = try f.arena.dupe(u8, text);
    }

    /// Points the node of `from`, the last one described this frame, at
    /// the node of `to` by `relation` (a tooltip shown describes its
    /// widget). Nothing when `from` has no node; `to`'s may come later in
    /// the frame.
    pub fn relate(f: *Frame, from: Id, relation: Semantics.Relation, to: Id) void {
        const n = f.lastNode(from) orelse return;
        switch (relation) {
            inline else => |r| @field(n, @tagName(r)) = to,
        }
    }

    /// Marks the node of `widget`, the last one described this frame,
    /// busy (aria-busy: what it holds is being changed, not ready to
    /// read): a region a spinner or an indeterminate bar loads. Nothing
    /// when `widget` has no node yet.
    pub fn setBusy(f: *Frame, widget: Id) void {
        const n = f.lastNode(widget) orelse return;
        n.state.busy = true;
    }

    /// Tells debug clients following `events` something of the app's
    /// own (#1028): a document's node changed, a file saved. `name` is 1
    /// to 64 of `[A-Za-z0-9_.-]`, `json` one JSON value of at most
    /// `zui.debug.events.max_app_data` bytes; kind `app`. Nothing is
    /// allocated past the server's ring; without a debug server, or in a
    /// frame built again (which heard nothing), nothing is told.
    pub fn debugEvent(f: *Frame, name: []const u8, json: []const u8) error{InvalidEvent}!void {
        if (!DebugEvents.appEvent(name, json)) return error.InvalidEvent;
        if (f.debug) |d| d.note(.{ .app = .{ .window = @backingInt(f.window_id), .name = name, .data = json } });
    }

    /// The last node described this frame with `id`; null for none.
    fn lastNode(f: *Frame, which: Id) ?*Semantics.Node {
        if (which == .none) return null;
        const from = f.page_nodes orelse 0;
        var i = f.semantics.nodes.items.len;
        while (i > from) {
            i -= 1;
            const n = &f.semantics.nodes.items[i];
            if (n.id == which) return n;
        }
        return null;
    }

    fn addNode(f: *Frame, d: Semantics.Description) error{OutOfMemory}!u32 {
        var how: Semantics.State = .{
            .disabled = d.disabled,
            .checked = d.checked,
            .checkable = d.checkable,
            .selected = d.selected,
            .multiline = d.multiline,
            .read_only = d.read_only,
            .expanded = d.expanded,
            .expandable = d.expandable,
            .has_popup = d.has_popup,
            .busy = d.busy,
            .invalid = d.invalid,
            .required = d.required,
            .pressed = d.pressed,
        };
        if (f.clip()) |c| how.clipped = !overlaps(c, d.bounds);
        if (f.input) |in| if (d.id != .none) {
            const i = in.interaction(d.id);
            how.hovered = i.hovered;
            // A toggle button's pressed is whether it is on, not held.
            how.pressed = d.pressed or (i.active and d.role != .toggle_button);
            how.focused = i.focused;
        };
        const i = try f.semantics.add(f.arena, d, how);
        if (f.semantics.nodes.items[i].window) |*w| {
            w.generation = f.serial;
            for (f.carried) |c| if (c.window == f.window_id and c.id == d.id) {
                const all = try f.arena.alloc(Semantics.TextEdit, c.edits.len + w.edits.len);
                for (all[0..c.edits.len], c.edits) |*e, src| {
                    e.* = src;
                    e.inserted = try f.arena.dupe(u8, src.inserted);
                }
                @memcpy(all[c.edits.len..], w.edits);
                w.edits = all;
                break;
            };
        }
        // Layers are painted by z, then in the order pushed (`end`).
        f.semantics.nodes.items[i].layer = f.currentLayer();
        return i;
    }

    /// Like `describe`, and the nodes described until `endNode` are its
    /// children.
    pub fn beginNode(f: *Frame, d: Semantics.Description) error{OutOfMemory}!void {
        try f.semantics.openNode(f.arena, try f.addNode(d));
    }

    /// Ends the node `beginNode` started.
    pub fn endNode(f: *Frame) void {
        f.semantics.close();
    }

    /// Starts a layer at `z`: what is drawn and made interactive until
    /// `popLayer` goes over the base (everything not in a layer) and
    /// over layers of a lower `z`, and takes input before them, wherever
    /// in the frame it is built. Layers of one `z` stack in the order
    /// pushed (a submenu over its menu). A layer starts unclipped.
    pub fn pushLayer(f: *Frame, z: Layer) error{OutOfMemory}!void {
        try f.layers.append(f.arena, .{ .z = z });
        try f.open_layers.append(f.arena, .{
            .index = f.layers.items.len - 1,
            .outer = f.list,
            .regions_from = if (f.input) |in| in.next.items.len else 0,
            .clips_from = f.clips.items.len,
            .input_clips_from = f.input_clips.items.len,
        });
        f.list = .{};
    }

    /// Ends the innermost layer (`pushLayer`).
    pub fn popLayer(f: *Frame) error{OutOfMemory}!void {
        const open = f.open_layers.pop() orelse unreachable; // a popLayer without pushLayer
        const layer = &f.layers.items[open.index];
        layer.list = f.list;
        f.list = open.outer;
        f.clips.shrinkRetainingCapacity(open.clips_from);
        f.input_clips.shrinkRetainingCapacity(open.input_clips_from);
        if (f.input) |in| {
            layer.regions = try f.arena.dupe(routing.Region, in.next.items[open.regions_from..]);
            in.next.shrinkRetainingCapacity(open.regions_from);
        }
    }

    /// Starts a popup's layer at `z`, as `pushLayer` (end it with
    /// `popLayer`). Where the window shows popups on surfaces of their
    /// own (`popup_native`), this one goes on one: `ask` (its anchor,
    /// size and side, in the frame's pixels) is asked of the window, as
    /// opening from the popup being built if there is one (`parent`),
    /// and `end` keeps the layer's commands apart (`native_layers`) and
    /// its input regions in the window's: input on the popup comes in
    /// the window's pixels. Where the window put it is `popupPlace`, from
    /// the next frame on. True when it went on a surface of its own.
    pub fn pushPopup(f: *Frame, z: Layer, ask: platform_frame.Popup) error{OutOfMemory}!bool {
        try f.pushLayer(z);
        if (!f.popup_native or ask.key == 0) return false;
        var a = ask;
        a.parent = 0;
        const open = f.open_layers.items;
        var i = open.len - 1; // the one just pushed is its own
        while (i > 0) {
            i -= 1;
            const key = f.layers.items[open[i].index].popup;
            if (key != 0) {
                a.parent = key;
                break;
            }
        }
        // #921: a grabbing popup opens from the end of the grab chain (the
        // last grabbing one asked this frame), as xdg-shell requires, even
        // when built beside it rather than inside it.
        if (a.grab) {
            var k = f.popup_asks.items.len;
            while (k > 0) {
                k -= 1;
                if (f.popup_asks.items[k].grab) {
                    a.parent = f.popup_asks.items[k].key;
                    break;
                }
            }
        }
        try f.popup_asks.append(f.arena, a);
        f.layers.items[open[open.len - 1].index].popup = a.key;
        return true;
    }

    /// Where the window put popup `key` (`pushPopup`) as of this frame:
    /// its box in the frame's pixels (null until placed), or `done` once
    /// the system closed it (a press outside the app); null for none.
    pub fn popupPlace(f: *const Frame, key: u64) ?platform_frame.Place {
        for (f.popup_places) |p| if (p.key == key) return p;
        return null;
    }

    /// Finishes building: puts the layers over the base, in `list` and in
    /// input routing. `Ui.run` calls it after `build`; call it before
    /// rendering a frame built by hand that has layers.
    pub fn end(f: *Frame) error{OutOfMemory}!void {
        std.debug.assert(f.open_layers.items.len == 0); // a pushLayer without popLayer
        std.debug.assert(f.themes.items.len == 0); // a pushTheme without pop
        if (f.out_of_memory) return error.OutOfMemory;
        if (builtin.mode == .debug) f.checkIds();
        // A drag shows whether the target under it takes it, and ends
        // when the button comes up (the targets saw the drop).
        if (f.drags) |d| if (d.active != null) {
            if (f.cursor == .default) f.cursor = if (d.over) .grabbing else .no_drop;
            if (d.active.?.byDrop()) d.accepted = if (d.over) d.chosen else null;
            for (f.events) |e| if (releases(e, d.active.?.byDrop()) != null) {
                d.stop();
                break;
            };
        };
        if (f.input) |in| in.next_base = in.next.items.len;
        for (std.enums.values(Layer)) |z| for (f.layers.items) |layer| if (layer.z == z) {
            // A popup on a surface of its own is drawn there; its input
            // is the window's all the same.
            if (layer.popup != 0) {
                try f.native_layers.append(f.arena, .{ .key = layer.popup, .list = layer.list });
            } else {
                // Only a modal that draws (one closing this frame leaves
                // an empty layer, review of #1038).
                if (z == .modal and layer.list.commands.items.len > 0) f.inactive_until = f.list.commands.items.len;
                try f.list.commands.appendSlice(f.arena, layer.list.commands.items);
            }
            if (f.input) |in| try in.next.appendSlice(in.gpa, layer.regions);
        };
        f.layers.clearRetainingCapacity();
        // An image a screen reader may focus: one whose widget takes it,
        // above a modal's trap (beneath, the next frame drops its focus).
        if (f.input) |in| for (f.semantics.nodes.items) |*n| if (n.role == .image and n.id != .none) {
            var start = in.next.items.len;
            while (start > 0 and !in.next.items[start - 1].sense.trap) start -= 1;
            for (in.next.items[start..]) |r| if (r.id == n.id and r.sense.focus) {
                n.state.takes_focus = true;
                break;
            };
        };
    }

    /// Draws with `t` until `pop`: a region in another theme (a
    /// sidebar in a light theme within a dark app). Pushes nest; what's
    /// built inside, popups and dialogs too (whatever layer they are
    /// in), draws with the innermost, as CSS and GTK cascade a style to
    /// a popover. In high contrast (`Ui.high_contrast`) `t` is drawn as
    /// its `highContrast`; while the theme follows the desktop
    /// (`Ui.follow_system`) it takes the desktop's accent
    /// (`withAccent`). In debug builds its pairs under their minimum
    /// (`Theme.audit`) that the enclosing theme doesn't have are warned
    /// of, once each.
    pub fn pushTheme(f: *Frame, t: Theme) error{OutOfMemory}!void {
        try f.enterTheme(if (f.accent) |a| t.withAccent(a) else t);
    }

    /// Draws with the theme in effect overridden by `s` until
    /// `pop` (`Theme.styled`): a widget's `Options.style`, or a
    /// region of a few. The style is laid over the theme before high
    /// contrast, which is then made again: in high contrast a style's
    /// sizes and its accent's and error color's hues stay, the neutrals
    /// are high contrast's own. A style naming the accent keeps it over
    /// the desktop's. Warned of as `pushTheme`. An empty style changes
    /// nothing (and costs nothing).
    pub fn pushStyle(f: *Frame, s: Style) error{OutOfMemory}!void {
        if (!s.hasTokens()) return f.themes.append(f.arena, .{ f.theme, f.theme_source, f.theme_made });
        const base = if (f.theme_source) |src| (if (f.theme == f.theme_made) src else f.theme) else f.theme;
        try f.enterTheme(base.styled(s));
    }

    /// The app's style named `name` (`Ui.styles`, #957: a styles file's
    /// `card`), for a widget's `Options.style`; null when there's none
    /// of that name, warned of once a name (`core`).
    pub fn style(f: *Frame, name: []const u8) ?Style {
        if (f.styles) |set| if (set.get(name)) |st| return st;
        if (builtin.mode == .debug) if (f.style_missing) |m| if (m.first(name)) {
            const dg: diagnostic.Diagnostic = .{ .code = .unknown_style, .message = name, .where = .{ .window = @backingInt(f.window_id) } };
            if (f.dev) |d| d.recent.add(dg);
            log.warn("{f}", .{dg});
        };
        return null;
    }

    /// #1152: the app's default style for widget kind `kind` (its styles
    /// file's `.kinds`); null for none. The builder lays a node's own
    /// style over it.
    pub fn kindStyle(f: *Frame, kind: []const u8) ?Style {
        const set = f.styles orelse return null;
        return set.forKind(kind);
    }

    /// Makes `source` (and its `highContrast` in high contrast) the
    /// theme until `pop`.
    // ponytail: made again on every push, every frame (a high-contrast
    // one walks its colors; a few microseconds). Cache by source in
    // `Ui` if styled widgets by the thousand show in profiles.
    fn enterTheme(f: *Frame, source: Theme) error{OutOfMemory}!void {
        const made = try f.arena.alloc(Theme, if (f.high_contrast) 2 else 1);
        made[0] = source;
        if (f.high_contrast) made[1] = source.highContrast();
        try f.themes.append(f.arena, .{ f.theme, f.theme_source, f.theme_made });
        const enclosing = f.theme;
        f.theme = &made[made.len - 1];
        f.theme_source = &made[0];
        f.theme_made = f.theme;
        if (builtin.mode == .debug) if (f.contrast_warned) |w| {
            _ = w.check(f.theme, enclosing);
        };
    }

    /// Ends the innermost `pushTheme` or `pushStyle`.
    pub fn pop(f: *Frame) void {
        const was = f.themes.pop() orelse unreachable; // a pop without pushTheme
        f.theme = was[0].?;
        f.theme_source = was[1];
        f.theme_made = was[2];
    }

    /// Makes `parent` the scope of the IDs created until `popId`, so the
    /// same widget code inside two parents gets two IDs.
    pub fn pushId(f: *Frame, parent: Id) error{OutOfMemory}!void {
        try f.scopes.append(f.arena, parent);
    }

    /// Ends the scope `pushId` started.
    pub fn popId(f: *Frame) void {
        std.debug.assert(f.scopes.items.len > 0); // a popId without pushId
        _ = f.scopes.pop();
    }

    /// #1134: from here until `endRetained`, widget state is used in
    /// `scope` (not 0), so `retain(scope)` can keep it while what holds
    /// it isn't built: a tab not shown, a page under the one pushed.
    /// Nested scopes keep theirs with the one around them.
    pub fn beginRetained(f: *Frame, scope: u64) error{OutOfMemory}!void {
        if (f.store) |st| try st.pushTag(scope);
    }

    /// Ends the scope `beginRetained` started.
    pub fn endRetained(f: *Frame) void {
        if (f.store) |st| st.popTag();
    }

    /// #1134: keeps the state last built in `scope` (and the scopes
    /// inside it) through this frame, though nothing builds it; at most
    /// `Store.max_kept` scopes a frame. Let go by not asking.
    pub fn retain(f: *Frame, scope: u64) error{OutOfMemory}!void {
        if (f.store) |st| try st.keep(scope);
    }

    /// Registers `widget` as interactive over `rect` (pixels) for the
    /// next frame's events, and says how it is being interacted with in
    /// this one (routed to where it was last frame).
    /// The frame's scroll events routed to `widget` (#1019), in order:
    /// those over the region it registered with `Sense.scroll` last
    /// frame and over no scroll region above it. Their deltas, source
    /// (wheel notches or touchpad pixels) and the modifiers held. In the
    /// frame's arena; none in a frame built by hand or inert.
    pub fn scrolled(f: *Frame, widget: Id) error{OutOfMemory}![]const Event.Scroll {
        if (f.inert or f.targets.len != f.events.len) return &.{};
        var n: usize = 0;
        for (f.events, f.targets) |e, t| n += @intFromBool(e == .scroll and t == widget);
        const out = try f.arena.alloc(Event.Scroll, n);
        n = 0;
        for (f.events, f.targets) |e, t| if (e == .scroll and t == widget) {
            out[n] = e.scroll;
            n += 1;
        };
        return out;
    }

    pub fn interact(f: *Frame, widget: Id, rect: DrawList.Rect, sense: routing.Sense) error{OutOfMemory}!routing.Interaction {
        const in = f.input.?;
        try in.add(.{ .id = widget, .rect = rect, .sense = sense });
        // #1139: a long press coming: a frame when it's due.
        if (sense.long_press) if (in.longPressDue()) |due| if (in.gesture.long == widget) f.redrawIn(@intCast(std.math.clamp(due - f.time_ms, 1, routing.long_press_ms)));
        return if (f.inert) .{} else in.interaction(widget);
    }

    /// From here until `endInert`, widgets take no input: their
    /// interactions are empty and no event's target is theirs (a page
    /// going away, drawn under the new one). Returns what `endInert`
    /// puts back.
    pub fn beginInert(f: *Frame) error{OutOfMemory}!Inert {
        const was: Inert = .{ .targets = f.targets, .inert = f.inert };
        if (f.targets.len > 0) {
            const none = try f.arena.alloc(Id, f.targets.len);
            @memset(none, .none);
            f.targets = none;
        }
        f.inert = true;
        return was;
    }

    /// Ends what `beginInert` began.
    pub fn endInert(f: *Frame, was: Inert) void {
        f.targets = was.targets;
        f.inert = was.inert;
    }

    /// What `beginInert` saved.
    pub const Inert = struct { targets: []const Id, inert: bool };

    /// #1044: every key going to `widget` is its own this frame and the
    /// next (a shortcut field recording): `action.dispatch` and the
    /// menu bar pass them by. Asked again each frame it holds.
    pub fn keepKeys(f: *Frame, widget: Id) void {
        if (f.input) |in| in.keeps_keys_next = widget;
    }

    /// Whether key event `n` went to the widget keeping its keys
    /// (`keepKeys`), last frame's or this one's.
    pub fn keysKept(f: *const Frame, n: usize) bool {
        const in = f.input orelse return false;
        const to = if (f.targets.len == f.events.len) f.targets[n] else in.focused;
        return to != .none and (to == in.keeps_keys or to == in.keeps_keys_next);
    }

    /// Moves keyboard focus to `widget` (a find bar's field opened by a
    /// shortcut). Events already routed this frame keep their target;
    /// the next ones go to `widget`, while a frame registers it.
    pub fn focus(f: *Frame, widget: Id) void {
        if (f.page_nodes != null) return; // a page isn't on screen
        f.input.?.focused = widget;
        f.input.?.focus_by_key = false;
    }

    /// `focus`, from event `k` on: keys, text and pastes after it that
    /// went where event `k` did now go to `widget` (typing right after
    /// the shortcut that opened a field lands in it). A Tab or click later
    /// in the frame that moved the focus elsewhere is kept: what came
    /// from then on stays where it went, and so does the focus.
    pub fn focusAfter(f: *Frame, widget: Id, k: usize) void {
        if (f.targets.len != f.events.len or k >= f.events.len) return f.focus(widget);
        // From the widget a key or text at `k` went to (a Tab later in
        // the frame may have moved the focus on since); for a click, the
        // focus as it is.
        const was = if (isTyping(f.events[k])) f.targets[k] else f.input.?.focused;
        // The frame's own copy (in its arena): routed again, not shared.
        const targets: []Id = @constCast(f.targets);
        // A press after `k` that set the focus (on `was` too) ends it:
        // what came from then on stays where it went, and so does the
        // focus.
        const press = f.input.?.focusPressAfter(k);
        const stop = press orelse f.events.len;
        for (f.events[k + 1 .. stop], targets[k + 1 .. stop]) |e, *t| switch (e) {
            .key, .text, .preedit, .paste => {
                // The focus moved later in the frame: from here on it's
                // where that put it, and stays there.
                if (t.* != was) return;
                // A Tab that moved it (a text area keeps its Tabs).
                if (e == .key and e.key.sym == .tab and e.key.pressed and f.input.?.focused != was) return;
                t.* = widget;
            },
            else => {},
        };
        if (press != null) return;
        f.focus(widget);
    }

    fn isTyping(e: Event) bool {
        return switch (e) {
            .key, .text, .preedit, .paste => true,
            else => false,
        };
    }

    /// #953: from here until `endWithin`, the widgets built are `widget`'s
    /// (a card's): it's hovered (`Interaction.hovered`) while the pointer
    /// is over `rect` or one of them, as last frame placed them, and no
    /// region above covers it (a popup's), CSS's `:hover` on a box.
    /// Registered before what's inside, untransformed: a card a hover
    /// scales or moves is found where it's laid out, so its state can't
    /// flicker. It takes nothing else; regions pass through it. Returns
    /// how it's interacted with.
    pub fn beginWithin(f: *Frame, widget: Id, rect: DrawList.Rect) error{OutOfMemory}!routing.Interaction {
        const in = f.input.?;
        try f.withins.append(f.arena, in.next.items.len);
        errdefer _ = f.withins.pop();
        try in.add(.{ .id = widget, .rect = rect, .sense = .{ .within = true }, .tab_stop = false });
        return f.interaction(widget);
    }

    /// #1154: what a group's widgets see of it (`Style.State.group_hover`,
    /// `group_focus`).
    pub const Group = struct { hover: bool = false, focus_within: bool = false };

    /// #1154: starts a group: `beginWithin` (its range hovered over its
    /// own widgets too), and its hover and focus-within told to the
    /// styles of what's built inside until `endGroup`. Nested: the
    /// innermost's.
    pub fn beginGroup(f: *Frame, widget: Id, rect: DrawList.Rect) error{OutOfMemory}!Group {
        const i = try f.beginWithin(widget, rect);
        errdefer f.endWithin();
        const g: Group = .{ .hover = i.hovered, .focus_within = f.input.?.holdsFocus(widget) and f.focusVisible() };
        try f.groups.append(f.arena, g);
        return g;
    }

    /// Ends the innermost `beginGroup`.
    pub fn endGroup(f: *Frame) void {
        _ = f.groups.pop();
        f.endWithin();
    }

    /// #1156: one device pixel in logical px (a hairline: a border or
    /// divider as thin as the screen draws, `1 / scale`).
    pub fn hairline(f: *const Frame) f32 {
        return if (f.scale > 0) 1 / f.scale else 1;
    }

    /// #1154: the innermost group's state; none outside any.
    pub fn groupState(f: *const Frame) Group {
        return if (f.groups.items.len > 0) f.groups.items[f.groups.items.len - 1] else .{};
    }

    /// Ends the innermost `beginWithin`.
    pub fn endWithin(f: *Frame) void {
        const start = f.withins.pop() orelse return;
        const items = f.input.?.next.items;
        if (start < items.len) items[start].extent = @intCast(items.len - start - 1);
    }

    /// How `widget` is being interacted with this frame, without
    /// registering it (`interact` does both).
    pub fn interaction(f: *const Frame, widget: Id) routing.Interaction {
        if (f.inert) return .{};
        return f.input.?.interaction(widget);
    }

    /// `text` at `size` in `faces`, laid out: shaped once and kept while
    /// frames keep asking for it. Valid until the next frame. Draw it
    /// with `zui.text.run.draw`. `base`: the paragraph direction, null to take
    /// it from the text (see `run.shape`).
    pub fn textRun(f: *Frame, faces: []const Face, text: []const u8, size: f32, base: ?bidi.Direction) error{OutOfMemory}!*const text_run.Run {
        return f.runs.?.get(faces, text, size, base);
    }

    /// `textRun` with bold and italic spans (`run.shapeStyled`): the
    /// spans' styles shape the run, and the same spans color it when
    /// drawn with `zui.text.run.drawColored`. A theme's `syntax` styles
    /// (`TokenStyle.bold`, `.italic`) go in the spans' `style`.
    pub fn textRunStyled(f: *Frame, faces: []const Face, text: []const u8, size: f32, base: ?bidi.Direction, spans: []const text_run.Colored) error{OutOfMemory}!*const text_run.Run {
        return f.runs.?.getStyled(faces, text, size, base, spans);
    }

    /// #1151: `textRunStyled` with letter spacing and OpenType features
    /// (`text_run.Shaping`).
    pub fn textRunWith(f: *Frame, faces: []const Face, text: []const u8, size: f32, base: ?bidi.Direction, spans: []const text_run.Colored, shaping: text_run.Shaping) error{OutOfMemory}!*const text_run.Run {
        return f.runs.?.getWith(faces, text, size, base, spans, shaping);
    }

    /// Icon path data `d` (`zui.icons.Shape.d`) as segments: decoded
    /// once and kept while frames draw it. Valid until the next frame.
    pub fn iconPath(f: *Frame, d: []const u8) icons.Error![]const @import("../render/path.zig").Segment {
        if (f.icon_paths) |c| return c.get(d);
        return icons.segments(f.arena, d);
    }

    /// `fuzzy.rank` of `count` candidates (`ctx.label(k)`, null to leave
    /// one out) by `query`, for the widget `owner` in the frame's window:
    /// kept across frames and made again only when the query or a label
    /// changes, so a palette of thousands of items doesn't rank again
    /// while it sits open (its labels are still hashed). Valid until the
    /// next frame.
    /// Asset `name` (`Ui.assets`, #880): `loading` (a frame is built
    /// when it lands), `ready` (valid until the frame ends) or `failed`.
    pub fn asset(f: *Frame, name: []const u8) Assets.Asset {
        const a = f.assets orelse return .{ .failed = .{ .err = error.UnknownAsset } };
        return a.get(name, f.serial, @intCast(@max(0, f.time_ms)));
    }

    /// #1130: the media at `src`, a file path or an `http`/`https` URL,
    /// local and remote the same way: added as an asset named by `src`
    /// the first time it's asked (`Assets.addSource`: a URL only from the
    /// internet at large, for sources from content), then as `asset`.
    /// Out of memory adding it: `failed`.
    pub fn assetAt(f: *Frame, src: []const u8) Assets.Asset {
        const a = f.assets orelse return .{ .failed = .{ .err = error.UnknownAsset } };
        if (!a.entries.contains(src)) a.addSource(src, src) catch return .{ .failed = .{ .err = error.OutOfMemory } };
        return a.get(src, f.serial, @intCast(@max(0, f.time_ms)));
    }

    pub fn rank(f: *Frame, owner: Id, query: []const u8, count: usize, ctx: anytype) error{OutOfMemory}![]const usize {
        if (f.ranks) |r| return r.get(@backingInt(f.window_id), @backingInt(owner), query, count, ctx);
        return fuzzy.rank(f.arena, query, count, ctx);
    }

    /// `shaped` (from `textRun`) cut into lines no wider than `width`, kept
    /// with the run: wrapped again only when the width changes. Valid
    /// until the frame ends or the same text is wrapped at another width
    /// (see `text_run.Cache.wrapped`).
    pub fn wrapped(f: *Frame, shaped: *const text_run.Run, width: f32) error{OutOfMemory}![]const @import("../text/wrap.zig").Line {
        return f.runs.?.wrapped(shaped, width);
    }

    /// Makes `widget` a drag source: held (`i`, its interaction) and moved
    /// past `drag.threshold`, it starts a drag carrying `payload` (copied).
    /// True while a drag it started is in progress.
    pub fn dragSource(f: *Frame, widget: Id, i: routing.Interaction, payload: drag.Payload) error{OutOfMemory}!bool {
        const d = f.drags orelse return false;
        if (d.active) |a| return a.source == widget;
        // Where the press was, in logical pixels: the scale may change
        // before the pointer moves.
        if (i.pressed) d.armed = .{ .id = widget, .at = .{ .x = i.pressed_at.x / f.scale, .y = i.pressed_at.y / f.scale } };
        const arm = d.armed orelse return false;
        if (arm.id != widget) return false;
        // Let go: where, if this frame's events say (moved past the
        // threshold and released in one batch, it still drags, and drops).
        const p: Event.Point = if (i.active) f.pointer orelse return false else blk: {
            d.armed = null;
            for (f.events) |e| if (releases(e, false)) |b| break :blk b;
            return false;
        };
        const reach = drag.threshold;
        if (@abs(p.x / f.scale - arm.at.x) < reach and @abs(p.y / f.scale - arm.at.y) < reach) return false;
        try d.start(widget, payload);
        return true;
    }

    /// How a drag out to other apps that `widget` started ended, in the
    /// frame that hears it (once): copied, moved (delete the original), or
    /// cancelled. Null in every other frame, and for drags dropped in the
    /// app (its target has them).
    pub fn dragEnded(f: *const Frame, widget: Id) ?drag.Outcome {
        const d = f.drags orelse return null;
        const e = d.ended orelse return null;
        return if (e.source == widget) e.outcome else null;
    }

    /// What a drag in progress carries, if any.
    pub fn dragged(f: *const Frame) ?drag.Payload {
        const d = f.drags orelse return null;
        return d.payload();
    }

    /// #795: the window the drag in progress came from, when another
    /// of the app's windows handed it out; null for one from here or
    /// from another app.
    pub fn draggedFrom(f: *const Frame) ?WindowId {
        const d = f.drags orelse return null;
        const a = d.active orelse return null;
        return if (a.from) |w| @fromBackingInt(@intCast(w)) else null;
    }

    /// Whether the drag in progress left this window and went to the
    /// platform (other apps, or the app's other windows): its button
    /// coming up isn't heard here; how it ended is (`dragEnded`).
    pub fn dragHandedOut(f: *const Frame) bool {
        const d = f.drags orelse return false;
        const a = d.active orelse return false;
        return a.exported;
    }

    /// A drop target over `rect` taking payloads of `kinds`: the drag
    /// when one it takes is over it (show where it would land), with
    /// `dropped` when its button came up here; null otherwise.
    pub fn dropTarget(f: *Frame, rect: DrawList.Rect, kinds: []const []const u8) ?drag.Drop {
        const d = f.drags orelse return null;
        const kind = d.kindFor(kinds) orelse return null;
        const p = d.payloadAs(kind) orelse return null;
        const inside = struct {
            fn at(r: DrawList.Rect, x: f32, y: f32) bool {
                return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
            }
        }.at;
        // Review of #997: in the space `rect` is laid out in.
        for (f.events) |e| if (releases(e, d.active.?.byDrop())) |b| {
            const here = f.layoutPoint(b) orelse return null;
            if (!inside(rect, here.x, here.y)) return null;
            d.over = true;
            d.chosen = kind;
            return .{ .payload = p, .at = here, .dropped = true };
        };
        const at = f.layoutPoint(f.pointer orelse return null) orelse return null;
        if (!inside(rect, at.x, at.y)) return null;
        d.over = true;
        d.chosen = kind;
        return .{ .payload = p, .at = at };
    }

    /// The state of type `T` for widget `widget`, kept across frames as
    /// long as it is asked for every frame (see `Store.get`).
    pub fn state(f: *Frame, comptime T: type, widget: Id) Store.Error!*T {
        return f.store.?.get(T, widget);
    }

    /// The wall clock when the frame is built: the system's real-time
    /// clock in `Ui.run`, a headless window's `wall_ns` moved by its
    /// clock.
    pub fn now(f: *const Frame) time.Instant {
        return f.wall;
    }

    /// The local time zone (`Ui.local_zone`: read by `run` or
    /// `Ui.loadLocalZone`); UTC when not loaded.
    /// Borrows the `Ui`.
    pub fn zone(f: *const Frame) *const time.Zone {
        return f.local_zone;
    }

    /// Asks a frame `delay` milliseconds from now on the frame clock (a
    /// tooltip's delay, a caret's blink); the soonest asked wins, 0 a
    /// frame at once. For a time on the wall clock (midnight), which a
    /// suspend mustn't put off, use `redrawAt`.
    pub fn redrawIn(f: *Frame, delay: u32) void {
        f.redraw_in = @min(f.redraw_in orelse delay, delay);
    }

    /// Asks a frame at `at` on the wall clock (midnight, when a
    /// relative time next changes): unlike `redrawIn`, it comes at
    /// that time however long the machine slept, and at once when the
    /// clock is set while it waits (`zone_changed`), with no wakeups in
    /// between. The soonest asked wins; a time not after now is a frame
    /// at once, as `redraw` (ask it every frame and every frame is
    /// built); one past the range is the range's end.
    pub fn redrawAt(f: *Frame, at: time.Instant) void {
        const t = std.math.clamp(at.ns, time.Instant.min.ns, time.Instant.max.ns);
        // Through a local: the result must not alias what it reads.
        const soonest: i96 = if (f.redraw_at) |a| @min(a.ns, t) else t;
        f.redraw_at = .{ .ns = soonest };
    }

    /// Today's date on the wall: `now` in `zone`.
    pub fn today(f: *const Frame) time.PlainDate {
        const here: time.ZonedDateTime = .{ .instant = f.wall, .zone = f.local_zone };
        return here.local().date;
    }

    /// When the day after `today` starts in `zone`: its first instant,
    /// 00:00 or, where clocks skip midnight, the end of the gap
    /// (Temporal's `startOfDay`). What a label that names the day
    /// ("Today") asks a frame for (`redrawAt`). `Instant.max` past the
    /// range.
    pub fn nextLocalMidnight(f: *const Frame) time.Instant {
        const tomorrow = f.today().add(.{ .days = 1 }, .constrain) catch return .max;
        return f.local_zone.startOfDay(tomorrow) catch .max;
    }

    /// Whether motion is cut out this frame: the app's choice
    /// (`Ui.reduced_motion`) when it made one, else the desktop's
    /// (`System.reduceMotion`: reduced motion, or animations off).
    pub fn reduceMotion(f: *const Frame) bool {
        return f.reduced_motion orelse f.system.reduceMotion();
    }

    /// Whether a focused control draws its focus ring this frame: once
    /// the keyboard is in use in this window, not after a click
    /// (`Input.focus_visible`), unless `Ui.focus_visible` is `always`.
    pub fn focusVisible(f: *const Frame) bool {
        if (f.focus_visible_always) return true;
        const in = f.input orelse return false;
        return in.focus_visible;
    }

    /// The desktop's clock (`System.clock_24h`), for times a widget
    /// shows: pass it as `time.format`'s `clock` where the app chose
    /// none. Null: the desktop says nothing, the language's stands.
    pub fn clock(f: *const Frame) ?time.Clock {
        const h24 = f.system.clock_24h orelse return null;
        return if (h24) .h23 else .h12;
    }

    /// The value of the animation `key` (an id of its own: not one a
    /// widget keeps other state under) at this frame's time, on its way
    /// to `target` along `curve`. The first frame it's asked for gives
    /// `target`; a new target starts from where it is. While it moves,
    /// another frame is asked for (`redraw`), so the motion is paced by
    /// the screen; once there, none: an idle window stays idle. Asked
    /// for every frame, like `state`. Under reduced motion
    /// (`reduceMotion`) it's `target` at once, a move under way too.
    pub fn animate(f: *Frame, key: Id, target: f32, curve: animation.Curve) Store.Error!f32 {
        const s = try f.state(animation.State, key);
        // Reduced motion: there at once, a move under way included, and
        // no frame asked for.
        if (f.reduceMotion()) {
            s.* = .{ .started = true, .from = target, .target = target };
            return target;
        }
        const out = animation.update(s, target, curve, f.time_ms);
        if (out.moving) f.redraw = true;
        return out.value;
    }

    /// #1155: `k` played under `key` from the first frame asked for (a
    /// new `run` starts it over: interruptible), on the frame clock, a
    /// frame asked while it plays. Under reduced motion its resting
    /// value, no frames.
    pub fn keyframes(f: *Frame, key: Id, k: animation.Keyframes, run_id: u32) Store.Error!f32 {
        const p = try f.state(animation.Play, key);
        if (f.reduceMotion()) return k.rest();
        if (!p.started or p.run != run_id) p.* = .{ .started = true, .start_ms = f.time_ms, .run = run_id };
        const out = k.at(f.time_ms - p.start_ms);
        if (out.moving) f.redraw = true;
        return out.value;
    }

    /// #1155: whether a loading state under `key` shows now
    /// (`animation.Busy`: not before `delay_ms`, then at least `min_ms`),
    /// a frame asked when that changes.
    pub fn showBusy(f: *Frame, key: Id, busy: bool, o: animation.Busy.Options) Store.Error!bool {
        const b = try f.state(animation.Busy, key);
        const r = b.update(busy, f.time_ms, o);
        if (r.next_ms) |at| f.redrawIn(@intCast(@max(0, at - f.time_ms)));
        return r.shown;
    }

    /// As `animate`, but the first frame `key` is asked for starts at
    /// `from` and moves to `target`, where `animate` would give `target`
    /// at once: what appears fades or slides in (`animateFrom(key, 0, 1,
    /// curve)` as it's first built). Under reduced motion, `target`.
    pub fn animateFrom(f: *Frame, key: Id, from: f32, target: f32, curve: animation.Curve) Store.Error!f32 {
        const s = try f.state(animation.State, key);
        if (!s.started and std.math.isFinite(from)) s.* = .{ .started = true, .from = from, .target = from };
        return f.animate(key, target, curve);
    }
};

/// What the debug server's `stats` answers (`Ui.stats`): frames shown
/// and the percentiles of their last times, the caches' sizes and hit
/// counts, and what the app's `stats_hook` adds under `app`.
pub const Stats = struct {
    ui: *const Ui,

    /// Writes the numbers as one JSON object.
    pub fn jsonStringify(s: Stats, w: *std.json.Stringify) std.json.Stringify.Error!void {
        const ui = s.ui;
        const t = &ui.frame_times;
        try w.beginObject();
        var newest: [stats_newest]FrameTime = undefined;
        const n = t.newest(stats_newest, &newest);
        try w.objectField("frames");
        try w.write(.{
            .shown = ui.frames_shown,
            .kept = t.len,
            .build_us = t.summary(.build),
            .layout_us = t.summary(.layout),
            .render_us = t.summary(.render),
            .present_us = t.summary(.present),
            .total_us = t.summary(.total),
            .newest = newest[0..n],
        });
        try w.objectField("caches");
        try w.write(.{
            .glyphs = .{ .entries = ui.glyphs.count(), .bytes = ui.glyphs.bytes, .budget = ui.glyphs.budget, .hits = ui.glyphs.hits, .misses = ui.glyphs.misses },
            .images = .{ .entries = ui.images.count(), .bytes = ui.images.bytes, .budget = ui.images.budget, .hits = ui.images.hits, .misses = ui.images.misses },
            .runs = .{ .entries = ui.runs.count(), .hits = ui.runs.hits, .misses = ui.runs.misses },
            .widget_state = .{ .entries = ui.store.entries.count() },
        });
        try w.objectField("app");
        try w.beginObject();
        if (ui.stats_hook) |h| try h.write(h.ctx, w);
        try w.endObject();
        try w.endObject();
    }
};

/// How many of the newest frames `stats` lists, each with its reasons
/// and slowest phase (#1142).
const stats_newest = 8;

/// The numbers `stats` reports, read now.
pub fn stats(ui: *const Ui) Stats {
    return .{ .ui = ui };
}

/// A UI allocating with `gpa`: no fonts (set `faces`), the dark theme.
pub fn init(gpa: std.mem.Allocator) Ui {
    return .{ .gpa = gpa, .arena = .init(gpa), .glyphs = .init(gpa, glyph_budget), .images = .init(gpa, image_budget), .runs = .init(gpa), .icon_paths = .init(gpa), .ranks = .init(gpa), .reads = .{ .gpa = gpa }, .store = .init(gpa), .input = .init(gpa), .waker = .init(), .net = .init(gpa), .assets = .init(gpa), .sign_in = .init(gpa), .sources = .init(gpa), .drags = .init(gpa), .windows = .{ .gpa = gpa }, .values = .init(gpa), .methods = .init(gpa), .counts = .init(gpa), .profile = .init(gpa), .inspector = .init(gpa) };
}

/// What an app's root file may set as `pub const zui_options`, read
/// at compile time as `std_options` is (#888).
pub const Options = struct {
    /// zui's bundled sans (Inter, about 1.2 MB) as the widget font of a
    /// `Ui` whose app set no `faces`. Off, the fonts aren't in the
    /// binary, and a frame drawing text with no faces logs it once.
    bundled_sans: bool = true,
    /// When `run` starts a debug server for `ZUI_DEBUG` (#944): `auto`
    /// and `allow` in any build, a release build's read-only (#1148:
    /// reading the tree, screenshots, logs; no input, no values set);
    /// with `allow`, `ZUI_DEBUG=write` lets clients change a release
    /// app too; `never` not at all (a server the app starts itself,
    /// `Ui.debug`, still runs).
    debug_server: DebugServer.Mode = .auto,
};

/// The app's `zui_options`, else the defaults.
pub const app_options: Options = if (@hasDecl(@import("root"), "zui_options")) @import("root").zui_options else .{};

/// #944: `ZUI_DEBUG` may start a debug server in this build at all; not,
/// and none of it is compiled in.
const debug_built = (builtin.os.tag == .linux or builtin.os.tag == .windows) and switch (app_options.debug_server) {
    .auto => builtin.mode == .debug,
    .allow => true,
    .never => false,
};

/// #944: the debug server `ZUI_DEBUG` in `env` asks for, where tools
/// find it; anything in the way logged at info, never failing the app.
fn startDebug(ui: *Ui, io: std.Io, env: *const std.process.Environ.Map) void {
    if (!DebugServer.wanted(app_options.debug_server, builtin.mode == .debug, env)) return;
    const s = ui.gpa.create(DebugServer) catch {
        log.info("debug server: out of memory, not started", .{});
        return;
    };
    s.* = (DebugServer.listenRuntime(ui.gpa, env, ui.app_id) catch |err| {
        log.info("debug server not started: {t}", .{err});
        ui.gpa.destroy(s);
        return;
    }) orelse {
        ui.gpa.destroy(s);
        return;
    };
    ui.debug_owned = s;
    ui.debug = s;
    // #1148: a release build's server reads, never writes, unless the
    // variable says so (`ZUI_DEBUG=write`).
    if (DebugServer.startsReadOnly(app_options.debug_server, builtin.mode == .debug, env)) {
        ui.debug_read_only = true;
        log.info("debug server read-only (a release build); ZUI_DEBUG=write lets clients change the app", .{});
    }
    // #1149: `zui dev`'s restart: what the last run left.
    if (std.mem.eql(u8, env.get("ZUI_DEBUG") orelse "", "dev")) ui.restoreDev(io);
}

/// #1149: the dev state's path (`.zui/dev.state` in the folder the app
/// runs in: `zui dev`'s project, beside its code, nothing elsewhere),
/// then what it holds brought back: the focus and scroll offsets.
fn restoreDev(ui: *Ui, io: std.Io) void {
    ui.dev_state_path = ui.gpa.dupe(u8, dev_state.path) catch return;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, ui.dev_state_path, ui.gpa, .limited(dev_state.max_bytes)) catch return;
    defer ui.gpa.free(bytes);
    const st = dev_state.parse(bytes);
    ui.dev_focus = st.focus;
    for (st.scroll_ids[0..st.len], st.scrolls[0..st.len]) |id, xy| {
        const sc = ui.store.get(scroll_.Scroll, id) catch continue;
        sc.x = xy[0];
        sc.y = xy[1];
    }
    log.info("dev: restored the focus and {d} scroll offsets", .{st.len});
}

/// #1149: the focus and scroll offsets written for `zui dev`'s next run.
fn saveDev(ui: *Ui, io: std.Io) void {
    if (ui.dev_state_path.len == 0) return;
    var ids: [dev_state.max_scrolls]Id = undefined;
    var scrolls: [dev_state.max_scrolls]scroll_.Scroll = undefined;
    const n = ui.store.valuesOf(scroll_.Scroll, &ids, &scrolls);
    var buf: [dev_state.max_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    dev_state.write(&w, ui.input.focused, ids[0..n], scrolls[0..n]) catch return;
    std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ui.dev_state_path) orelse ".") catch |e| return log.info("dev: state not written: {t}", .{e});
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ui.dev_state_path, .data = w.buffered() }) catch |e| log.info("dev: state not written: {t}", .{e});
}

/// #888: zui's bundled sans as `faces` when the app set none, set up
/// once and owned by the `Ui`; nothing when it set its own.
fn defaultFaces(ui: *Ui) !void {
    if (ui.faces.len > 0 or ui.default_sans != null) return;
    if (comptime !app_options.bundled_sans) {
        if (!ui.warned_no_faces) log.warn("no fonts: text draws nothing; set ui.faces (zui.fonts.Sans, or fonts from zui.font.discovery)", .{});
        ui.warned_no_faces = true;
        return;
    }
    const s = try ui.gpa.create(@import("../font/sans.zig").Sans);
    errdefer ui.gpa.destroy(s);
    try s.init(ui);
    ui.default_sans = s;
}

/// Builds a frame `width` × `height` at `scale` for `window` with
/// `build(ctx, *Frame)`, and ends it (`Frame.end`: layers on top); keeps
/// its semantic tree. Every frame `run` builds goes through here, shown,
/// built off screen for the debug server, or the last before closing.
/// A node's edits from frames not shown (`Ui.edit_carry`).
pub const Carried = struct { window: WindowId, id: Semantics.Id, edits: []Semantics.TextEdit };

/// The most edits carried for one node: past it, the oldest are lost.
// ponytail: a window that never shows a frame (and builds many off
// screen) drops edits past this; screen readers reread on focus anyway.
const max_carried = 4096;

/// Keeps frame `f`'s large texts' edits until a frame of its window is
/// shown (`dropEdits`): they replace the window's carried ones, which
/// they hold.
fn keepEdits(ui: *Ui, f: *const Frame) error{OutOfMemory}!void {
    ui.dropEdits(f.window_id);
    for (f.semantics.nodes.items) |n| if (n.window) |w| if (w.edits.len > 0) {
        const from = w.edits.len -| max_carried;
        const edits = try ui.gpa.alloc(Semantics.TextEdit, w.edits.len - from);
        var done: usize = 0;
        errdefer {
            for (edits[0..done]) |e| ui.gpa.free(e.inserted);
            ui.gpa.free(edits);
        }
        for (edits, w.edits[from..]) |*e, src| {
            e.* = src;
            e.inserted = try ui.gpa.dupe(u8, src.inserted);
            done += 1;
        }
        try ui.edit_carry.append(ui.gpa, .{ .window = f.window_id, .id = n.id, .edits = edits });
    };
}

/// Forgets window `w`'s carried edits (all with null): its frame shown.
fn dropEdits(ui: *Ui, w: ?WindowId) void {
    var k: usize = 0;
    while (k < ui.edit_carry.items.len) {
        const c = ui.edit_carry.items[k];
        if (w != null and c.window != w.?) {
            k += 1;
            continue;
        }
        for (c.edits) |e| ui.gpa.free(e.inserted);
        ui.gpa.free(c.edits);
        _ = ui.edit_carry.swapRemove(k);
    }
}

fn buildFrame(ui: *Ui, window: anytype, focused: bool, width: f32, height: f32, scale: f32, ctx: anytype, comptime build: anytype) !Frame {
    var f = try ui.begin(width, height, scale);
    f.carried = ui.edit_carry.items;
    f.focused = focused;
    f.clipboard = .of(window);
    f.primary = .primaryOf(window);
    f.window = windowFrameOf(window);
    if (@hasDecl(@TypeOf(window.*), "canLayer")) f.layer_capable = window.canLayer();
    if (@hasDecl(@TypeOf(window.*), "canLock")) f.lock_capable = window.canLock();
    if (@hasDecl(@TypeOf(window.*), "canListForeign")) if (window.canListForeign()) {
        const W = @TypeOf(window.*);
        f.foreign_window = window;
        f.foreign_read = struct {
            fn read(w: *const anyopaque, arena: std.mem.Allocator) error{OutOfMemory}![]const platform_frame.ForeignWindow {
                const win: *const W = @ptrCast(@alignCast(w));
                return win.foreignWindows(arena); // empty until watched
            }
        }.read;
        f.foreign_activatable = window.canActivateForeign();
    };
    if (@hasDecl(@TypeOf(window.*), "outputList")) if (window.canListOutputs()) {
        const W = @TypeOf(window.*);
        f.outputs_window = window;
        f.outputs_read = struct {
            fn read(w: *const anyopaque, arena: std.mem.Allocator) error{OutOfMemory}![]const platform_frame.Output {
                const win: *const W = @ptrCast(@alignCast(w));
                return win.outputList(arena); // empty until watched
            }
        }.read;
    };
    // Portal dialogs this frame asks for open over its window
    // (xdg-foreign); none where the window can't say.
    if (builtin.os.tag == .linux) if (ui.desktop) |*d| {
        const W = @TypeOf(window.*);
        const handle = if (@hasDecl(W, "exportHandle")) window.exportHandle() catch null else null;
        // An X11 window's is its XID (`x11:`), Wayland's xdg-foreign's.
        d.setParentIn(if (@hasDecl(W, "handle_kind")) W.handle_kind else "wayland", handle);
    };
    // #1058: Windows' dialogs owned by the frame's window.
    if (builtin.os.tag == .windows) if (ui.desktop) |*d| {
        if (@hasField(@TypeOf(window.*), "hwnd")) d.setParentHwnd(@intFromPtr(window.hwnd));
    };
    // Popups on surfaces of their own, where the window has them.
    if (@hasDecl(@TypeOf(window.*), "syncPopups")) if (window.canPopup()) {
        f.popup_native = true;
        f.popup_places = try window.popupPlaces(f.arena);
    };
    const own_bar = ui.title_bar == .auto and f.window.decorations == .client and !f.window.state.fullscreen and !ui.splash;
    // zui's own frame (title bar, borders) at the window's scale: the
    // zoom is the app's content, as browsers and GNOME apps keep theirs.
    const zoomed = f.scale;
    f.scale = scale;
    const bar_h = if (own_bar) @min(height, window_widgets.titleBarHeight(&f)) else 0;
    f.scale = zoomed;
    f.client = .{ .x = 0, .y = bar_h, .w = width, .h = height - bar_h };
    // A drop from another app: its data, read by the window, is the
    // drag's payload.
    // (A frame has one drop at most: `takes`.) #1057 review: a drop the
    // window read as several kinds (no target had chosen) is all of them.
    if (@hasDecl(@TypeOf(window.*), "dropData")) for (f.events) |e| if (e == .drop) {
        const kinds = if (@hasDecl(@TypeOf(window.*), "dropKinds")) window.dropKinds() else 1;
        for (0..kinds) |_| {
            const d = window.dropData() orelse break;
            try ui.drags.dropData(d.kind, d.data);
            window.takeDrop();
        }
        break;
    };
    f.value_requests = if (ui.hold_events) .{} else ui.value_requests;
    f.close_requested = ui.close_asked and !ui.hold_events;
    // Its actions and messages follow its input (`noteFrame`).
    if (ui.debug) |d| d.hold();
    errdefer if (ui.debug) |d| d.release();
    try build(ctx, &f);
    if (f.zoom_to) |z| {
        if (ui.building == .main) ui.zoom = z else ui.window_zoom = z;
    }
    if (!ui.hold_events) ui.value_requests = .{};
    // An Edit menu's requests reach the field as its keys, next frame.
    var edits = f.edits.iterator();
    while (edits.next()) |op| ui.addEvent(editKey(op));
    // Held while frames ask (`keepAwake`), let go when one doesn't.
    ui.keep_awake = f.keep_awake;
    ui.awake_reason = f.awake_reason;
    try ui.syncAwake();
    // The tray shows what the main window's frames ask (`Frame.tray`).
    if (builtin.os.tag == .linux or builtin.os.tag == .windows) if (ui.desktop) |*d| if (ui.building == ui.windows.hearer()) {
        try ui.syncTray(d, &f);
    };
    if (builtin.os.tag == .linux or builtin.os.tag == .windows) if (ui.desktop) |*d| if (ui.building == ui.windows.hearer()) try syncShortcuts(d, &f);
    // #1149: a failing build `zui dev` sent, over the app's top.
    if (ui.debug) |d| if (ui.building == .main and d.devError().len > 0) {
        var shown = true;
        _ = try @import("../widgets/info_bar.zig").infoBar(&f, @src(), .{ .x = f.client.x, .y = f.client.y, .w = f.client.w, .h = f.client.h / 2 }, d.devError(), &shown, .{ .severity = .@"error", .closable = false, .max_height = f.client.h / 2 });
    };
    // The window's frame goes over the app's, taking presses first.
    f.scale = scale;
    if (own_bar) try window_widgets.titleBar(&f, @src(), .{ .x = 0, .y = 0, .w = width, .h = bar_h }, f.title orelse ui.title.items, .{});
    try window_widgets.resizeBorders(&f);
    try f.end();
    // The other app sees whether its drag would be taken here.
    if (@hasDecl(@TypeOf(window.*), "acceptDrag")) window.acceptDrag(ui.drags.accepted) catch |err| {
        log.warn("drag and drop: telling the other app failed: {t}", .{err});
    };
    if (@hasDecl(@TypeOf(window.*), "startDrag")) ui.dragOut(window, f.pointer, width, height);
    std.debug.assert(f.scopes.items.len == 0); // a pushId without popId
    std.debug.assert(f.semantics.open.items.len == 0); // a beginNode without endNode
    ui.semantics = f.semantics.nodes.items;
    try ui.keepEdits(&f);
    ui.drawn = f.list.commands.items;
    ui.drawn_popups = f.native_layers.items;
    ui.drawn_inactive = f.inactive_until;
    ui.edit_caps = editCaps(ui.semantics, f.input.?.focused, ui.edit_caps);
    ui.semantics_size = .{ .width = @intFromFloat(width), .height = @intFromFloat(height), .scale = scale };
    if (ui.debug) |d| ui.noteFrame(d, &f);
    return f;
}

/// Tells the debug server (#943) the input frame `f` took and where the
/// focus went: nothing routed to a password field (its keys too), nor
/// keys or text to a widget the tree doesn't show.
fn noteFrame(ui: *Ui, d: *DebugServer, f: *const Frame) void {
    const window = @backingInt(ui.building);
    d.held = false; // the input first, then what its widgets did
    if (!ui.hold_events) for (f.events, 0..) |e, n| {
        const to = if (f.targets.len == f.events.len) f.targets[n] else Id.none;
        if (to != .none) {
            if (std.mem.indexOfScalar(Id, f.sensitive.items, to) != null) continue;
            const node = nodeOf(ui.semantics, to);
            if (node) |x| if (x.role == .password_input) continue;
            if (node == null and (e == .key or e == .text or e == .preedit)) continue;
        }
        d.note(.{ .input = .{ .window = window, .event = e } });
    };
    d.release();
    const focused = ui.input.focused;
    const node = if (focused == .none) null else nodeOf(ui.semantics, focused);
    // Unchanged, unless it has the node it lacked when told.
    if (focused == ui.debug_focus and (ui.debug_focus_found or node == null)) return;
    ui.debug_focus = focused;
    ui.debug_focus_found = node != null;
    d.note(.{ .focus = .{ .window = window, .role = if (node) |x| x.role else null, .label = if (node) |x| x.label else "" } });
}

/// Tells the debug server (#943 review) the keyboard moved between the
/// app's windows: the one losing it first (one closed since, nothing).
fn noteKeyboard(ui: *Ui, d: *DebugServer) void {
    const now = ui.windows.focused;
    const was = ui.debug_keyboard;
    if (now == was) return;
    ui.debug_keyboard = now;
    if (was) |x| if (ui.windows.isOpen(x)) d.note(.{ .window = .{ .window = @backingInt(x), .open = true, .active = false } });
    if (now) |x| d.note(.{ .window = .{ .window = @backingInt(x), .open = true, .active = true } });
}

fn nodeOf(nodes: []const Semantics.Node, id: Id) ?*const Semantics.Node {
    for (nodes) |*x| if (x.id == id) return x;
    return null;
}

/// The portals' answers a frame hears, as the debug server is told them
/// (#943): what was asked and how it went, never what came with it.
fn notePortals(d: *DebugServer, window: u32, opened: []const Opened, chosen: []const Chosen, picked: []const PickedColor, setups: []const PrintSetup, printed: []const Printed, actions: []const NotificationAction, answers: []const secrets.Answer) void {
    for (opened) |o| d.note(.{ .portal = .{ .window = window, .what = "open", .outcome = @tagName(o.result) } });
    for (chosen) |c| d.note(.{ .portal = .{ .window = window, .what = "file_chooser", .outcome = @tagName(c.result) } });
    for (picked) |p| d.note(.{ .portal = .{ .window = window, .what = "pick_color", .outcome = @tagName(p.result) } });
    for (setups) |p| d.note(.{ .portal = .{ .window = window, .what = "print_setup", .outcome = @tagName(p.result) } });
    for (printed) |p| d.note(.{ .portal = .{ .window = window, .what = "print", .outcome = @tagName(p.result) } });
    for (actions) |_| d.note(.{ .portal = .{ .window = window, .what = "notification", .outcome = "action" } });
    for (answers) |a| {
        const outcome = if (a.result) |_| "ok" else |err| @errorName(err);
        d.note(.{ .portal = .{ .window = window, .what = switch (a.op) {
            inline else => |op| "secret_" ++ @tagName(op),
        }, .outcome = outcome } });
    }
}

/// Holds off what any window's last frame asked (`Frame.keepAwake`):
/// the union, with the first reason among them, this window's first.
/// The window being built has its own in `ui`, every other open one in
/// its `PerWindow` (the main one's too, while another's is in `ui`).
fn syncAwake(ui: *Ui) error{OutOfMemory}!void {
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return;
    const d = if (ui.desktop) |*d| d else return;
    var what = ui.keep_awake;
    var reason = ui.awake_reason;
    for (ui.windows.open.items) |x| if (!x.state.keep_awake.none()) {
        what = what.with(x.state.keep_awake);
        if (reason.len == 0) reason = x.state.awake_reason;
    };
    try d.inhibit(what, reason);
}

/// Hands the app's drag to the platform once the pointer leaves the
/// window (`pointer`: the frame's, in pixels, `width` × `height`), if its
/// kind goes out (`drag.exportable`); tried once a drag. Tells the
/// platform when Escape cancelled one that went out.
fn dragOut(ui: *Ui, window: anytype, pointer: ?Event.Point, width: f32, height: f32) void {
    if (ui.drags.cancel_out) {
        ui.drags.cancel_out = false;
        window.cancelDrag();
    }
    const a = if (ui.drags.active) |*a| a else return;
    // Review of #795: one another window handed over is that window's.
    if (a.outside or a.tried or a.from != null) return;
    const p = pointer orelse return;
    if (p.x >= 0 and p.y >= 0 and p.x < width and p.y < height) return;
    a.tried = true;
    // #795: a kind of the app's own goes out only toward its other
    // windows, with no data (they have it, `own_drag`); other apps see a
    // type they don't know.
    const exportable = drag.exportable(a.kind);
    if (!exportable and !ui.hasOtherWindows()) return;
    const data: []const u8 = if (exportable) a.data else "";
    // Review of #795: the copy the other windows take kept first, so a
    // drag handed out always has it; none for them, the drag stays in.
    var kept: ?OwnDrag = null;
    if (ui.hasOtherWindows()) {
        const kind = ui.gpa.dupe(u8, a.kind) catch return;
        const copy = ui.gpa.dupe(u8, a.data) catch {
            ui.gpa.free(kind);
            return;
        };
        kept = .{ .window = ui.building, .kind = kind, .data = copy, .actions = a.actions };
    }
    a.exported = window.startDrag(&.{.{ .mime = a.kind, .data = data }}, a.actions, a.icon) catch |err| blk: {
        log.warn("drag and drop: handing a drag to other apps failed: {t}", .{err});
        break :blk false;
    };
    const k = kept orelse return;
    if (!a.exported) {
        ui.gpa.free(k.kind);
        ui.gpa.free(k.data);
        return;
    }
    ui.dropOwnDrag();
    ui.own_drag = k;
}

/// #795: a drag one of the app's windows handed out (`Ui.own_drag`).
pub const OwnDrag = struct { window: WindowId, kind: []u8, data: []u8, actions: drag.Actions };

fn dropOwnDrag(ui: *Ui) void {
    const o = ui.own_drag orelse return;
    ui.gpa.free(o.kind);
    ui.gpa.free(o.data);
    ui.own_drag = null;
}

/// Whether the app has a window open besides the one being built.
fn hasOtherWindows(ui: *const Ui) bool {
    if (ui.building != .main and !ui.windows.main_gone) return true;
    for (ui.windows.open.items) |x| if (x.id != ui.building and !x.close_now and !x.lock) return true;
    return false;
}

/// How many of `q`'s events one frame takes: all of them, unless a drop
/// (or a left release) is followed by another drop, a new drag from
/// another app or a drag out's end, or a left release by another left
/// press; then those up to it. So a frame holds at most one click, and
/// a widget clicked before another (or twice) hears each click in a
/// frame of its own, in order (#534): widgets keep one click a frame.
fn takes(q: *const event.Queue) usize {
    var ended = false;
    var released = false;
    for (0..q.len) |k| switch (q.items[(q.head + k) % event.Queue.capacity]) {
        .drop => {
            if (ended) return k;
            ended = true;
        },
        .pointer_button => |b| if (b.button == .left) {
            if (b.pressed and released) return k;
            if (!b.pressed) {
                ended = true;
                released = true;
            }
        },
        .drag_enter => if (ended) return k,
        // A drag out brought back and dropped: its targets take the drop
        // before the platform's end of it is heard.
        .drag_end => if (ended) return k,
        else => {},
    };
    return q.len;
}

/// Where `e` lets a drag go: the left button up for the app's own, the
/// drop for another app's (a click while its data is read isn't it);
/// null for other events.
fn releases(e: Event, outside: bool) ?Event.Point {
    return switch (e) {
        .pointer_button => |b| if (!outside and b.button == .left and !b.pressed) .{ .x = b.x, .y = b.y } else null,
        .drop => |p| if (outside) p else null,
        else => null,
    };
}

/// Whether frame `f` took input or an answer that can change the app's
/// state mid-build: `run` builds it again without them before showing it.
fn tookInput(f: *const Frame) bool {
    return actsOn(f.events) or f.debug_fired or f.value_requests.len > 0 or f.opened.len > 0 or f.chosen.len > 0 or f.picked_colors.len > 0 or f.print_setups.len > 0 or f.printed.len > 0 or f.notification_actions.len > 0 or f.activations.len > 0 or f.tray_events.len > 0 or f.global_shortcuts.len > 0 or f.secrets.len > 0 or f.launch_tokens.len > 0 or
        f.fetched.len > 0 or f.chunks.len > 0 or f.server_events.len > 0 or f.socket_events.len > 0 or f.downloaded.len > 0 or f.signed_in.len > 0 or f.timers.len > 0 or f.fds.len > 0 or f.posts.len > 0 or f.exits.len > 0;
}

/// #1145: whether a list holds a filtered or backdrop group (drawn on
/// one thread, `software.renderThreaded`).
fn filteredList(cmds: []const DrawList.Command) bool {
    for (cmds) |cmd| if (cmd == .push_group and (cmd.push_group.filter.len > 0 or cmd.push_group.backdrop.len > 0)) return true;
    return false;
}

/// #1142: the reasons a frame's own content says it was built for:
/// answers and the app's sources it heard.
fn reasonsOf(f: *const Frame) stats_.Reasons {
    return .{
        .source = f.timers.len > 0 or f.fds.len > 0 or f.posts.len > 0 or f.exits.len > 0,
        .net = f.fetched.len > 0 or f.chunks.len > 0 or f.server_events.len > 0 or f.socket_events.len > 0 or f.downloaded.len > 0 or f.signed_in.len > 0,
        .portal = f.opened.len > 0 or f.chosen.len > 0 or f.picked_colors.len > 0 or f.print_setups.len > 0 or f.printed.len > 0 or f.notification_actions.len > 0 or f.activations.len > 0 or f.tray_events.len > 0 or f.global_shortcuts.len > 0 or f.secrets.len > 0 or f.launch_tokens.len > 0,
    };
}

/// Whether `events` hold input widgets act on (presses, keys, text,
/// scrolls, pastes), which can change the app's state mid-build.
fn actsOn(events: []const Event) bool {
    for (events) |e| switch (e) {
        .pointer_button, .scroll, .key, .text, .preedit, .paste, .drop, .drag_end, .touch, .gesture, .pen => return true,
        else => {},
    };
    return false;
}

/// Starts the window list the first time a frame asks for it
/// (`Frame.foreignWindows`), and focuses the listed window a frame
/// asked for (`activate`).
fn syncForeign(ui: *Ui, window: anytype, f: *const Frame, activate: ?platform_frame.ForeignWindow.Id) !void {
    if ((f.foreign_asked or ui.windows.foreign_want) and !ui.foreign_asked) {
        ui.foreign_asked = true;
        if (window.canListForeign()) {
            try window.watchForeign();
        } else if (!ui.foreign_logged) {
            ui.foreign_logged = true;
            log.info("the compositor lists no other windows: no window list", .{});
        }
    }
    if (activate) |id| _ = try window.activateForeign(id);
}

/// Starts listing the outputs the first time a frame asks for them
/// (`Frame.outputs`) and the system can list them (a later frame's ask
/// when it can't yet).
fn syncOutputs(ui: *Ui, window: anytype, f: *const Frame) !void {
    if ((f.outputs_asked or ui.windows.outputs_want) and !ui.outputs_asked and window.canListOutputs()) {
        try window.watchOutputs();
        ui.outputs_asked = true;
    }
}

/// Whether `k` types something: letters, digits, space, punctuation,
/// Enter, Tab, Backspace (what a global shortcut without Ctrl, Alt or
/// Super would steal from every other app).
fn typesText(k: @import("../platform/key.zig").Key) bool {
    const n = @tagName(k);
    if (n.len == 1) return true; // a..z, 0..9
    return switch (k) {
        .space, .enter, .tab, .backspace, .delete, .minus, .equal, .comma, .period, .slash, .semicolon, .apostrophe, .grave, .bracket_left, .bracket_right, .backslash => true,
        else => false,
    };
}

/// Sends the desktop the shortcuts frame `f` asked to bind
/// (`Frame.globalShortcuts`): each action with a shortcut, by name.
fn syncShortcuts(d: *Desktop, f: *const Frame) error{OutOfMemory}!void {
    // Windows' own type: the portal's would bring its Linux tests there.
    const Shortcut = if (builtin.os.tag == .windows) @import("../platform/win32/services.zig").Shortcut else @import("../platform/portal/GlobalShortcuts.zig").Shortcut;
    var list: std.ArrayList(Shortcut) = .empty;
    for (f.global_ask) |a| if (a.shortcut) |s| {
        // #1138: its modifiers as pressed (`primary` resolved); one that
        // would take a key as typed everywhere (no Ctrl, Alt or Super)
        // never bound system wide.
        const mods = s.effective();
        if (!mods.ctrl and !mods.alt and !mods.super and typesText(s.key)) {
            log.warn("global shortcut {s} left out: {f} alone would take that key from every app; give it Ctrl, Alt or Super", .{ a.name, s });
            continue;
        }
        try list.append(f.arena, .{ .id = a.name, .description = a.label, .trigger = try std.fmt.allocPrint(f.arena, "{f}", .{s}), .key = s.key, .mods = mods });
    };
    try d.setShortcuts(list.items);
}

/// Sends the desktop what frame `f` asked of the tray (`Frame.tray`):
/// its menu flattened, its icon drawn (when it changed), or none.
fn syncTray(ui: *Ui, d: *Desktop, f: *const Frame) error{OutOfMemory}!void {
    const t = f.tray_item orelse return d.setTray(null);
    var icons_now: []const @import("../platform/portal/tray.zig").Pixmap = &.{};
    if (t.icon) |ic| {
        if (ui.rasterizer == null) ui.rasterizer = try Rasterizer.init(ui.gpa, 1, 1);
        const maps = try ui.tray_icon.get(ui.gpa, ic, t.icon_color orelse f.theme.colors.text, &ui.rasterizer.?, &ui.glyphs);
        icons_now = try f.arena.dupe(@TypeOf(maps[0]), &maps);
    }
    try d.setTray(.{
        .id = t.id,
        .title = t.title,
        .status = t.status,
        .category = t.category,
        .icon_name = t.icon_name,
        .icons = icons_now,
        .tooltip = t.tooltip,
        .tooltip_body = t.tooltip_body,
        .menu = try tray_.entries(f.arena, t.menu),
    });
}

/// Reads the system's time zone (`time.loadLocal`: `TZ` and `TZDIR` in
/// `env`, else `/etc/localtime`) for `Frame.zone`, `Frame.today` and
/// the date picker's "Today"; called again, reads it again, and `run`
/// builds every window in it (`Frame.zone_changed`). `run` reads
/// it once from its window's environment (`Window.openFromEnv`) when
/// the app hasn't: call this to read another environment, or again
/// after a change. Where it can't be read (logged at info; Windows and
/// macOS until #584 and #585), frames are in UTC. Reads one small
/// file, at once. With `TZ` unset in `env` the zone is
/// `/etc/localtime`'s, and `run` follows it (`zone_follows`): read again
/// when timedate1 on the system bus says it changed, else when the file
/// changed, checked every `zone_recheck_ms`; frames hear it
/// (`Frame.zone_changed`).
pub fn loadLocalZone(ui: *Ui, env: *const std.process.Environ.Map) error{OutOfMemory}!void {
    // Stamped first: a change while it's read shows at the next check.
    const stamp = time.local.stamp(ui.zone_options.localtime);
    const found = try time.loadLocal(ui.gpa, env, ui.zone_options);
    if (ui.local_zone) |*l| l.deinit(ui.gpa);
    ui.local_zone = found;
    ui.zone_follows = builtin.os.tag == .linux and env.get("TZ") == null;
    ui.zone_stamp = stamp;
    ui.zone_reloaded = true;
}

/// The local zone followed (`zone_follows`): timedate1 said it changed,
/// or `/etc/localtime` changed since it was last checked, every
/// `zone_recheck_ms` (a bus without timedated, a link moved by hand):
/// read it again. True when it was. timedate1 is read whether followed
/// or not, so its fd never stays readable.
fn followZone(ui: *Ui) error{OutOfMemory}!bool {
    if (builtin.os.tag != .linux) return false;
    const said = if (ui.timedate) |*t| try t.poll() else false;
    if (!ui.zone_follows) return false;
    if (said) {
        ui.zone_checked_ms = ui.clock_ms;
        try ui.reloadZone();
        return true;
    }
    const last = ui.zone_checked_ms orelse {
        ui.zone_checked_ms = ui.clock_ms;
        return false;
    };
    if (ui.clock_ms -| last < zone_recheck_ms) return false;
    ui.zone_checked_ms = ui.clock_ms;
    if (time.local.stamp(ui.zone_options.localtime) == ui.zone_stamp) return false;
    try ui.reloadZone();
    return true;
}

/// Reads the followed zone again: `/etc/localtime` (`TZ` was unset).
fn reloadZone(ui: *Ui) error{OutOfMemory}!void {
    var none: std.process.Environ.Map = .init(ui.gpa);
    defer none.deinit();
    try ui.loadLocalZone(&none);
    log.info("the time zone changed: {s}", .{ui.local_zone.?.zone.id()});
}

/// How often, on the frame clock, `run` checks `/etc/localtime` for a
/// change when there's no timedate1 to say so: 5 minutes.
pub const zone_recheck_ms = 5 * 60 * 1000;

/// Connects to the desktop's portals over the session bus named in
/// `env`, reads its settings into `system` and follows them from then
/// on (`run` polls; `theme` follows unless `follow_system` is off), and
/// is what `Frame.openUri`, `Frame.keepAwake` and `Frame.notify` go
/// through.
/// Without a session bus or a portal the app runs on its own settings
/// (logged at info). Blocks up to 3 s while the bus answers, usually a
/// few ms. Does nothing off Linux.
pub fn connectDesktop(ui: *Ui, env: *const std.process.Environ.Map) error{OutOfMemory}!void {
    if (ui.desktop != null) return;
    if (builtin.os.tag == .windows) {
        ui.desktop = try Desktop.open(ui.gpa, &ui.waker); // #1058: `env` unread
        return;
    }
    if (builtin.os.tag != .linux) return;
    ui.desktop = try Desktop.open(ui.gpa, env, &ui.system);
    ui.followSystem(.{});
}

/// Makes this launch the app's one instance, or hands `args` (the
/// command line's files, relative to the working directory, or URIs) to
/// the one running, before the window opens: `handed_off` means exit
/// now, without a window. Connects to the session bus as
/// `connectDesktop` does, then asks it for `app_id` (a reverse DNS app
/// id, as `.desktop` files are named). Owned: `first`, and other
/// launches' calls (`org.freedesktop.Application`, at `/` and the id
/// with dots as slashes) come in later frames' `activations`. Taken:
/// `Open` with the files (`Activate` with none) on the running one,
/// arguments with the app's `url_schemes` as the URIs they are,
/// with the launcher's xdg-activation token (`XDG_ACTIVATION_TOKEN` in
/// `env`) and X11 startup id (`DESKTOP_STARTUP_ID`, #931: the token when
/// there's no xdg-activation one), and `handed_off`. No bus, an id that isn't one, or a running
/// instance that doesn't answer: `first` (logged at info): the app runs
/// on its own. Blocks while the bus answers, at most a few seconds.
/// Off Linux: `first`.
// ponytail: the token is only the one the launcher put in the
// environment; a second launch from a terminal has none, and the
// running window may then not come to the front. Asking the
// compositor for a token (xdg_activation_v1.get_activation_token)
// needs a Wayland connection and a recent input serial, which a launch
// without a window has not.
// ponytail: Linux only; Windows' and macOS' own single-instance ways
// (a named mutex and a pipe, NSApplication's open events) come with
// those backends (#467, #468).
pub fn singleInstance(ui: *Ui, env: *const std.process.Environ.Map, app_id: []const u8, args: []const []const u8) error{OutOfMemory}!Instance {
    if (ui.app_id.len == 0) { // #944: the debug socket's name
        ui.gpa.free(ui.app_id_copy);
        ui.app_id_copy = try ui.gpa.dupe(u8, app_id);
        ui.app_id = ui.app_id_copy;
    }
    if (builtin.os.tag == .windows) {
        try ui.connectDesktop(env);
        const d = if (ui.desktop) |*d| d else return .first;
        return d.claim(app_id, args, ui.url_schemes); // #1060
    }
    if (builtin.os.tag != .linux) return .first;
    for (ui.url_schemes) |s| if (!application.validScheme(s)) log.warn("{s} isn't a URL scheme an app may declare (reverse DNS, RFC 8252 §7.1): ignored", .{s});
    try ui.connectDesktop(env);
    const d = if (ui.desktop) |*d| d else {
        log.info("no session bus: {s} runs as an instance of its own", .{app_id});
        return .first;
    };
    d.url_schemes = ui.url_schemes;
    const linux = std.os.linux;
    var cwd_buf: [linux.PATH_MAX]u8 = undefined;
    const rc = linux.getcwd(&cwd_buf, cwd_buf.len);
    // The length with its nul; none (a removed directory): files resolve from /.
    const cwd = if (linux.errno(rc) == .SUCCESS and rc > 0) cwd_buf[0 .. rc - 1] else "/";
    var arena: std.heap.ArenaAllocator = .init(ui.gpa);
    defer arena.deinit();
    d.hand_off_environ = try handOffEnviron(ui, arena.allocator(), env);
    defer d.hand_off_environ = &.{};
    // #931: an X11 launcher's startup id, GApplication's
    // desktop-startup-id: the running window comes forward at its time
    // and the launcher's busy cursor ends.
    d.hand_off_startup_id = env.get("DESKTOP_STARTUP_ID") orelse "";
    defer d.hand_off_startup_id = "";
    return d.claim(app_id, args, cwd, env.get("XDG_ACTIVATION_TOKEN") orelse "");
}

/// #666: the environment a second launch hands on, `KEY=value` each:
/// none unless the app asked (`send_environment`), as GApplication's
/// `SEND_ENVIRONMENT`: it may hold secrets, and goes to whoever owns
/// the app's name on the bus.
fn handOffEnviron(ui: *const Ui, arena: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}![]const []const u8 {
    if (!ui.send_environment) return &.{};
    var environ: std.ArrayList([]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |e| try environ.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }));
    return environ.items;
}

test "#666: a second launch hands on its environment only when the app asked" {
    var ui: Ui = undefined;
    ui.send_environment = false;
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("AWS_SECRET_ACCESS_KEY", "s3cr3t");
    try map.put("PATH", "/usr/bin");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(0, (try handOffEnviron(&ui, arena.allocator(), &map)).len);
    ui.send_environment = true;
    try testing.expectEqual(2, (try handOffEnviron(&ui, arena.allocator(), &map)).len);
}

/// The window's own reading of the desktop's settings (`systemSettings`,
/// a Windows window's) taken into `system` and the theme when its
/// `system_changes` moved since `seen`; true when they were.
fn windowSystem(ui: *Ui, window: anytype, seen: *?u32) bool {
    const W = @TypeOf(window.*);
    if (!@hasDecl(W, "systemSettings")) return false;
    if (seen.* == window.system_changes) return false;
    seen.* = window.system_changes;
    const s = window.systemSettings() orelse return false;
    const was = ui.system;
    ui.system = s;
    ui.followSystem(was);
    return true;
}

/// Puts the desktop's color scheme and accent into `theme`, unless the
/// app keeps its own (`follow_system`) or neither differs from `was`
/// (what the desktop said before; `.{}` when it said nothing yet): an
/// accent it unset leaves the theme, an app's theme stays until the
/// desktop says something.
fn followSystem(ui: *Ui, was: System) void {
    const s = ui.system;
    if (!ui.follow_system or (s.color_scheme == was.color_scheme and std.meta.eql(s.accent, was.accent))) return;
    var t: Theme = if (s.color_scheme == .light) .light else .dark;
    if (s.accent) |a| t = t.withAccent(a);
    ui.theme = t;
}

test "the desktop unsetting its accent takes it out of the theme, even when it was all it said" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.theme = .light; // the app's own
    ui.followSystem(.{});
    try testing.expectEqual(Theme.light, ui.theme); // the desktop said nothing
    ui.system.accent = .hex(0xed5b00);
    ui.followSystem(.{});
    try testing.expectEqual(Theme.dark.withAccent(.hex(0xed5b00)), ui.theme);
    const was = ui.system;
    ui.system.accent = null;
    ui.followSystem(was);
    try testing.expectEqual(Theme.dark, ui.theme);
}

/// Asks `run` for a new frame: from any thread (a background job that
/// finished), any number of times; never blocks. A sleeping loop wakes
/// at once (Linux; elsewhere at the next event, see core/wake.zig).
pub fn wake(ui: *Ui) void {
    ui.waker.wake();
}

/// Asks for another window of the app (`Windows.openWindow`), before
/// `run` or from any frame (`Frame.openWindow`). `run` opens it on the
/// window it drives (`openWindow` of the platform's window: another
/// toplevel on the same Wayland connection, another headless window) and
/// builds its frames with the app's `build`.
pub fn openWindow(ui: *Ui, opts: WindowOptions) error{ OutOfMemory, TooManyWindows }!WindowId {
    return ui.windows.openWindow(opts);
}

/// Asks to lock the session (#808) on `run`'s next turn: before `run`,
/// on its thread (a plain write: not from another thread while `run`
/// goes, it wakes nothing). Inside a frame, `Frame.lockSession`. With a
/// window of no surface of its own (#925, `connect`) the lock's
/// surfaces are all the app shows.
pub fn lockSession(ui: *Ui) void {
    ui.windows.lock_ask = true;
}

/// The platform window of `id`, a window `run` opened, as type `W` (the
/// type of the window `run` was given): to inject into it in tests, or
/// call what zui doesn't (`setAppId`). Null for the main window (the
/// app has it), one not open yet or closed, or another type. For
/// `zui.Window` (#789: Wayland's or X11's) a `zui.Window.Ref`, the
/// backend's window.
pub fn platformWindow(ui: *const Ui, comptime W: type, id: WindowId) ?PlatformRef(W) {
    const x = ui.windows.find(id) orelse return null;
    if (comptime isSystemWindow(W)) {
        const u = @typeInfo(W).@"union";
        inline for (u.field_names, u.field_types) |name, T| {
            if (x.kind == kindOf(T)) return @unionInit(W.Ref, name, @ptrCast(@alignCast(x.window)));
        }
        return null;
    }
    if (x.kind != kindOf(W)) return null;
    return @ptrCast(@alignCast(x.window));
}

/// What `platformWindow` gives for `W`.
fn PlatformRef(comptime W: type) type {
    return if (isSystemWindow(W)) W.Ref else *W;
}

fn isSystemWindow(comptime W: type) bool {
    return @typeInfo(W) == .@"union" and @hasDecl(W, "system_window");
}

/// Hands `p` (a worker's result) to the next frame (`Frame.posts`) and
/// wakes `run`. From any thread; never blocks for long, never
/// allocates. `QueueFull` when `Sources.max_posts` wait.
pub fn post(ui: *Ui, p: Sources.Post) error{QueueFull}!void {
    try ui.sources.post(p);
    ui.waker.wake();
}

/// Frees everything the UI holds.
pub fn deinit(ui: *Ui) void {
    if (ui.debug_owned) |s| {
        s.deinit();
        ui.gpa.destroy(s);
    }
    ui.gpa.free(ui.app_id_copy);
    ui.values.deinit();
    ui.counts.deinit();
    ui.profile.deinit();
    ui.inspector.deinit();
    ui.gpa.free(ui.dev_state_path);
    ui.methods.deinit();
    ui.reads.deinit();
    // A `Resource` or `Persisted` left attached would be polled after it went.
    std.debug.assert(ui.pollers.items.len == 0);
    ui.pollers.deinit(ui.gpa);
    if (ui.default_sans) |s| ui.gpa.destroy(s);
    if (ui.local_zone) |*l| l.deinit(ui.gpa);
    if (ui.timedate) |*t| t.deinit();
    ui.sign_in.deinit();
    // Assets first: a URL asset's request is withdrawn from a live Net (#1130).
    ui.assets.deinit();
    ui.net.deinit();
    ui.windows.deinit();
    if (ui.desktop) |*d| d.deinit();
    ui.waker.deinit();
    ui.sources.deinit();
    ui.arena.deinit();
    ui.glyphs.deinit();
    ui.images.deinit();
    ui.runs.deinit();
    ui.icon_paths.deinit();
    ui.ranks.deinit();
    ui.tray_icon.deinit(ui.gpa);
    ui.store.deinit();
    ui.input.deinit();
    ui.drags.deinit();
    ui.dropOwnDrag();
    ui.damage.deinit(ui.gpa);
    deinitPopupDamage(&ui.popup_damage, ui.gpa);
    ui.title.deinit(ui.gpa);
    ui.dropEdits(null);
    ui.edit_carry.deinit(ui.gpa);
    if (ui.rasterizer) |*r| r.deinit(ui.gpa);
    ui.render_threads.deinit(ui.gpa);
}

/// Hands `e` to the next frame (`Frame.events`).
/// Shift with a wheel scrolls sideways, as GTK's, Qt's and browsers':
/// a wheel's vertical move (no horizontal part) becomes horizontal,
/// notches too. A touchpad's moves (`finger`, `continuous`) have their
/// own sideways part and are left as they are.
fn shiftScroll(sc: Event.Scroll) Event.Scroll {
    if (!sc.mods.shift or sc.x != 0 or sc.steps_x != 0) return sc;
    if (sc.source == .finger or sc.source == .continuous) return sc;
    var out = sc;
    out.x = sc.y;
    out.steps_x = sc.steps_y;
    out.y = 0;
    out.steps_y = 0;
    return out;
}

test "Shift+wheel scrolls sideways; a touchpad's and an unshifted one's stay" {
    const down: Event.Scroll = .{ .x = 0, .y = 15, .steps_y = 1, .source = .wheel, .mods = .{ .shift = true } };
    const s = shiftScroll(down);
    try testing.expectEqual(@as(f32, 15), s.x);
    try testing.expectEqual(@as(f32, 0), s.y);
    try testing.expectEqual(@as(f32, 1), s.steps_x);
    try testing.expect(s.mods.shift);
    var pad = down;
    pad.source = .finger;
    try testing.expectEqual(@as(f32, 15), shiftScroll(pad).y);
    var plain = down;
    plain.mods = .{};
    try testing.expectEqual(@as(f32, 15), shiftScroll(plain).y);
    var tilt = down;
    tilt.x = 4;
    try testing.expectEqual(@as(f32, 15), shiftScroll(tilt).y);
}

pub fn addEvent(ui: *Ui, e: Event) void {
    switch (e) {
        // The first finger taps and scrolls (`touch.zig`); widgets hear
        // a pointer.
        .touch => |t| ui.touches.feed(t, ui.clock_ms, ui.scale, !(ui.reduced_motion orelse ui.system.reduceMotion()), &ui.pending),
        // A pen is heard as itself (pressure, tilt...), then as a pointer.
        .pen => |p| {
            if (ui.touches.active()) ui.touches.reset(); // the pen has the pointer: a finger or fling lets go
            ui.pending.push(e);
            ui.pending.push(p.pointer());
        },
        // The mouse has the pointer: a finger held or a fling lets go
        // (its scrolls would go where the mouse is, its lift take the
        // mouse's pointer away), the pointer left to the mouse.
        .pointer_enter, .pointer_motion, .pointer_button => {
            if (ui.touches.active()) ui.touches.reset();
            ui.pending.push(e);
        },
        .scroll => |sc| {
            if (ui.touches.active()) ui.touches.reset();
            ui.pending.push(.{ .scroll = shiftScroll(sc) });
        },
        // The mouse leaving while a finger has the pointer (unplugged
        // mid-drag): the pointer is the finger's, which leaves as it
        // lifts.
        .pointer_leave => if (!ui.touches.active()) ui.pending.push(e),
        .resize => |r| {
            if (ui.touches.scale == 0) ui.touches.scale = ui.scale;
            ui.touches.rescale(r.scale);
            ui.pending.push(e);
        },
        else => ui.pending.push(e),
    }
}

/// Ends `f` and draws it into a bitmap of its own size from `gpa`, over
/// the theme's background (#1024): a screen off any window, for a
/// thumbnail (shrink it with `media.thumbnail`) or a PNG (`png.encode`).
/// Long work: on `run`'s `Io` through a `zui.Task`, the frame begun with
/// a `Ui` of its own (one `Ui` builds on one thread).
pub fn toBitmap(ui: *Ui, f: *Frame, gpa: std.mem.Allocator) (software.Error || error{OutOfMemory})!Bitmap {
    try f.end();
    const w = std.math.cast(i32, @as(i64, @intFromFloat(@max(0, f.width)))) orelse return error.OutOfMemory;
    const h = std.math.cast(i32, @as(i64, @intFromFloat(@max(0, f.height)))) orelse return error.OutOfMemory;
    const px = try gpa.alloc(u32, @as(usize, @intCast(w)) * @as(usize, @intCast(h)));
    errdefer gpa.free(px);
    var b: Bitmap = .{ .pixels = px, .width = w, .height = h, .stride = @intCast(w) };
    b.clear(f.theme.colors.background);
    try ui.render(f, &b);
    return b;
}

/// Draws a built frame into `target`.
pub fn render(ui: *Ui, f: *const Frame, target: *Bitmap) software.Error!void {
    try ui.renderArea(f, target, .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height });
}

/// Draws the part of a built frame in `area` into `target`.
pub fn renderArea(ui: *Ui, f: *const Frame, target: *Bitmap, area: Damage.Area) software.Error!void {
    if (ui.rasterizer == null) ui.rasterizer = try Rasterizer.init(ui.gpa, 1, 1);
    try software.renderThreaded(ui.gpa, f.list.commands.items, target, area, &ui.rasterizer.?, &ui.glyphs, &ui.images, &ui.render_threads);
}

/// Runs the frame loop on `window` until the user closes it (or, with
/// `confirm_close`, until the app agrees: `Frame.closeWindow`), calling
/// `build(ctx, *Frame)` whenever a new frame is needed. `io` times each
/// frame for the `core` debug log.
///
/// `window` is a pointer to a platform window: `zui.Window` (Wayland's,
/// platform/wayland/Window.zig, or X11's, platform/x11/Window.zig), one
/// of those, or a headless one (platform/headless/Window.zig). This is the platform seam: any type
/// with their methods (`nextEvent`, `frame`, `present`, `wait`, ...)
/// works, checked at compile time.
///
/// Several windows: the app's other windows (`openWindow`) are opened
/// from `window` (its `openWindow`) and driven by the same loop, one
/// wait for all; `build` is called for each, `Frame.window_id` saying
/// which. The main window goes first each turn, so the global answers
/// (timers, posts, portals' answers) it alone hears are in before the
/// others are built; a frame that took input has every other window
/// built again. Any window may close first (#563): once the main one
/// did, the first other still open hears those answers, and `run`
/// returns when the last closes. Windows still open when `run` returns
/// stay for the next `run` (on the same type of window) or `deinit`,
/// which closes them.
///
/// No main window (#925): a platform window with no surface of its own
/// (Wayland's `connect`, `connectFromEnv`; headless `connect`) is a
/// main window closed from the start: the layer surfaces
/// (`openWindow(.{ .layer })`) or the session lock (`lockSession`)
/// asked before `run` are all it builds, the first open hearing what is
/// no window's; it returns once none is open nor asked for and no lock
/// is asked or held, after its first turn when nothing was asked. A
/// layer the compositor closes before its first configure (no output
/// yet, at login) fails to open: with nothing else asked, `run`
/// returns at startup.
// ponytail: a layer failing for want of an output isn't waited on;
// keep it queued until an output comes, as `syncLock` waits for one,
// if a login-time panel needs it.
pub fn run(ui: *Ui, io: std.Io, window: anytype, ctx: anytype, comptime build: anytype) !void {
    const W = @TypeOf(window.*);
    // `zui.Window`, Wayland's or X11's (#789): its backend, once, so
    // what follows sees that type's own methods.
    if (comptime isSystemWindow(W)) switch (window.*) {
        inline else => |*b| return ui.run(io, b, ctx, build),
    };
    try ui.defaultFaces();
    var main: Loop = .{ .focused = isFocused(window) };
    // The desktop's settings where the window reads them itself
    // (Windows, #1059): now, so the first frame has them, then each time
    // they change.
    var system_seen: ?u32 = null;
    _ = ui.windowSystem(window, &system_seen);
    if (@hasField(W, "wake_fd")) window.wake_fd = ui.waker.fd;
    if (@hasField(W, "wake_event")) window.wake_event = ui.waker.event; // Windows (#467)
    // A window with no surface of its own (#925: `connect`, an app of
    // layer or lock surfaces alone): no main window, ever; `run` goes on
    // while one of those is open or asked for.
    if (@hasField(W, "retired") and window.retired and !ui.windows.main_gone) {
        ui.windows.main_gone = true;
        ui.ranks.dropWindow(@backingInt(WindowId.main));
        if (ui.windows.queued.items.len == 0 and ui.windows.lock_ask == null) {
            log.info("no main window and no surface asked for (Ui.openWindow with a layer, Ui.lockSession): nothing to run", .{});
        }
    }
    if (@hasDecl(W, "setDecorations") and !ui.windows.main_gone) try window.setDecorations(if (ui.title_bar == .app) .client else .server);
    main.window_frame = windowFrameOf(window);
    // The accessibility bridge left calls or replies for the next turn.
    var a11y_busy = false;
    // Timers the app started before now count from here.
    ui.sources.start(clockMs(io, window));
    // Renders split across `io`'s threads, unless the app set its own;
    // this run's alone: a later run may come with another (this one gone).
    const run_io = ui.render_threads.io == null;
    if (run_io) ui.render_threads.io = io;
    // Requests and sign-ins run on it too, unless the app set its own:
    // this run's alone, so those still going when it returns end then
    // (answered `Cancelled`), before `io` can go, and the next run's Io
    // takes over.
    const run_net = ui.net.io == null;
    if (run_net) ui.net.io = io;
    ui.net.waker = &ui.waker; // before any frame starts a request
    const run_sign_in = ui.sign_in.io == null;
    if (run_sign_in) ui.sign_in.io = io;
    ui.sign_in.waker = &ui.waker;
    const run_assets = ui.assets.io == null;
    if (run_assets) ui.assets.io = io;
    ui.assets.waker = &ui.waker;
    ui.assets.net = &ui.net;
    ui.running_io = io;
    defer {
        // Widgets' jobs use this Io and the waker: done before it goes.
        ui.waker.settle(io);
        ui.running_io = null;
    }
    defer {
        if (run_sign_in) ui.sign_in.release(&ui.net); // its requests through `net`: first
        if (run_net) ui.net.release();
        if (run_assets) ui.assets.release();
    }

    defer if (run_io) if (ui.render_threads.io) |r| if (r.userdata == io.userdata and r.vtable == io.vtable) {
        ui.render_threads.io = null;
    };
    // The system's zone, once, from the window's environment, unless
    // the app read it (`loadLocalZone`).
    if (ui.local_zone == null and @hasDecl(W, "zoneEnv")) if (window.zoneEnv()) |env| try ui.loadLocalZone(env);
    // #584: a Windows window keeps no environment: the zone is Windows' own.
    if (ui.local_zone == null and builtin.os.tag == .windows and !@hasDecl(W, "zoneEnv")) {
        var none: std.process.Environ.Map = .init(ui.gpa);
        defer none.deinit();
        try ui.loadLocalZone(&none);
    }
    // The locale, the same way.
    if (ui.locale == null and @hasDecl(W, "zoneEnv")) if (window.zoneEnv()) |env| {
        ui.locale = locales.fromEnv(env);
    };
    // Read before the first frame: nothing to tell it.
    ui.zone_reloaded = false;
    // Followed (from /etc/localtime) on a system window: timedate1 on the
    // system bus says when it changes. Once; a headless window's tests
    // bring their own bus.
    if (builtin.os.tag == .linux and ui.zone_follows and ui.timedate == null and !ui.timedate_tried and
        @hasDecl(W, "zoneEnv") and !@hasField(W, "wall_ns"))
    {
        ui.timedate_tried = true;
        if (window.zoneEnv()) |env| ui.timedate = try Timedate.open(ui.gpa, env);
    }
    // #944: `ZUI_DEBUG` starts a debug server once, unless the app has
    // one; one the app started told the app's id for `about`.
    if (comptime debug_built and @hasDecl(W, "zoneEnv")) if (ui.debug == null and !ui.debug_tried) {
        ui.debug_tried = true;
        if (window.zoneEnv()) |env| ui.startDebug(io, env);
    };
    // #1067: Windows' window keeps only what the debug server reads.
    if (comptime debug_built and @hasDecl(W, "debugEnv")) if (ui.debug == null and !ui.debug_tried) {
        ui.debug_tried = true;
        if (window.debugEnv()) |env| ui.startDebug(io, env);
    };
    if (ui.debug) |d| if (d.appId().len == 0) d.setAppId(ui.app_id);
    // Other windows left open by an earlier run were of this type.
    for (ui.windows.open.items) |x| std.debug.assert(x.kind == kindOf(W));
    ui.windows.close_main = false;
    while (true) {
        ui.clock_ms = clockMs(io, window);
        // The wall-clock timer (`Frame.redrawAt`): its time came (`turn`
        // sees the deadline passed), or the clock was set: every window
        // is built again and hears it, asking its times anew. Taken
        // before the wall clock is read, so a step between the two is
        // in what the frames see.
        if (@hasDecl(W, "takeWallTimer")) if (window.takeWallTimer() == .clock_changed) ui.timeChanged(&main);
        ui.wall = wallOf(io, window);
        if (ui.windows.close_main) {
            ui.windows.close_main = false;
            if (!ui.retireMain(window)) return;
        }
        try ui.openQueued(window);
        if (try ui.syncLock(window)) ui.markAll(&main);
        // A stepped clock (headless) waits for widgets' jobs (a PDF
        // view's pages): what started lands in this turn.
        if (!@hasField(W, "wake_fd") and !@hasField(W, "wake_event")) ui.waker.settle(io);
        if (ui.waker.take()) ui.markAll(&main); // another thread asked for a frame
        // A `State` was set (#834): the windows that read it.
        const epoch = ui.state_epoch.load(.acquire);
        if (epoch != ui.epoch_seen) {
            ui.epoch_seen = epoch;
            ui.markReaders(&main);
        }
        // The app's timers came due, its fds are ready or a worker
        // posted: the next frame hears them.
        // ponytail: heard only in a frame built, and a hidden window
        // (minimized) gets no frame callback: they wait until it shows.
        // Build off screen for them, as for the debug server, if an app
        // needs to hear them while hidden.
        if (ui.sources.tick(ui.clock_ms)) ui.hearLoop(&main).touch();
        // Requests past a timeout end; answers are heard in the main
        // window's next frame.
        _ = ui.net.poll(ui.clock_ms);
        // A stepped clock (headless) waits for what it ended: the answer
        // comes on its own time, not after the clock ran out.
        if (!@hasField(W, "wake_fd") and !@hasField(W, "wake_event")) ui.net.settle();
        // What the app attached (#835): after the requests, whose answers
        // a `Resource` takes; a value it changed builds its readers now.
        _ = ui.pollPollers(ui.clock_ms);
        if (ui.state_epoch.load(.acquire) != ui.epoch_seen) {
            ui.epoch_seen = ui.state_epoch.load(.acquire);
            ui.markReaders(&main);
        }
        // Sign-ins: deadlines, device polls (their answers just taken).
        _ = try ui.sign_in.poll(&ui.net, ui.clock_ms);
        if (ui.net.answered() or ui.sign_in.answered() or ui.sign_in.changed()) ui.hearLoop(&main).touch();
        // Assets that landed: any window may draw them (#880). A stepped
        // clock waits for what started, so it lands in this turn.
        if (!@hasField(W, "wake_fd") and !@hasField(W, "wake_event")) ui.assets.settle();
        if (ui.assets.pollAt(@intCast(@max(ui.clock_ms, 0)))) {
            main.touch();
            ui.markOthers(null);
        }
        if (ui.net.progressed(ui.clock_ms)) {
            // Any window may show it.
            main.touch();
            ui.markOthers(null);
        }
        // The debug server sees every window (#562).
        if (ui.debug) |d| {
            var targets: [Windows.max + 1]DebugServer.Target(W) = undefined;
            d.values = &ui.values;
            d.diagnostics = &ui.diagnostics;
            d.counts = &ui.counts;
            d.overlay = &ui.overlay;
            d.profile = &ui.profile;
            d.frame_times = &ui.frame_times;
            d.inspector = &ui.inspector;
            d.input = &ui.input;
            d.methods = &ui.methods;
            d.read_only = ui.debug_read_only;
            d.read_only_from = &ui.debug_read_only; // read at each request
            if (try d.pollWindows(ui.debugTargets(window, &targets), ui.stats())) {
                main.touch();
                ui.markOthers(null);
            }
            // #1149: `zui dev` rebuilt the app: its state written, gone.
            if (d.quit_asked) {
                ui.saveDev(io);
                return;
            }
            // #1148: a client connected or gone shows at once (the bar).
            const connected: Overlay.Connected = if (d.clientCount() == 0) .none else if (ui.debug_read_only) .read_only else .writable;
            if (connected != ui.overlay.connected) {
                ui.overlay.connected = connected;
                d.overlay_changed = true;
            }
            // #1143: an overlay turned on or off shows at once.
            if (d.overlay_changed) {
                d.overlay_changed = false;
                main.touch();
                ui.markOthers(null);
            }
        }
        if (ui.windowSystem(window, &system_seen)) {
            main.touch();
            ui.markOthers(null);
        }
        // The desktop's settings changed (the theme follows), or a portal
        // answered an open (the next frame hears it).
        if (builtin.os.tag == .linux or builtin.os.tag == .windows) if (ui.desktop) |*d| {
            const was = ui.system;
            const changed = try d.poll(&ui.system);
            if (changed) ui.followSystem(was);
            // Another launch handed over: the window comes to the front
            // with the launcher's token now, drawn or not (a minimized
            // one gets no frame callback); the app hears it in a frame.
            if (@hasDecl(W, "activate") or @hasDecl(W, "activateLaunch")) { // #1060 review: Windows has only the latter
                const to = ui.activationTarget(window);
                for (d.activations.items[d.activated..]) |a| try activateLaunch(to, a);
                d.activated = d.activations.items.len;
            }
            // A theme change shows in every window; answers are heard
            // in the main one's frame.
            if (changed) {
                main.touch();
                ui.markOthers(null);
            }
            // The eyedropper came or went: a frame shows it.
            if (d.pick_color_news) {
                d.pick_color_news = false;
                ui.hearLoop(&main).touch();
            }
            // The portal closed our shortcuts' session: a frame binds
            // the list again (`syncShortcuts`).
            if (d.shortcuts.news) {
                d.shortcuts.news = false;
                ui.hearLoop(&main).touch();
            }
            if (d.opened.items.len > 0 or d.chosen.items.len > 0 or d.picked.items.len > 0 or d.prepared.items.len > 0 or d.printed.items.len > 0 or d.actions.items.len > 0 or d.activations.items.len > 0 or d.tray.events.items.len > 0 or d.shortcuts.activated.items.len > 0 or d.keyring.answers.items.len > 0) ui.hearLoop(&main).touch();
        };
        // #1040: launch tokens frames asked for, and those answered.
        try launchTokens(ui, window);
        if (ui.windows.launch_answers.len > 0) ui.hearLoop(&main).touch();
        // The zone changed (the system's followed, or the app read it
        // again): every window is built in it, and hears so.
        _ = try ui.followZone();
        if (ui.zone_reloaded) {
            ui.zone_reloaded = false;
            ui.timeChanged(&main);
        }
        // Screen readers ask about the frame shown, whose tree this is.
        a11y_busy = false; // the app may have taken the bridge away
        if (builtin.os.tag == .linux) if (ui.accessibility) |a| {
            var views: [Bridge.max_windows]Bridge.View = undefined;
            a11y_busy = try a.poll(ui.accessibleViews(main.focused, &views));
            for (a.takeRequests()) |r| {
                if (r.window == 0) {
                    ui.applyRequest(r.request);
                    main.touch();
                } else for (ui.windows.open.items) |x| if (@backingInt(x.id) == r.window) {
                    // Done in that window: its input and pending events.
                    ui.swapWindow(&x.state);
                    ui.applyRequest(r.request);
                    ui.swapWindow(&x.state);
                    x.loop.touch();
                };
            }
        };
        // Which window has the keyboard focus, for every frame.
        ui.windows.focused = if (isFocused(window)) .main else null;
        for (ui.windows.open.items) |x| if (ui.windows.focused == null and isFocused(@as(*W, @ptrCast(@alignCast(x.window))))) {
            ui.windows.focused = x.id;
        };
        if (ui.debug) |d| ui.noteKeyboard(d);
        ui.building = .main;
        if (ui.windows.main_gone) {
            while (window.nextEvent()) |_| {} // no surface of its own: nobody's
            // Its time ran out (headless): no more input will come.
            if (@hasField(W, "ended") and window.ended) return;
        } else if (try ui.turn(io, window, &main, &a11y_busy, ctx, build)) {
            try ui.raiseAsked(window); // its last frame's asks
            // Its time running out ends `run`; a close leaves the others
            // open, if any.
            if (@hasField(W, "ended") and window.ended) return;
            if (!ui.retireMain(window)) return;
        }
        if (main.acted) ui.markOthers(null);
        // The app's other windows, each with its own state in `ui`
        // while its turn goes.
        // Another window's input changed what the main one shows: it is
        // built again at once, not at its next event.
        var redo_main = false;
        var i: usize = 0;
        while (i < ui.windows.open.items.len) {
            const x = ui.windows.open.items[i];
            if (x.close_now) {
                ui.ranks.dropWindow(@backingInt(x.id));
                if (ui.debug) |d| d.note(.{ .window = .{ .window = @backingInt(x.id), .open = false } });
                ui.windows.closeAt(i);
                ui.a11y_others = true;
                try ui.syncAwake(); // what it asked goes with it
                continue;
            }
            ui.building = x.id;
            ui.swapWindow(&x.state);
            const closed = ui.turn(io, @as(*W, @ptrCast(@alignCast(x.window))), &x.loop, &a11y_busy, ctx, build);
            ui.swapWindow(&x.state);
            ui.building = .main;
            if (try closed) {
                ui.ranks.dropWindow(@backingInt(x.id));
                if (ui.debug) |d| d.note(.{ .window = .{ .window = @backingInt(x.id), .open = false } });
                ui.windows.closeAt(i);
                ui.a11y_others = true;
                try ui.syncAwake();
                continue;
            }
            if (x.loop.acted) {
                if (!ui.windows.main_gone) {
                    main.touch();
                    redo_main = true;
                }
                ui.markOthers(x.id);
            }
            i += 1;
        }
        try ui.raiseAsked(window);
        // Launch tokens this turn's frames asked for (#1040); one answered
        // at once (X11, headless) builds the frame that hears it.
        try launchTokens(ui, window);
        if (ui.windows.launch_answers.len > 0) ui.hearLoop(&main).touch();
        // What no window's last frame read goes (#835).
        ui.sweepPollers();
        // The main window closed (or never was, #925), then the last
        // other: nothing left, unless one is still to open or a lock is
        // asked or held (its surfaces to come).
        if (ui.windows.main_gone and ui.windows.open.items.len == 0 and ui.windows.queued.items.len == 0 and
            ui.windows.lock_ask == null and ui.windows.lock_state == .none) return;
        // Screen readers hear what the other windows' frames changed,
        // and which opened or closed, with every window's state in place.
        if (ui.a11y_others) if (builtin.os.tag == .linux) if (ui.accessibility) |a| {
            ui.a11y_others = false;
            var views: [Bridge.max_windows]Bridge.View = undefined;
            if (try a.frame(ui.accessibleViews(main.focused, &views))) a11y_busy = true;
        };
        if (ui.windows.close_main) return;
        // Blocks until the compositor has something: input, a resize, a
        // close, or the frame callback that makes canDraw true again.
        var events = window.events.len > 0;
        for (ui.windows.open.items) |x| events = events or @as(*W, @ptrCast(@alignCast(x.window))).events.len > 0;
        if (!events) {
            var busy = false;
            if (ui.debug) |d| {
                var quiet = ui.windows.main_gone or !main.dirty or main.built_hidden;
                for (ui.windows.open.items) |x| quiet = quiet and (!x.loop.dirty or x.loop.built_hidden);
                if (quiet) try d.idle();
                var targets: [Windows.max + 1]DebugServer.Target(W) = undefined;
                busy = d.pendingWindows(ui.debugTargets(window, &targets)); // requests held back: handle them first
            }
            const now = clockMs(io, window);
            var timeout: ?i32 = null;
            // The soonest frame a window asked for (`Frame.redrawIn`);
            // at once for one that can draw and wasn't drawn (another's
            // input changed it, or it just opened).
            // A closed main window's are nobody's (#563).
            if (!ui.windows.main_gone) if (main.deadline) |d| {
                timeout = @intCast(std.math.clamp(d - now, 0, std.math.maxInt(i32)));
            };
            for (ui.windows.open.items) |x| {
                const left: i32 = if (x.loop.deadline) |d| @intCast(std.math.clamp(d - now, 0, std.math.maxInt(i32))) else continue;
                timeout = @min(timeout orelse left, left);
            }
            for (ui.windows.open.items) |x| if (x.loop.dirty and @as(*W, @ptrCast(@alignCast(x.window))).canDraw()) {
                timeout = 0;
            };
            if (ui.windows.queued.items.len > 0 or (redo_main and window.canDraw())) timeout = 0;
            // An answer the backend gave at once (X11's launch token) has
            // no fd to wake the wait: the main window hears it now.
            if (ui.windows.launch_answers.len > 0 and ui.windows.hearer() == .main and window.canDraw()) timeout = 0;
            // A lock or unlock asked: done next turn, whatever was drawn.
            if (ui.windows.lock_ask != null) timeout = 0;
            if (ui.zone_reloaded) timeout = 0; // read in a frame: the next turn tells every window
            if (ui.state_epoch.load(.acquire) != ui.epoch_seen) timeout = 0; // a State set since the turn looked (#834)
            if (a11y_busy) timeout = @min(timeout orelse Bridge.retry_ms, Bridge.retry_ms);
            // The soonest frame a window asked for on the wall clock.
            if (@hasDecl(W, "setWallTimer")) {
                var at = if (ui.windows.main_gone) null else main.wall_deadline;
                for (ui.windows.open.items) |x| if (x.loop.wall_deadline) |d| {
                    at = @min(at orelse d, d);
                };
                // No timer to wake for it: the frame clock, for as long
                // as the wall clock has left (a suspend makes it late).
                if (!window.setWallTimer(at)) if (at) |d| {
                    const left_ns = @max(0, d -| ui.wall.ns);
                    const left: i32 = @intCast(@min(@divFloor(left_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(i32)));
                    timeout = @min(timeout orelse left, left);
                };
            }
            // The next request and sign-in deadline, asked after the
            // frames (which may have started some) at the clock now.
            if (ui.net.poll(now)) |due| {
                const left: i32 = @intCast(std.math.clamp(due - now, 0, std.math.maxInt(i32)));
                timeout = @min(timeout orelse left, left);
            }
            if (ui.sign_in.due()) |due| {
                const left: i32 = @intCast(std.math.clamp(due - now, 0, std.math.maxInt(i32)));
                timeout = @min(timeout orelse left, left);
            }
            // A window that can't be woken from another thread (headless,
            // or no eventfd could be made) looks again soon while requests
            // run, or an answer came after this turn looked.
            const wakeable = (@hasField(W, "wake_fd") and ui.waker.fd >= 0) or (@hasField(W, "wake_event") and ui.waker.event != null);
            if (!wakeable and (ui.net.busy() or ui.net.answered() or ui.sign_in.busy() or ui.assets.busy() or ui.waker.busy())) timeout = @min(timeout orelse Bridge.retry_ms, Bridge.retry_ms);
            // What the app attached, after the frames (which may have
            // changed it) and after the look above (a request it waits
            // for still in flight there: soon again, headless too).
            if (ui.pollPollers(now)) |due| {
                const left: i32 = @intCast(std.math.clamp(due - now, 0, std.math.maxInt(i32)));
                timeout = @min(timeout orelse left, left);
            }
            if (ui.state_epoch.load(.acquire) != ui.epoch_seen) timeout = 0; // a value it changed: its readers next turn
            // The app's next timer.
            if (ui.sources.nextDue()) |due| {
                const left: i32 = @intCast(std.math.clamp(due - now, 0, std.math.maxInt(i32)));
                timeout = @min(timeout orelse left, left);
            }
            // Calls the bus hasn't taken yet: try again soon.
            // ponytail: a retry every `retry_ms` while the bus is slow,
            // not POLLOUT on its fd; watch that if it ever shows.
            if (builtin.os.tag == .linux) if (ui.desktop) |*d| {
                if (d.wantsWrite()) timeout = @min(timeout orelse Bridge.retry_ms, Bridge.retry_ms);
                // A shortcuts call the portal hasn't answered: logged once due.
                if (d.shortcutsWaitMs()) |left| timeout = @min(timeout orelse left, left);
            };
            if (builtin.os.tag == .linux and ui.zone_follows) {
                if (ui.timedate) |*t| if (t.wantsWrite()) {
                    timeout = @min(timeout orelse Bridge.retry_ms, Bridge.retry_ms);
                };
                // The next check of /etc/localtime.
                if (ui.zone_checked_ms) |last| {
                    const left: i32 = @intCast(std.math.clamp(last +| zone_recheck_ms -| now, 0, std.math.maxInt(i32)));
                    timeout = @min(timeout orelse left, left);
                }
            }
            // A debug request, a screen reader's call or the desktop's
            // settings wake the loop.
            if (@hasField(W, "watch_fds")) {
                window.watch_fds[0] = if (ui.debug) |d| d.epoll else -1;
                window.watch_fds[1] = if (ui.accessibility) |a| a.fd() else -1;
                window.watch_fds[2] = if (ui.desktop) |*d| d.fd() else -1;
                window.watch_fds[3] = if (builtin.os.tag == .linux) if (ui.timedate) |*t| t.fd() else -1 else -1;
            }
            if (@hasField(W, "watch_events")) window.watch_events[0] = if (ui.debug) |d| d.epoll else null; // Windows (#467)
            // So does one of the app's fds (those not ready and unheard).
            if (builtin.os.tag == .linux) if (@hasField(W, "app_fds")) {
                window.app_fds_len = ui.sources.armed(&window.app_fds).len;
            };
            if (@hasField(W, "app_handles")) window.app_handles_len = ui.sources.armedHandles(&window.app_handles).len; // Windows (#1064)
            if (builtin.is_test) test_waits += 1;
            if (!busy) _ = try window.wait(timeout);
            if (@hasField(W, "app_signalled")) if (window.app_signalled) |h| {
                window.app_signalled = null;
                ui.sources.signalled(h); // an auto-reset event's, taken by the wait
            };
        }
    }
}

/// Opens the windows the app asked for (`openWindow`) on `window`'s
/// platform (its `openWindow`): each with its title, size, limits and
/// state of its own, built on this turn. A platform window that fails
/// to open is logged and left out (`Frame.windowOpen` says so).
fn openQueued(ui: *Ui, window: anytype) error{OutOfMemory}!void {
    const W = @TypeOf(window.*);
    const ws = &ui.windows;
    if (ws.queued.items.len == 0) return;
    defer {
        for (ws.queued.items) |q| freeQueued(ws.gpa, q);
        ws.queued.clearRetainingCapacity();
    }
    if (!@hasDecl(W, "openWindow")) {
        log.warn("this platform opens no other windows; {d} asked for left out", .{ws.queued.items.len});
        return;
    }
    for (ws.queued.items) |q| {
        try ws.open.ensureUnusedCapacity(ws.gpa, 1);
        const x = try ws.gpa.create(Other);
        errdefer ws.gpa.destroy(x);
        const o = q.options;
        const opened = if (o.layer) |l| (if (@hasDecl(W, "openLayer")) window.openLayer(l) else error.Unsupported) else window.openWindow(o.title, o.width, o.height);
        const w = opened catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.warn("a window failed to open: {t}", .{err});
            ws.gpa.destroy(x);
            continue;
        };
        errdefer w.close();
        const S = struct {
            fn close(p: *anyopaque) void {
                const pw: *W = @ptrCast(@alignCast(p));
                pw.close();
            }
        };
        x.* = .{ .id = q.id, .window = w, .kind = kindOf(W), .close_fn = S.close, .state = .init(ws.gpa), .loop = .{ .focused = isFocused(w) }, .raise_now = q.raise };
        x.state.window_zoom = o.zoom;
        errdefer x.state.deinit(ws.gpa);
        try x.state.title.appendSlice(ws.gpa, o.title);
        setUp(ui, w, if (o.layer != null) .{} else o.limits) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.warn("a window failed to open: {t}", .{err});
            x.state.deinit(ws.gpa);
            w.close();
            ws.gpa.destroy(x);
            continue;
        };
        x.loop.window_frame = windowFrameOf(w);
        if (o.splash and o.layer == null) {
            x.state.splash = true;
            if (@hasDecl(W, "setDecorations")) w.setDecorations(.client) catch {};
            if (@hasDecl(W, "setLimits")) w.setLimits(.{ .min_width = o.width, .min_height = o.height, .max_width = o.width, .max_height = o.height }) catch {};
            if (@hasDecl(W, "setSplash")) w.setSplash() catch |err| log.info("a splash screen's type not set: {t}", .{err});
        }
        // A dialog of another window: the main one (`window`) or one open.
        if (@hasDecl(W, "setDialog")) if (o.layer == null) if (o.parent) |pid| {
            const parent: ?*W = if (pid == .main) window else if (ws.find(pid)) |px| (if (px.kind == kindOf(W)) @as(*W, @ptrCast(@alignCast(px.window))) else null) else null;
            if (parent) |pw| {
                w.setDialog(pw, o.modal) catch |err| log.info("a window's parent not set: {t}", .{err});
                x.parent = pid;
                x.modal = o.modal;
            }
        };
        ws.open.appendAssumeCapacity(x);
        if (ui.debug) |d| d.note(.{ .window = .{ .window = @backingInt(q.id), .open = true, .title = o.title } });
    }
}

/// Does what frames asked of the session lock (`Frame.lockSession`,
/// `unlockSession`) and opens the lock surfaces a lock needs, one an
/// output, as windows of their own (`Other.lock`). Whether the lock's
/// state changed: every window is built again.
fn syncLock(ui: *Ui, window: anytype) error{OutOfMemory}!bool {
    const W = @TypeOf(window.*);
    const ws = &ui.windows;
    if (!@hasDecl(W, "lock")) {
        // Nothing to do it (X11): dropped, so it isn't asked every turn.
        ws.lock_ask = null;
        return false;
    }
    const was = ws.lock_state;
    if (ws.lock_ask) |want| {
        ws.lock_ask = null;
        const done = if (want) window.lock() else window.unlock();
        done catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.info("the session lock: {t}", .{err});
        };
    }
    ws.lock_state = window.lockState();
    while (ws.lock_state != .none) {
        try ws.open.ensureUnusedCapacity(ws.gpa, 1);
        const x = try ws.gpa.create(Other);
        errdefer ws.gpa.destroy(x);
        const opened = window.openLockSurface() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.warn("a lock surface failed to open: {t}", .{err});
            ws.gpa.destroy(x);
            break;
        };
        const w = opened orelse {
            ws.gpa.destroy(x);
            break;
        };
        errdefer w.close();
        const S = struct {
            fn close(p: *anyopaque) void {
                const pw: *W = @ptrCast(@alignCast(p));
                pw.close();
            }
        };
        const id: WindowId = @fromBackingInt(@intCast(ws.next));
        ws.next += 1;
        x.* = .{ .id = id, .window = w, .kind = kindOf(W), .close_fn = S.close, .state = .init(ws.gpa), .loop = .{ .focused = isFocused(w) }, .lock = true };
        x.loop.window_frame = windowFrameOf(w);
        // Named for screen readers (its AT-SPI frame), listed first
        // while locked (`accessibleViews`, #926).
        x.state.title.appendSlice(ws.gpa, "Lock Screen") catch {};
        ws.open.appendAssumeCapacity(x);
    }
    return ws.lock_state != was;
}

/// Asks a window just opened for the decorations `title_bar` wants
/// and sets its limits.
fn setUp(ui: *const Ui, w: anytype, limits: platform_frame.Limits) !void {
    const W = @TypeOf(w.*);
    if (@hasDecl(W, "setDecorations")) try w.setDecorations(if (ui.title_bar == .app) .client else .server);
    if (@hasDecl(W, "setLimits") and !std.meta.eql(limits, platform_frame.Limits{})) try w.setLimits(limits);
}

/// Gives the window the popups `f` asked for on surfaces of their own
/// (`Frame.pushPopup`) and draws each placed one's layer on its surface:
/// moved from the window's pixels to the surface's, only what changed
/// (a tracker per popup), cleared to transparent first (its margin is
/// see-through but for a shadow). Popups opening from one just shown
/// are made after it shows.
fn showPopups(ui: *Ui, window: anytype, f: *const Frame) !void {
    const W = @TypeOf(window.*);
    try window.syncPopups(f.popup_asks.items);
    // Trackers of popups gone.
    var i: usize = 0;
    while (i < ui.popup_damage.count()) {
        const key = ui.popup_damage.keys()[i];
        const kept = for (f.native_layers.items) |l| {
            if (l.key == key) break true;
        } else false;
        if (kept) {
            i += 1;
            continue;
        }
        ui.popup_damage.values()[i].deinit(ui.gpa);
        ui.popup_damage.swapRemoveAt(i);
    }
    for (f.native_layers.items) |l| {
        const pf = (try window.popupFrame(l.key)) orelse continue;
        const px = pf.frame;
        const cmds = try f.arena.alloc(DrawList.Command, l.list.commands.items.len);
        const dx: f32 = @floatFromInt(-pf.x);
        const dy: f32 = @floatFromInt(-pf.y);
        for (cmds, l.list.commands.items) |*c, src| c.* = DrawList.translated(src, dx, dy);
        const gop = try ui.popup_damage.getOrPut(ui.gpa, l.key);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const area = try gop.value_ptr.next(ui.gpa, cmds, px.buffer, px.width, px.height, .{
            .force = pf.fresh,
            .fonts = ui.glyphs.fonts.items,
        }) orelse continue;
        var b: Bitmap = .{ .pixels = px.pixels, .width = px.width, .height = px.height, .stride = px.stride };
        var shown: [Damage.Region.max_areas]W.Area = undefined;
        for (area.slice(), 0..) |a, k| {
            var v = b.view(a.x0, a.y0, a.x1, a.y1);
            v.clear(.hexa(0));
            if (ui.rasterizer == null) ui.rasterizer = try Rasterizer.init(ui.gpa, 1, 1);
            try software.renderThreaded(ui.gpa, cmds, &b, a, &ui.rasterizer.?, &ui.glyphs, &ui.images, &ui.render_threads);
            shown[k] = .{ .x = a.x0, .y = a.y0, .width = a.x1 - a.x0, .height = a.y1 - a.y0 };
        }
        try window.presentPopup(l.key, px, shown[0..area.len]);
    }
    // Submenus whose menu just showed.
    try window.syncPopups(f.popup_asks.items);
}

/// The zone or the wall clock changed: every window is built again and
/// hears it (`Frame.zone_changed`); the wall-clock times they asked for
/// are asked again by those frames.
fn timeChanged(ui: *Ui, main: *Loop) void {
    main.touch();
    main.zone_changed = true;
    main.wall_deadline = null;
    for (ui.windows.open.items) |x| {
        x.loop.touch();
        x.loop.zone_changed = true;
        x.loop.wall_deadline = null;
    }
}

/// Something the frame loop polls each turn on its own thread (#835):
/// `poll(ctx, now_ms)` at the frame clock (`Frame.time_ms`) returns when
/// it wants to be polled again (null: only at the next turn); `sweep`,
/// after frames were built, is told the mark every value the windows'
/// last frames read now carries (`state.Version.mark`).
pub const Poller = struct {
    ctx: *anyopaque,
    poll: *const fn (ctx: *anyopaque, now_ms: i64) ?i64,
    sweep: ?*const fn (ctx: *anyopaque, mark: u32) void = null,
};

/// Polls `p` each turn of `run` until `removePoller` (#835): a
/// `Resource`'s or a `Persisted`'s `attach`. Loop thread.
pub fn addPoller(ui: *Ui, p: Poller) error{OutOfMemory}!void {
    try ui.pollers.append(ui.gpa, p);
}

/// Stops polling what `addPoller` added with `ctx`. Loop thread.
pub fn removePoller(ui: *Ui, ctx: *anyopaque) void {
    for (ui.pollers.items, 0..) |p, i| if (p.ctx == ctx) {
        _ = ui.pollers.orderedRemove(i);
        return;
    };
}

/// Polls every poller at `now_ms`; the soonest time one wants again.
fn pollPollers(ui: *Ui, now_ms: i64) ?i64 {
    var next: ?i64 = null;
    // By index: a poll may add or remove one.
    var i: usize = 0;
    while (i < ui.pollers.items.len) {
        const p = ui.pollers.items[i];
        if (p.poll(p.ctx, now_ms)) |at| next = @min(next orelse at, at);
        // One that removed itself: the next is at `i` now.
        if (i < ui.pollers.items.len and ui.pollers.items[i].ctx == p.ctx) i += 1;
    }
    return next;
}

test "#835 review: a poller removing itself as it's polled leaves the next one polled that turn" {
    const P = struct {
        ui: *Ui,
        polls: u32 = 0,
        leaves: bool,
        fn poll(ctx: *anyopaque, _: i64) ?i64 {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.polls += 1;
            if (p.leaves) p.ui.removePoller(p);
            return null;
        }
    };
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var a: P = .{ .ui = &ui, .leaves = true };
    var b: P = .{ .ui = &ui, .leaves = false };
    try ui.addPoller(.{ .ctx = &a, .poll = P.poll });
    try ui.addPoller(.{ .ctx = &b, .poll = P.poll });
    defer ui.removePoller(&b);
    _ = ui.pollPollers(0);
    try testing.expectEqual(1, a.polls);
    try testing.expectEqual(1, b.polls);
}

test "review of #997: a window gone with no frame begun since the last sweep sweeps again" {
    const P = struct {
        sweeps: u32 = 0,
        fn poll(_: *anyopaque, _: i64) ?i64 {
            return null;
        }
        fn sweep(ctx: *anyopaque, _: u32) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.sweeps += 1;
        }
    };
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var p: P = .{};
    try ui.addPoller(.{ .ctx = &p, .poll = P.poll, .sweep = P.sweep });
    defer ui.removePoller(&p);
    ui.frames_begun = 1;
    ui.sweepPollers();
    ui.sweepPollers();
    try testing.expectEqual(1, p.sweeps);
    ui.windows.main_gone = true; // its reads gone, no frame begun
    ui.sweepPollers();
    try testing.expectEqual(2, p.sweeps);
    // A poller asking again (a mutation that kept a key ended).
    ui.sweep_owed = true;
    ui.sweepPollers();
    ui.sweepPollers();
    try testing.expectEqual(3, p.sweeps);
}

/// After frames were built: marks what every window's last frame read
/// and tells the pollers, which drop what isn't marked. Not when a read
/// was lost (out of memory): nothing is known unread then.
fn sweepPollers(ui: *Ui) void {
    // Frames begun, not shown: one that drew what was there still read.
    // Or a window gone since (its reads with it), no frame begun.
    const live = ui.windows.open.items.len + @intFromBool(!ui.windows.main_gone);
    if ((ui.frames_begun == ui.swept_frames and live == ui.swept_windows and !ui.sweep_owed) or ui.pollers.items.len == 0) return;
    ui.sweep_owed = false;
    ui.swept_frames = ui.frames_begun;
    ui.swept_windows = live;
    const main_reads = !ui.windows.main_gone;
    if (main_reads and ui.reads.lost) return;
    for (ui.windows.open.items) |x| if (x.state.reads.lost) return;
    ui.sweep_mark +%= 1;
    if (ui.sweep_mark == 0) ui.sweep_mark = 1; // 0: never marked
    if (main_reads) ui.reads.mark(ui.sweep_mark);
    for (ui.windows.open.items) |x| x.state.reads.mark(ui.sweep_mark);
    var i: usize = 0;
    while (i < ui.pollers.items.len) : (i += 1) {
        const p = ui.pollers.items[i];
        if (p.sweep) |f| f(p.ctx, ui.sweep_mark);
    }
}

/// The windows whose last frame read a `State` set since (#834), or
/// lost track of what it read (out of memory), need a new frame.
fn markReaders(ui: *Ui, main: *Loop) void {
    if (!ui.windows.main_gone and ui.reads.changed()) {
        main.touch();
        main.why.state = true;
    }
    for (ui.windows.open.items) |x| if (x.state.reads.changed()) {
        x.loop.touch();
        x.loop.why.state = true;
    };
}

/// Drops every window's reads of `v` (#834): a `State` going away
/// (`State.deinit`). Loop thread.
pub fn forget(ui: *Ui, v: *const reactive.Version) void {
    ui.reads.forget(v);
    for (ui.windows.open.items) |x| x.state.reads.forget(v);
}

/// Every window needs a new frame (a wake, a theme change).
fn markAll(ui: *Ui, main: *Loop) void {
    main.dirty = true;
    ui.markOthers(null);
}

/// The other windows but `except` need a new frame: what one window's
/// input changed may show in all of them.
/// The platform window another launch's token activates
/// (`activation_window`, else `Windows.hearer`).
fn activationTarget(ui: *Ui, window: anytype) @TypeOf(window) {
    const W = @TypeOf(window.*);
    const id = if (ui.activation_window) |a| (if (ui.windows.isOpen(a)) a else ui.windows.hearer()) else ui.windows.hearer();
    if (id == .main) return window;
    const x = ui.windows.find(id) orelse return window;
    return @as(*W, @ptrCast(@alignCast(x.window)));
}

/// Brings `to` forward for another launch's activation `a`: a backend
/// that tells a startup id from a token (X11, #931) gets both and picks,
/// another the token.
fn activateLaunch(to: anytype, a: Activation) !void {
    if (@hasDecl(@TypeOf(to.*), "activateLaunch")) return to.activateLaunch(a.token, a.startup_id);
    if (a.token.len > 0) try to.activate(a.token);
}

/// #1040: sends the launch tokens frames asked for to the platform
/// window (none it can't make: answered none), then takes its answers.
fn launchTokens(ui: *Ui, window: anytype) !void {
    const W = @TypeOf(window.*);
    const ws = &ui.windows;
    for (ws.launch_asked[0..ws.launch_asked_n]) |id| {
        const sent = if (@hasDecl(W, "launchToken")) try window.launchToken(id) else false;
        if (sent) ws.launch_inflight += 1 else _ = ws.launch_answers.push(.{ .request = id, .token = null });
    }
    ws.launch_asked_n = 0;
    if (@hasDecl(W, "takeLaunchToken")) while (ws.launch_answers.len < launch.max_pending) {
        const a = window.takeLaunchToken() orelse break;
        _ = ws.launch_answers.push(a);
        ws.launch_inflight -|= 1;
    };
}

/// Raises the windows frames asked to (`Frame.raiseWindow`), each once.
fn raiseAsked(ui: *Ui, window: anytype) !void {
    const W = @TypeOf(window.*);
    if (!@hasDecl(W, "raise")) return;
    if (ui.windows.raise_main) {
        ui.windows.raise_main = false;
        if (!ui.windows.main_gone) try window.raise();
    }
    for (ui.windows.open.items) |x| if (x.raise_now) {
        x.raise_now = false;
        if (!x.close_now) try @as(*W, @ptrCast(@alignCast(x.window))).raise();
    };
}

/// The app's open windows for the debug server (#562): the main one
/// (id 0, its state in `ui`) and the others (theirs in `Other.state`).
fn debugTargets(ui: *const Ui, window: anytype, buf: *[Windows.max + 1]DebugServer.Target(@TypeOf(window.*))) []const DebugServer.Target(@TypeOf(window.*)) {
    const W = @TypeOf(window.*);
    var n: usize = 0;
    if (!ui.windows.main_gone) {
        buf[0] = .{ .window = window, .nodes = ui.semantics, .queued = ui.pending.len, .title = ui.title.items, .width = ui.semantics_size.width, .height = ui.semantics_size.height, .focused = ui.windows.focused == .main };
        n = 1;
    }
    for (ui.windows.open.items) |x| {
        if (n == buf.len) break;
        buf[n] = .{ .id = @backingInt(x.id), .window = @as(*W, @ptrCast(@alignCast(x.window))), .nodes = x.state.semantics, .queued = x.state.pending.len, .title = x.state.title.items, .width = x.state.semantics_size.width, .height = x.state.semantics_size.height, .focused = ui.windows.focused == x.id };
        n += 1;
    }
    return buf[0..n];
}

/// The loop of the window hearing what is no window's own
/// (`Windows.hearer`): the main one's, `main`, or another's.
fn hearLoop(ui: *Ui, main: *Loop) *Loop {
    const id = ui.windows.hearer();
    if (id == .main) return main;
    return &ui.windows.find(id).?.loop;
}

/// The main window closed (#563): with others open its platform window
/// gives up its surface and keeps the connection for them (`retire`),
/// and true; false when `run` should return (no other window open, or
/// a platform window that can't).
fn retireMain(ui: *Ui, window: anytype) bool {
    const W = @TypeOf(window.*);
    if (!@hasDecl(W, "retire")) return false;
    var open = ui.windows.queued.items.len > 0; // to open next turn
    for (ui.windows.open.items) |x| open = open or !x.close_now;
    if (!open) {
        // Review of #1078: the last window's hold let go as `run` returns, not at the desktop's end.
        ui.keep_awake = .{};
        ui.syncAwake() catch {};
        return false;
    }
    window.retire();
    ui.windows.main_gone = true;
    // Its reads go too: nothing it read is kept for it (#835's sweep).
    ui.reads.clear();
    if (ui.debug) |d| d.note(.{ .window = .{ .window = 0, .open = false } });
    ui.ranks.dropWindow(@backingInt(WindowId.main));
    // What it held awake goes with it.
    ui.keep_awake = .{};
    ui.syncAwake() catch {};
    // Screen readers no longer see it (`accessibleViews`, #926): told
    // this turn, as it draws no more frames.
    ui.a11y_others = true;
    return true;
}

fn markOthers(ui: *Ui, except: ?WindowId) void {
    for (ui.windows.open.items) |x| if (x.id != except) x.loop.touch();
}

/// One turn of `run` for one window (the main one, `main`, or another
/// with its state swapped into `ui`): takes its events, builds, draws
/// and shows a frame when it needs one and can draw. True when the
/// window is done: closed, or (the main one) `run` should return.
/// Input a modal dialog keeps from its parent: pointer, wheel, keys,
/// text and drags in. Focus changes, a resize, a close and answers
/// (a paste) still come.
/// How often a fling scrolls a step: a 60 Hz screen's frames.
const fling_step_ms = 16;

fn isInput(e: Event) bool {
    return switch (e) {
        .pointer_motion, .pointer_button, .scroll, .touch, .gesture, .pen, .key, .text, .preedit, .drag_enter, .drag_motion, .drop => true,
        else => false,
    };
}

fn turn(ui: *Ui, io: std.Io, window: anytype, loop: *Loop, a11y_busy: *bool, ctx: anytype, comptime build: anytype) !bool {
    const W = @TypeOf(window.*);
    const is_main = ui.building == .main;
    loop.acted = false;
    if (loop.deadline) |d| if (ui.clock_ms >= d) {
        loop.deadline = null;
        loop.dirty = true;
        loop.why.redraw = true;
    };
    if (loop.wall_deadline) |d| if (ui.wall.ns >= d) {
        loop.wall_deadline = null;
        loop.dirty = true;
        loop.why.redraw = true;
    };
    // Every event gets a frame for now (resize included); widgets
    // will say whether an event changed anything once they exist.
    var closing = false;
    // A lock surface closes only when the compositor or the lock ends
    // it (`gone`), never by the app's or a close button's asking.
    const lock_window = if (ui.windows.find(ui.building)) |x| x.lock else false;
    // A modal dialog of this window is open: its input goes nowhere (the
    // compositor may send it: xdg-dialog-v1 leaves that to clients).
    const blocked = ui.windows.modalOver(ui.building);
    while (window.nextEvent()) |e| {
        log.debug("event {f}", .{e});
        if (blocked and isInput(e)) {
            if (e == .touch) ui.touches.cancel(&ui.pending); // no fling under a modal
            continue;
        }
        if (e == .close and lock_window and !window.gone) continue;
        ui.addEvent(e);
        loop.touch();
        if (isInput(e)) loop.why.input = true else loop.why.window = true;
        if (e == .close) closing = true;
    }
    // #331: what UI Automation's clients asked of this window's elements, done as its input.
    if (@hasDecl(W, "takeAccessRequests")) for (window.takeAccessRequests()) |r| {
        if (!blocked) ui.applyRequest(r);
        loop.touch();
        loop.why.input = true;
    };
    if (@hasDecl(W, "accessWantsFrame") and window.accessWantsFrame()) loop.touch();
    // A fling's step, and another frame while it goes on; none under a
    // modal dialog (one going on as it opens stops there).
    if (blocked) {
        // Input queued before the dialog opened (a fling's scrolls) goes
        // nowhere either.
        var kept: event.Queue = .{ .dropped = ui.pending.dropped };
        while (ui.pending.pop()) |e| if (!isInput(e)) kept.push(e);
        ui.pending = kept;
        // So are values a screen reader set before it (review of #331).
        ui.value_requests = .{};
        ui.touches.cancel(&ui.pending);
        // A press held lets go: its release won't come through (no click).
        if (ui.input.active != .none) {
            ui.input.active = .none;
            loop.touch();
        }
        if (ui.pending.len > 0) loop.touch();
    }
    // Reduced motion come on: a fling going on stops.
    if (ui.touches.flinging() and (ui.reduced_motion orelse ui.system.reduceMotion())) {
        ui.touches.cancel(&ui.pending);
        loop.touch();
    }
    const queued = ui.pending.len;
    // A fling steps only when a frame can take the step: its distance is
    // worked out from its start, so a later step catches up, and none
    // waits in the queue to outlive a cancel.
    if (window.canDraw() and ui.touches.tick(ui.clock_ms, ui.scale, &ui.pending)) {
        loop.deadline = @min(loop.deadline orelse std.math.maxInt(i64), ui.clock_ms +| fling_step_ms);
    }
    if (ui.pending.len != queued) loop.touch();
    // Focus comes with a configure, not an event: a change redraws.
    if (isFocused(window) != loop.focused) {
        loop.focused = !loop.focused;
        loop.dirty = true;
        loop.why.window = true;
        if (loop.focused) loop.resend_text_area = true;
    }
    // So does a popup the system placed or closed.
    if (@hasField(W, "popup_changes") and window.popup_changes != loop.popup_changes) {
        loop.popup_changes = window.popup_changes;
        loop.dirty = true;
    }
    // So does the window list (#810).
    if (@hasDecl(W, "foreignChanges") and window.foreignChanges() != loop.foreign_changes) {
        loop.foreign_changes = window.foreignChanges();
        loop.dirty = true;
    }
    // So do the outputs (#924).
    if (@hasDecl(W, "outputChanges") and window.outputChanges() != loop.output_changes) {
        loop.output_changes = window.outputChanges();
        loop.dirty = true;
    }
    // So does a new zoom (the app's, or the main window's it follows).
    if (ui.zoomNow() != loop.zoom) {
        loop.zoom = ui.zoomNow();
        loop.dirty = true;
        loop.why.window = true;
    }
    // So does maximizing, tiling or who decorates the window.
    if (!std.meta.eql(windowFrameOf(window), loop.window_frame)) {
        loop.window_frame = windowFrameOf(window);
        loop.dirty = true;
        loop.why.window = true;
    }
    // A headless window's time ran out: no more input will come, so
    // its close is final, not one the app is asked about.
    // A layer or lock surface the compositor (or the lock) ended can't
    // draw again: its close is final, not the app's to confirm.
    if (closing and (lock_window or window.gone)) return true;
    const ended = closing and @hasField(W, "ended") and window.ended;
    ui.close_asked = closing and !ended;
    if (closing and (!ui.confirm_close or ended or !window.canDraw())) {
        // The app sees `close` in a frame built but not shown (the
        // window may be hidden and never get a frame callback). Asked
        // to confirm, it answers here; whatever it shows (a dialog)
        // is drawn once the window can draw (`dirty` stays).
        // ponytail: no force close when the app never answers; the
        // compositor's (GNOME's "not responding") is the way out.
        const size = window.reported_size;
        const f = try ui.buildFrame(window, loop.focused, @floatFromInt(size.width), @floatFromInt(size.height), size.scale, ctx, build);
        if (@hasDecl(W, "watchForeign")) try ui.syncForeign(window, &f, f.foreign_activate);
        if (@hasDecl(W, "watchOutputs")) try ui.syncOutputs(window, &f);
        if (f.close_window or !ui.confirm_close or ended) return true;
    }
    if (loop.dirty and window.canDraw()) {
        const hits = ui.glyphs.hits;
        const misses = ui.glyphs.misses;
        const runs_before = ui.runs.misses;
        const images_before = ui.images.misses;
        // ponytail: four clock reads a frame even when the core log
        // is off (~100 ns); gate on the log level if that ever shows.
        const px = try window.frame();
        const t0: std.Io.Timestamp = .now(io, .awake);
        ui.zone_news = loop.zone_changed;
        defer ui.zone_news = false;
        var f = try ui.buildFrame(window, loop.focused, @floatFromInt(px.width), @floatFromInt(px.height), px.scale, ctx, build);
        var quit = f.close_window;
        var acted = tookInput(&f);
        // Why: every build's answers, before a rebuild without them.
        var why = reasonsOf(&f);
        // Layout time of every build `build_ns` covers.
        var layout_sum = f.layout_ns;
        // Events held back for frames of their own (one click a frame,
        // #534): built now, routed where the widgets were shown, and
        // only the last shown, with the first window request asked.
        var held_request = f.window_request;
        var held_activate = f.foreign_activate;
        while (!quit and ui.input.split) {
            f = try ui.buildFrame(window, loop.focused, @floatFromInt(px.width), @floatFromInt(px.height), px.scale, ctx, build);
            quit = f.close_window;
            acted = acted or tookInput(&f);
            why = why.with(reasonsOf(&f));
            layout_sum +|= f.layout_ns;
            if (held_request == null) held_request = f.window_request;
            if (f.foreign_activate) |id| held_activate = id;
        }
        f.window_request = held_request;
        if (acted) {
            // Input (or a portal's answer) may change what was drawn
            // before the widget that took it (a theme switch, a
            // dialog's own Close): build
            // again without the events and show that, so a frame
            // never shows the state before its own input.
            // ponytail: two builds per input frame; build is cheap
            // next to rendering, measure if an app's isn't.
            const asked = f.window_request;
            ui.hold_events = true;
            defer ui.hold_events = false;
            f = try ui.buildFrame(window, loop.focused, @floatFromInt(px.width), @floatFromInt(px.height), px.scale, ctx, build);
            layout_sum +|= f.layout_ns;
            if (f.window_request == null) f.window_request = asked;
            if (f.foreign_activate) |id| held_activate = id;
            quit = quit or f.close_window;
            loop.acted = true;
        }
        // This frame is shown: its edits (carried ones too) go with it.
        ui.dropEdits(ui.building);
        if (@hasDecl(W, "watchForeign")) try ui.syncForeign(window, &f, held_activate);
        if (@hasDecl(W, "watchOutputs")) try ui.syncOutputs(window, &f);
        if (quit) return true;
        if (f.window_request) |r| if (@hasDecl(W, "request")) try window.request(r);
        if (@hasDecl(W, "setMaximizeButton")) window.setMaximizeButton(f.maximize_button);
        try window.setCursor(f.cursor);
        if (f.title) |t| if (!std.mem.eql(u8, t, ui.title.items)) {
            try window.setTitle(t);
            ui.title.clearRetainingCapacity();
            try ui.title.appendSlice(ui.gpa, t);
        };
        if (@hasDecl(W, "setTextInput") and (loop.resend_text_area or !std.meta.eql(f.text_area, ui.text_area))) {
            try window.setTextInput(f.text_area);
            ui.text_area = f.text_area;
            loop.resend_text_area = false;
        }
        if (ui.debug) |d| try d.frameOf(@backingInt(ui.building), px.width, px.height, Shot{ .ui = ui, .f = &f }, Shot.draw, .fromFrame(&f, null));
        const t1: std.Io.Timestamp = .now(io, .awake);
        // Only what changed is drawn and shown; a frame that changed
        // nothing just waits for the next one.
        const glyphs_now: DrawnGlyphs = .{ .contrast = ui.glyphs.contrast, .hint_max_px = ui.glyphs.hint_max_px };
        const glyphs_changed = if (ui.drawn_glyphs) |d| !d.eql(glyphs_now) else false;
        ui.drawn_glyphs = glyphs_now;
        const overlaid = ui.overlay.on();
        const area = try ui.damage.next(ui.gpa, f.list.commands.items, px.buffer, px.width, px.height, .{
            .force = window.needsCommit() or glyphs_changed or overlaid or ui.overlay_clear > 0,
            .fonts = ui.glyphs.fonts.items,
        });
        // #1143: under an overlay the whole frame is drawn and shown (the
        // buffers take turns: a part would keep an older outline), the
        // outlines over it; once off, two whole frames clear them.
        var shown_areas: [Damage.Region.max_areas]Damage.Area = undefined;
        var shown_len: usize = 0;
        if (area) |region| {
            var b: Bitmap = .{ .pixels = px.pixels, .width = px.width, .height = px.height, .stride = px.stride };
            if (overlaid) {
                const whole: Damage.Area = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(px.width), .y1 = @intCast(px.height) };
                try ui.renderArea(&f, &b, whole);
                drawOverlay(ui.overlay, &b, region.slice(), ui.input.next.items, px.scale);
                shown_areas[0] = whole;
                shown_len = 1;
                ui.overlay_clear = 2;
            } else {
                for (region.slice()) |a| {
                    try ui.renderArea(&f, &b, a);
                    shown_areas[shown_len] = a;
                    shown_len += 1;
                }
                ui.overlay_clear -|= 1;
            }
        }
        // ponytail: shrunk images (like text runs, `begin`) are kept by
        // the main window's frames: one only another window draws is
        // averaged again after each of the main's. Sweep once per turn,
        // over every window's frame, if apps draw big pictures there.
        if (ui.building == ui.windows.hearer()) ui.images.sweep(f.list.commands.items);
        const t2: std.Io.Timestamp = .now(io, .awake);
        if (area != null) {
            const WindowArea = W.Area;
            var shown: [Damage.Region.max_areas]WindowArea = undefined;
            for (shown_areas[0..shown_len], 0..) |a, i| shown[i] = .{ .x = a.x0, .y = a.y0, .width = a.x1 - a.x0, .height = a.y1 - a.y0 };
            try window.present(px, shown[0..shown_len]);
        } else if (f.redraw) try window.requestFrame();
        if (@hasDecl(W, "syncPopups")) try ui.showPopups(window, &f);
        // #331: UI Automation answers from the frame shown (every window its own provider).
        if (@hasDecl(W, "setSemantics")) window.setSemantics(ui.semantics, ui.title.items);
        // Screen readers hear what this frame changed: the main window's
        // now, with the others' trees as sent; another's once every
        // window's state is back in place (`run`).
        if (!is_main) {
            ui.a11y_others = true;
        } else if (builtin.os.tag == .linux) if (ui.accessibility) |a| {
            var views: [Bridge.max_windows]Bridge.View = undefined;
            if (try a.frame(ui.accessibleViews(loop.focused, &views))) a11y_busy.* = true;
        };
        const t3: std.Io.Timestamp = .now(io, .awake);
        // The inspector's nodes are this frame's, drawn anew or not (a pick
        // asked of an idle app).
        if (ui.inspector.on and is_main) ui.inspector.shownFrame();
        if (area != null) { // shown: a frame that changed nothing wasn't
            ui.frames_shown += 1;
            // #1137: another window shows: the splash screens go.
            if (!ui.splash) for (ui.windows.open.items) |x| if (x.state.splash) {
                x.close_now = true;
            };
            ui.last_frame = .{ .build_ns = ns(t0, t1), .render_ns = ns(t1, t2), .present_ns = ns(t2, t3), .layout_ns = layout_sum, .reasons = loop.why.with(why.with(reasonsOf(&f))), .window = @backingInt(ui.building), .runs_shaped = @intCast(@min(ui.runs.misses -| runs_before, std.math.maxInt(u32))), .images_averaged = @intCast(@min(ui.images.misses -| images_before, std.math.maxInt(u32))), .filtered = ui.debug != null and filteredList(f.list.commands.items) };
            loop.why = .{};
            ui.frame_times.add(ui.last_frame);
            if (ui.profile.on) {
                const p = &ui.profile;
                const wid = ui.last_frame.window;
                p.add(.{ .name = "frame", .cat = .frame, .window = wid, .ts_ns = t0.nanoseconds, .dur_ns = ns(t0, t3) });
                p.add(.{ .name = "build", .cat = .phase, .window = wid, .ts_ns = t0.nanoseconds, .dur_ns = ns(t0, t1) });
                p.add(.{ .name = "render", .cat = .phase, .window = wid, .ts_ns = t1.nanoseconds, .dur_ns = ns(t1, t2) });
                p.add(.{ .name = "present", .cat = .phase, .window = wid, .ts_ns = t2.nanoseconds, .dur_ns = ns(t2, t3) });
                p.add(.{ .name = "glyph cache bytes", .cat = .counter, .window = wid, .ts_ns = t3.nanoseconds, .dur_ns = ui.glyphs.bytes });
                p.add(.{ .name = "image cache bytes", .cat = .counter, .window = wid, .ts_ns = t3.nanoseconds, .dur_ns = ui.images.bytes });
                p.add(.{ .name = "text runs", .cat = .counter, .window = wid, .ts_ns = t3.nanoseconds, .dur_ns = ui.runs.count() });
            }
            if (ui.debug) |d| d.note(.{ .frame = .{
                .window = @backingInt(ui.building),
                .build_ns = ui.last_frame.build_ns,
                .layout_ns = ui.last_frame.layout_ns,
                .render_ns = ui.last_frame.render_ns,
                .present_ns = ui.last_frame.present_ns,
                .damage_px = area.?.pixels(),
                .areas = @intCast(area.?.len),
                .reasons = @bitCast(ui.last_frame.reasons),
                .slowest = @backingInt(ui.last_frame.slowest()),
            } });
        }
        log.debug("frame {d}x{d} at {d:.2}x: build {d:.2} ms, render {d:.2} ms ({d} px damaged in {d} areas), present {d:.2} ms; {d} commands; glyphs {d} hit, {d} missed", .{
            px.width,                   px.height,                 px.scale,
            ms(t0, t1),                 ms(t1, t2),                if (area) |r| r.pixels() else 0,
            if (area) |r| r.len else 0, ms(t2, t3),                f.list.commands.items.len,
            ui.glyphs.hits - hits,      ui.glyphs.misses - misses,
        });
        loop.dirty = f.redraw or ui.pending.len > 0; // events held back: another frame
        if (f.redraw_in) |later| loop.deadline = @min(loop.deadline orelse std.math.maxInt(i64), ui.clock_ms +| later);
        // A zoom the frame set: another frame, at once (as `redrawIn(0)`:
        // a frame that showed nothing new has no frame callback coming).
        if (ui.zoomNow() != f.zoom) loop.deadline = ui.clock_ms;
        if (f.redraw_at) |at| loop.wall_deadline = @min(loop.wall_deadline orelse std.math.maxInt(i96), at.ns);
        loop.zone_changed = false;
    } else if (loop.dirty) if (ui.debug) |d| if ((d.wantsFrameOf(@backingInt(ui.building)) and !loop.built_hidden) or d.starved(window, ui.pending.len)) {
        // Compositors send no frame callbacks to hidden windows
        // (minimized, another workspace): a screenshot or wait_idle,
        // or input waiting for the app to take its events, would wait
        // forever. Build the frame off screen for them; the window
        // shows its own once it can draw (`dirty` stays).
        const size = window.reported_size;
        var f = try ui.buildFrame(window, loop.focused, @floatFromInt(size.width), @floatFromInt(size.height), size.scale, ctx, build);
        // One frame a turn here: events held back for frames of their
        // own route anew next turn, not against the frame this split
        // began with (#534).
        ui.input.split = false;
        if (@hasDecl(W, "watchForeign")) try ui.syncForeign(window, &f, f.foreign_activate);
        if (@hasDecl(W, "watchOutputs")) try ui.syncOutputs(window, &f);
        if (f.close_window) return true;
        // It took the frame's input: a close or maximize clicked in it
        // is asked for here, or never.
        if (f.window_request) |r| if (@hasDecl(W, "request")) try window.request(r);
        if (@hasDecl(W, "setMaximizeButton")) window.setMaximizeButton(f.maximize_button);
        try d.frameOf(@backingInt(ui.building), size.width, size.height, Shot{ .ui = ui, .f = &f }, Shot.draw, .fromFrame(&f, null));
        // ponytail: events held back for the next frame (a second
        // drop) wait here for the next event or request; build again
        // at once if a hidden window ever needs it.
        loop.built_hidden = true;
    };
    return false;
}

/// A value asked for a widget (`Frame.requestedValue`).
pub const ValueRequest = struct { id: Id, value: f64 };

/// Values screen readers set, a widget each (review of #331: two sliders set before a frame takes them each get
/// theirs): a widget's later value replaces its earlier one.
pub const ValueRequests = struct {
    items: [max]ValueRequest = undefined,
    len: u8 = 0,

    /// ponytail: past this many widgets in one frame the rest are dropped; a list if a client sets more.
    pub const max = 16;

    pub fn put(v: *ValueRequests, r: ValueRequest) void {
        for (v.items[0..v.len]) |*it| if (it.id == r.id) {
            it.value = r.value;
            return;
        };
        if (v.len == max) return;
        v.items[v.len] = r;
        v.len += 1;
    }

    pub fn get(v: *const ValueRequests, id: Id) ?f64 {
        for (v.items[0..v.len]) |it| if (it.id == id) return it.value;
        return null;
    }
};

/// Does what a screen reader asked (`Bridge.Request`) through the app's
/// input, as a user would: a click as pointer events, focus as
/// `Frame.focus` does it, a value for the next frame's widget.
/// A screen reader's request (AT-SPI's `Bridge.Request`, UI Automation's `uia.Request`: the same shape) done
/// through the app's input.
fn applyRequest(ui: *Ui, request: anytype) void {
    switch (request) {
        .click => |p| {
            ui.addEvent(.{ .pointer_motion = .{ .x = p.x, .y = p.y } });
            ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y } });
            ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y } });
        },
        .focus => |id| {
            ui.input.focused = id;
            ui.input.focus_by_key = false;
        },
        .value => |v| ui.value_requests.put(.{ .id = v.id, .value = v.to }),
    }
}

/// Where a layer goes (`Frame.pushLayer`): higher over lower, all over
/// the base.
pub const Layer = enum(u8) {
    /// Modal dialogs: over the window, under the popups opened in them.
    modal = 1,
    /// Popups, menus, dropdowns.
    popup = 2,
    /// Tooltips: over everything.
    tooltip = 3,
};

/// A popup's layer drawn on a surface of its own (`Frame.pushPopup`):
/// its commands, in the window's pixels.
pub const NativeLayer = struct { key: u64, list: DrawList };

/// A layer's commands and input regions, kept until `Frame.end`.
const Layered = struct {
    z: Layer,
    /// The popup it goes on (`Frame.pushPopup`); 0 for the window.
    popup: u64 = 0,
    list: DrawList = .{},
    regions: []const routing.Region = &.{},
};

/// A layer being built: where it is in `layers`, the list it replaced
/// in `Frame.list`, and where its regions and clips start.
const OpenLayer = struct {
    index: usize,
    outer: DrawList,
    regions_from: usize,
    clips_from: usize,
    input_clips_from: usize,
};

/// The part of `b` inside `a` (empty, at `b`'s corner, when none is).
fn cut(a: DrawList.Rect, b: DrawList.Rect) DrawList.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @max(x0, @min(a.x + a.w, b.x + b.w));
    const y1 = @max(y0, @min(a.y + a.h, b.y + b.h));
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Whether `b` has any part inside `a` (never when either is empty:
/// disjoint clips cut down to nothing).
fn overlaps(a: DrawList.Rect, b: DrawList.Rect) bool {
    if (a.w <= 0 or a.h <= 0 or b.w <= 0 or b.h <= 0) return false;
    return b.x < a.x + a.w and b.x + b.w > a.x and b.y < a.y + a.h and b.y + b.h > a.y;
}

// The tests written inside `Frame` (#954's).
test {
    _ = Frame;
}

/// A window's clipboard, for frames: the window and its methods
/// (`setClipboard`, `readClipboard`; for the primary selection
/// `setPrimary`, `readPrimary`) with platform errors logged.
pub const Clipboard = struct {
    window: *anyopaque,
    set: *const fn (*anyopaque, []const u8) error{OutOfMemory}!Copied,
    read: *const fn (*anyopaque, std.mem.Allocator) error{OutOfMemory}!?[]u8,
    /// Several formats at once (`setClipboardData`, `readClipboardData`);
    /// null for a backend with text only.
    set_data: ?*const fn (*anyopaque, []const formats.Item) error{OutOfMemory}!Copied = null,
    read_data: ?*const fn (*anyopaque, std.mem.Allocator, []const []const u8) error{OutOfMemory}!?formats.Data = null,

    /// Where copied text went.
    pub const Copied = enum { published, local, failed };

    /// The largest image `Frame.pasteImage` decodes, in pixels (16 Mi:
    /// 4096 × 4096, 64 MiB decoded).
    pub const max_image_pixels = 1 << 24;

    /// The clipboard of `window`, or null when its backend has none.
    fn of(window: anytype) ?Clipboard {
        return through(window, "setClipboard", "readClipboard");
    }

    /// The primary selection of `window`, or null when its backend has
    /// none.
    fn primaryOf(window: anytype) ?Clipboard {
        return through(window, "setPrimary", "readPrimary");
    }

    fn through(window: anytype, comptime set_fn: []const u8, comptime read_fn: []const u8) ?Clipboard {
        const W = @TypeOf(window.*);
        if (!@hasDecl(W, set_fn)) return null;
        const S = struct {
            fn set(ptr: *anyopaque, text: []const u8) error{OutOfMemory}!Copied {
                const w: *W = @ptrCast(@alignCast(ptr));
                const published = @field(W, set_fn)(w, text) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    std.log.scoped(.core).warn("copy failed: {t}", .{err});
                    return .failed;
                };
                return if (published) .published else .local;
            }
            fn read(ptr: *anyopaque, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
                const w: *W = @ptrCast(@alignCast(ptr));
                return @field(W, read_fn)(w, gpa) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    std.log.scoped(.core).warn("paste failed: {t}", .{err});
                    return null;
                };
            }
        };
        const D = struct {
            fn set(ptr: *anyopaque, items: []const formats.Item) error{OutOfMemory}!Copied {
                const w: *W = @ptrCast(@alignCast(ptr));
                const published = @field(W, set_fn ++ "Data")(w, items) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    std.log.scoped(.core).warn("copy failed: {t}", .{err});
                    return .failed;
                };
                return if (published) .published else .local;
            }
            fn read(ptr: *anyopaque, gpa: std.mem.Allocator, wanted: []const []const u8) error{OutOfMemory}!?formats.Data {
                const w: *W = @ptrCast(@alignCast(ptr));
                return @field(W, read_fn ++ "Data")(w, gpa, wanted) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    std.log.scoped(.core).warn("paste failed: {t}", .{err});
                    return null;
                };
            }
        };
        const data = @hasDecl(W, set_fn ++ "Data");
        return .{
            .window = window,
            .set = S.set,
            .read = S.read,
            .set_data = if (data) D.set else null,
            .read_data = if (data) D.read else null,
        };
    }
};

/// A built frame, for the debug server's screenshots.
const Shot = struct {
    ui: *Ui,
    f: *const Frame,

    fn draw(s: Shot, b: *Bitmap) anyerror!void {
        try s.ui.render(s.f, b);
        // Popups on surfaces of their own, over the window where they
        // are (a screenshot holds the window alone: cut at its edge).
        const area: Damage.Area = .{ .x0 = 0, .y0 = 0, .x1 = b.width, .y1 = b.height };
        for (s.f.native_layers.items) |l| {
            try software.renderThreaded(s.ui.gpa, l.list.commands.items, b, area, &s.ui.rasterizer.?, &s.ui.glyphs, &s.ui.images, &s.ui.render_threads);
        }
    }
};

/// Names already warned of as missing (`Frame.style`), by hash.
// ponytail: the first 32 names, then silence.
pub const Missing = struct {
    seen: [32]u64 = undefined,
    len: usize = 0,

    /// Whether `name` is new here: remembered then, while there's room.
    fn first(m: *Missing, name: []const u8) bool {
        const h = std.hash.Wyhash.hash(0, name);
        if (std.mem.indexOfScalar(u64, m.seen[0..m.len], h) != null or m.len == m.seen.len) return false;
        m.seen[m.len] = h;
        m.len += 1;
        return true;
    }
};

/// #1141: whether `p` is on this thread's stack, above the caller's
/// frame: a caller's locals (a guess by address, Debug only: within
/// `stack_guess` bytes above this function's frame).
fn onStack(p: anytype) bool {
    const stack_guess = 1 << 20;
    const here = @frameAddress();
    const at = @intFromPtr(p);
    return at > here and at - here < stack_guess;
}

/// Whether `window` is focused: its `activated`, for backends that have
/// one; otherwise always.
/// Now, in ms: a headless window's clock (tests step it), else the
/// system's monotonic clock.
/// Audits the theme frames draw with (`frameTheme`) when it changed
/// since the last frame, with a `warn` per pair under its minimum.
/// Returns how many it warned of.
fn auditTheme(ui: *Ui) usize {
    const theme = ui.frameTheme();
    if (ui.audited_theme) |t| if (std.meta.eql(t, theme.*)) return 0;
    ui.audited_theme = theme.*;
    var buf: [Theme.max_findings]Theme.Finding = undefined;
    const found = theme.audit(&buf);
    for (found) |x| log.warn("theme contrast: {f}", .{theme.describe(x)});
    return found.len;
}

/// The theme frames draw with: `theme`, or its `highContrast` when the
/// app (`high_contrast`) or else the desktop (`system.contrast`) asks.
fn frameTheme(ui: *Ui) *const Theme {
    const base = ui.baseTheme();
    if (!(ui.high_contrast orelse (ui.system.contrast == .high))) return base;
    if (ui.high_contrast_theme) |*c| if (std.meta.eql(c[0], base.*)) return &c[1];
    ui.high_contrast_theme = .{ base.*, base.highContrast() };
    return &ui.high_contrast_theme.?[1];
}

/// The app's theme: its styles file's (`styles`) when it has one, else
/// `theme`.
fn baseTheme(ui: *const Ui) *const Theme {
    if (ui.styles) |set| if (set.theme) |*t| return t;
    return &ui.theme;
}

fn clockMs(io: std.Io, window: anytype) i64 {
    if (@hasField(@TypeOf(window.*), "clock")) return window.clock;
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).toNanoseconds(), std.time.ns_per_ms));
}

/// The wall clock for `window`: a headless window's `wall_ns` moved by
/// its clock, else the system's real-time clock.
fn wallOf(io: std.Io, window: anytype) time.Instant {
    if (!@hasField(@TypeOf(window.*), "wall_ns")) return .now(io);
    const at = @as(i128, window.wall_ns) +| @as(i128, window.clock) * std.time.ns_per_ms;
    return .{ .ns = @intCast(std.math.clamp(at, time.Instant.min.ns, time.Instant.max.ns)) };
}

/// The window's frame as `Frame.window` gives it; a window that doesn't
/// say is decorated by the system.
fn windowFrameOf(window: anytype) WindowFrame {
    const W = @TypeOf(window.*);
    if (!@hasField(W, "decorations")) return .{};
    const limits: platform_frame.Limits = if (@hasField(W, "limits")) window.limits else .{};
    return .{ .decorations = window.decorations, .state = window.state, .capabilities = window.capabilities, .limits = limits };
}

/// What the accessibility bridge answers from: the last frame's tree and
/// the window it is in, at the size and scale the tree was built at.
fn accessibleView(ui: *const Ui, focused: bool) Bridge.View {
    return viewOf(ui.semantics, ui.semantics_size, ui.title.items, focused);
}

/// The view of every window for screen readers (`Bridge.View.others`):
/// the main one's, its state in `ui` (not while another's frame is
/// built), and the others' in `others`.
fn accessibleViews(ui: *const Ui, focused: bool, others: *[Bridge.max_windows]Bridge.View) Bridge.View {
    var v = accessibleView(ui, focused);
    const open = ui.windows.open.items;
    // Lock surfaces open (#926: locking, locked, or not yet closed after
    // an unlock), they come first, the one with the keyboard first of
    // all: what the user sees; the app's windows after them.
    const lead: ?usize = for (open, 0..) |x, i| {
        if (x.lock and x.loop.focused) break i;
    } else null;
    var n: usize = 0;
    for (0..3) |pass| for (open, 0..) |x, i| {
        const take = switch (pass) {
            0 => i == lead,
            1 => x.lock and i != lead,
            else => !x.lock,
        };
        if (!take or n == others.len) continue;
        others[n] = viewOf(x.state.semantics, x.state.semantics_size, x.state.title.items, x.loop.focused);
        others[n].window = @backingInt(x.id);
        others[n].source = ui.text_source;
        n += 1;
        if (pass < 2) v.main_at = @intCast(n);
    };
    // Gone (#563) or never there (#925): not one screen readers see.
    if (ui.windows.main_gone) v.main_at = null;
    v.others = others[0..n];
    v.source = ui.text_source;
    return v;
}

fn viewOf(nodes: []const Semantics.Node, size: Event.Size, title: []const u8, focused: bool) Bridge.View {
    return .{
        .nodes = nodes,
        .title = title,
        .width = size.width,
        .height = size.height,
        .scale = if (size.scale > 0) size.scale else 1,
        .active = focused,
    };
}

fn isFocused(window: anytype) bool {
    const W = @TypeOf(window.*);
    return if (@hasField(W, "activated")) window.activated else true;
}

/// What `Ui.drawn_glyphs` keeps: the settings glyphs were drawn with.
const DrawnGlyphs = struct {
    contrast: TextContrast,
    hint_max_px: f32,

    fn eql(a: DrawnGlyphs, b: DrawnGlyphs) bool {
        return a.hint_max_px == b.hint_max_px and std.mem.eql(u8, std.mem.asBytes(&a.contrast), std.mem.asBytes(&b.contrast));
    }
};

/// #1143: what the debug overlay outlines over each frame shown, drawn
/// into the window's buffer after the frame, never in its draw list.
pub const Overlay = struct {
    /// The areas each frame repainted (red).
    damage: bool = false,
    /// Every widget's region built (blue): the whole frame is drawn
    /// again while it's on.
    widgets: bool = false,
    /// #1148: a debug client is connected: a bar across the window's top
    /// (amber when it may change the app, blue read-only). Set by `run`.
    connected: Connected = .none,

    pub const Connected = enum { none, writable, read_only };

    pub fn on(o: Overlay) bool {
        return o.damage or o.widgets or o.connected != .none;
    }
};

/// #1143: `area`'s edges, 1 px (2 at 2x), in `c` over `b`.
fn outline(b: *Bitmap, a: Damage.Area, c: Color, scale: f32) void {
    const t: i32 = @max(1, @as(i32, @intFromFloat(@round(scale))));
    const x0 = a.x0;
    const y0 = a.y0;
    const x1 = a.x1;
    const y1 = a.y1;
    if (x1 <= x0 or y1 <= y0) return;
    b.fillRect(x0, y0, x1, @min(y1, y0 + t), c);
    b.fillRect(x0, @max(y0, y1 - t), x1, y1, c);
    b.fillRect(x0, y0, @min(x1, x0 + t), y1, c);
    b.fillRect(@max(x0, x1 - t), y0, x1, y1, c);
}

/// #1143: the overlay over a frame just drawn into `b`: its damage areas
/// and, asked, its widgets' regions (in `regions`, window pixels).
fn drawOverlay(o: Overlay, b: *Bitmap, areas: []const Damage.Area, regions: []const routing.Region, scale: f32) void {
    if (o.widgets) for (regions) |r| {
        const x0 = @max(0, @floor(r.rect.x));
        const y0 = @max(0, @floor(r.rect.y));
        const x1 = @min(@as(f32, @floatFromInt(b.width)), @ceil(r.rect.x + r.rect.w));
        const y1 = @min(@as(f32, @floatFromInt(b.height)), @ceil(r.rect.y + r.rect.h));
        if (x1 <= x0 or y1 <= y0) continue;
        outline(b, .{ .x0 = @intFromFloat(x0), .y0 = @intFromFloat(y0), .x1 = @intFromFloat(x1), .y1 = @intFromFloat(y1) }, overlay_widget, scale);
    };
    if (o.damage) for (areas) |a| outline(b, a, overlay_damage, scale);
    if (o.connected != .none) {
        const t: i32 = @max(3, @as(i32, @intFromFloat(@round(3 * scale))));
        b.fillRect(0, 0, @intCast(b.width), @min(t, @as(i32, @intCast(b.height))), if (o.connected == .writable) overlay_connected else overlay_read_only);
    }
}

const overlay_connected: Color = .hexa(0xff9f0aff);
const overlay_read_only: Color = .hexa(0x0a84ffff);

test "#1143: the overlay outlines damage areas and widgets' regions, inside the bitmap" {
    var px: [16 * 8]u32 = @splat(0);
    var b: Bitmap = .{ .pixels = &px, .width = 16, .height = 8, .stride = 16 };
    const regions = [_]routing.Region{.{ .id = @fromBackingInt(@intCast(1)), .rect = .{ .x = 1, .y = 1, .w = 40, .h = 3 }, .sense = .{} }};
    drawOverlay(.{ .damage = true, .widgets = true }, &b, &.{.{ .x0 = 8, .y0 = 4, .x1 = 12, .y1 = 8 }}, &regions, 1);
    try testing.expect(px[1 * 16 + 1] != 0); // the widget's corner
    try testing.expect(px[2 * 16 + 5] == 0); // inside it, nothing
    try testing.expect(px[4 * 16 + 8] != 0); // the damage's corner
    try testing.expect(px[6 * 16 + 10] == 0);
    px = @splat(0);
    drawOverlay(.{}, &b, &.{.{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 8 }}, &regions, 1);
    for (px) |p| try testing.expectEqual(0, p);
    // #1148: a client connected: a bar across the top, nothing under it.
    drawOverlay(.{ .connected = .read_only }, &b, &.{}, &regions, 1);
    for (0..16) |x| try testing.expect(px[x] != 0 and px[2 * 16 + x] != 0);
    for (0..16) |x| try testing.expectEqual(0, px[3 * 16 + x]);
}

const overlay_damage: Color = .hexa(0xff3b30cc);
const overlay_widget: Color = .hexa(0x0a84ffaa);

/// Where a shown frame's time went, in nanoseconds.
pub const FrameTime = struct {
    /// The app's build (widgets, layout) and what follows it before
    /// drawing (cursor, title, input method area).
    build_ns: u64 = 0,
    /// Damage and drawing into the buffer.
    render_ns: u64 = 0,
    /// Handing the buffer to the window.
    present_ns: u64 = 0,
    /// #1142: of `build_ns`, the builder's layout (`zui.builder`'s
    /// solve passes); 0 for widgets laid out by hand.
    layout_ns: u64 = 0,
    /// #1142: why the frame was built.
    reasons: stats_.Reasons = .{},
    /// #1142: the window it was for (`WindowId`'s number, 0 the main).
    window: u32 = 0,
    /// #1145: text runs it shaped (cache misses) and images it averaged
    /// down (shrunk past 2x, not from the cache).
    runs_shaped: u32 = 0,
    images_averaged: u32 = 0,
    /// #1145: its list holds a filter or backdrop: drawn on one thread.
    filtered: bool = false,

    /// Build, render and present time together, in ns.
    pub fn total(t: FrameTime) u64 {
        return t.build_ns + t.render_ns + t.present_ns;
    }

    /// A frame's phases, the build less its layout apart (#1142).
    pub const Phase = enum { build, layout, render, present };

    /// The phase that took longest: where a slow frame's time went.
    pub fn slowest(t: FrameTime) Phase {
        const parts = [_]u64{ t.build_ns -| t.layout_ns, t.layout_ns, t.render_ns, t.present_ns };
        var at: usize = 0;
        for (parts, 0..) |p, i| if (p > parts[at]) {
            at = i;
        };
        return @fromBackingInt(@intCast(at));
    }

    /// One frame as JSON: its window, times in ns, reasons, slowest
    /// phase.
    pub fn jsonStringify(t: FrameTime, w: *std.json.Stringify) std.json.Stringify.Error!void {
        try w.write(.{ .window = t.window, .build_ns = t.build_ns, .layout_ns = t.layout_ns, .render_ns = t.render_ns, .present_ns = t.present_ns, .reasons = t.reasons, .slowest = @tagName(t.slowest()) });
    }
};

fn ns(from: std.Io.Timestamp, to: std.Io.Timestamp) u64 {
    return @intCast(@max(0, from.durationTo(to).toNanoseconds()));
}

fn ms(from: std.Io.Timestamp, to: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(from.durationTo(to).toNanoseconds())) / std.time.ns_per_ms;
}

/// Starts a frame `width` × `height` pixels at `scale`, discarding the
/// previous frame's memory but keeping its capacity.
pub fn begin(ui: *Ui, width: f32, height: f32, scale: f32) error{OutOfMemory}!Frame {
    ui.semantics = &.{}; // in the arena, about to be reset
    ui.drawn = &.{};
    ui.drawn_popups = &.{};
    ui.drawn_inactive = 0;
    _ = ui.arena.reset(.retain_capacity);
    const arena = ui.arena.allocator();
    // The frame gets the pending events, up to a drop or a release
    // followed by a new drag (from another app) or a second drop, or a
    // release by a left press: the rest wait for the next frame, so
    // each drop has its own drag and each click its own frame (#534).
    const n = if (ui.hold_events) 0 else takes(&ui.pending);
    // Split: the frames that take the rest route as this one does.
    const rest = n < ui.pending.len;
    const events = try arena.alloc(Event, n);
    // Answered opens go with the events: to the frame that sees input.
    var opened: []const Opened = &.{};
    var chosen: []const Chosen = &.{};
    var picked_colors: []const PickedColor = &.{};
    var print_setups: []const PrintSetup = &.{};
    var printed: []const Printed = &.{};
    var actions: []const NotificationAction = &.{};
    var activations: []const Activation = &.{};
    var tray_events: []const TrayEvent = &.{};
    var global_shortcuts: []const []const u8 = &.{};
    var secret_answers: []const secrets.Answer = &.{};
    var launch_tokens: []const LaunchToken = &.{};
    // They go to the main window's frames (`run` builds it first), or
    // once it closed to the first window still open (#563).
    const is_main = ui.building == ui.windows.hearer();
    if (ui.desktop) |*d| if (!ui.hold_events and is_main) {
        // A sign-in's browser open is zui's, not the app's.
        var opens: std.ArrayList(Opened) = .empty;
        for (d.opened.items) |o| if (!ui.sign_in.openAnswered(&ui.net, o.id, o.result == .opened)) try opens.append(arena, o);
        opened = opens.items;
        d.opened.clearRetainingCapacity();
        for (d.chosen.items) |c| try ui.assets.chose(c.id, c.paths);
        const picks = try arena.alloc(Chosen, d.chosen.items.len);
        for (picks, d.chosen.items) |*to, from| to.* = try from.dupe(arena);
        chosen = picks;
        d.clearChosen();
        picked_colors = try arena.dupe(PickedColor, d.picked.items);
        d.clearPicked();
        const setups = try arena.alloc(PrintSetup, d.prepared.items.len);
        for (setups, d.prepared.items) |*to, from| to.* = try from.dupe(arena);
        print_setups = setups;
        printed = try arena.dupe(Printed, d.printed.items);
        d.clearPrints();
        actions = try arena.dupe(NotificationAction, d.actions.items);
        d.actions.clearRetainingCapacity();
        // A sign-in's scheme redirect is zui's too (its token already
        // went to the window, in `run`); an open left with nothing goes.
        var acts: std.ArrayList(Activation) = .empty;
        for (d.activations.items) |from| {
            var a = try from.dupe(arena);
            if (a.kind == .open) {
                var files: std.ArrayList([]const u8) = .empty;
                for (a.files) |x| if (!ui.sign_in.claim(x)) try files.append(arena, x);
                if (files.items.len == 0 and a.files.len > 0) continue;
                a.files = files.items;
            }
            try acts.append(arena, a);
        }
        activations = acts.items;
        d.clearActivations();
        tray_events = try arena.dupe(TrayEvent, d.tray.events.items);
        d.tray.clearEvents();
        if (builtin.os.tag == .linux or builtin.os.tag == .windows) {
            const names = try arena.alloc([]const u8, d.shortcuts.activated.items.len);
            for (names, d.shortcuts.activated.items) |*name, *p| name.* = try arena.dupe(u8, p.id());
            global_shortcuts = names;
            d.shortcuts.clearActivated();
        }
        // The secrets the last frame heard are zeroed here.
        secret_answers = try d.keyring.takeAnswers(arena);
    };
    if (!ui.hold_events and is_main and ui.windows.launch_answers.len > 0) {
        const lt = try arena.alloc(LaunchToken, ui.windows.launch_answers.len);
        for (lt) |*t| t.* = ui.windows.launch_answers.pop().?;
        launch_tokens = lt;
    }
    // And by a held rebuild of the frame that heard them, which hears
    // nothing: they live one frame, not until the next input.
    if (ui.desktop) |*d| if (ui.hold_events and is_main) d.keyring.wipeHanded();
    // The debug server hears that the portals answered, never with what.
    if (ui.debug) |dbg| if (!ui.hold_events) notePortals(dbg, @backingInt(ui.building), opened, chosen, picked_colors, print_setups, printed, actions, secret_answers);
    // What's in flight, before anything is taken: listing it takes
    // nothing, so running out of memory here loses no answer.
    const transfers = try ui.net.progress(arena);
    const downloading = downloading: {
        var list: std.ArrayList(Net.Progress) = .empty;
        for (transfers) |p| if (p.download) try list.append(arena, p);
        break :downloading list.items;
    };
    // Requests answered too.
    // Chunks first: a stream's answer waits for its last one.
    const chunks: []const Chunk = if (ui.hold_events or !is_main) &.{} else try ui.net.takeChunks(arena);
    const server_events: []const ServerEvent = if (ui.hold_events or !is_main) &.{} else try ui.net.takeEvents(arena, ui.clock_ms);
    const socket_events: []const SocketEvent = if (ui.hold_events or !is_main) &.{} else try Net.sockets.take(&ui.net, arena);
    const fetched: []const Fetched = if (ui.hold_events or !is_main) &.{} else try ui.net.take(arena);
    const downloaded: []const Downloaded = if (ui.hold_events or !is_main) &.{} else try ui.net.takeDownloads(arena);
    const signed_in: []const SignedIn = if (ui.hold_events or !is_main) &.{} else try ui.sign_in.take(arena);
    const signing_in = try ui.sign_in.pending(arena);
    // The app's timers, fds and posts go with the events too.
    const heard: Sources.Heard = if (ui.hold_events or !is_main) .{} else try ui.sources.take(arena);
    // Actions a debug client fired for this window (#946), before the frame's own.
    if (ui.debug) |d| d.read_only = ui.debug_read_only; // as it is now, not as the last poll saw it
    const debug_fired: std.ArrayList([]const u8) = if (ui.hold_events) .empty else if (ui.debug) |d| try d.takeFired(@backingInt(ui.building), arena) else .empty;
    const targets = try arena.alloc(Id, n); // before anything changes
    const before = ui.pointer;
    if (ui.scale == 0) ui.scale = scale; // no resize has said it yet
    const scale_before = ui.scale;
    for (events) |*e| {
        e.* = ui.pending.pop().?;
        trackPointer(&ui.pointer, &ui.scale, e.*);
    }
    const held = ui.input.split;
    if (!ui.hold_events) ui.input.split = rest;
    ui.input.now_ms = ui.clock_ms;
    ui.input.beginFrame(targets, events, before, scale_before, scale, held);
    if (ui.dev_focus) |id| {
        for (ui.input.regions.items) |reg| if (reg.id == id) {
            ui.input.focused = id;
            ui.dev_focus = null;
            break;
        };
        ui.dev_focus_frames += 1;
        if (ui.dev_focus_frames > 4) ui.dev_focus = null;
    }
    // Drags from other apps start and end as the platform says.
    ui.drags.over = false;
    ui.drags.chosen = null;
    ui.drags.ended = null;
    var released = false;
    for (events) |e| switch (e) {
        // The app's own drag back from outside stays the app's; one
        // another of its windows handed out is that window's (#795).
        .drag_enter => |d| if (ui.drags.active == null or !ui.drags.active.?.exported) {
            // Only a drag the platform says is ours (review of #795).
            if (ui.own_drag) |o| if (d.own and o.window != ui.building) {
                try ui.drags.startFrom(@backingInt(o.window), .{ .kind = o.kind, .data = o.data, .actions = o.actions });
                continue;
            };
            try ui.drags.startOutside(d);
        },
        .drag_leave => if (ui.drags.active) |a| if (a.outside or a.from != null) ui.drags.stop(),
        // Its source hears how a drag out ended; one dropped in the app
        // already ended.
        .drag_end => |outcome| if (ui.drags.active) |a| if (a.exported) {
            ui.drags.ended = .{ .source = a.source, .outcome = outcome };
            ui.drags.stop();
        },
        .pointer_button => |b| if (b.button == .left and !b.pressed) {
            released = true;
        },
        // The press ended elsewhere (a grab broke): no release follows.
        // One that came before it ends the drag (on a target) instead.
        // A drag out takes the pointer away: not that.
        .pointer_leave => if (ui.drags.active) |a| {
            if (!a.byDrop() and !released) ui.drags.stop();
        } else {
            ui.drags.armed = null;
        },
        else => {},
    };
    // Escape cancels a drag, and is spent on it; not once the drag was
    // let go (the targets see the drop).
    var escape_taken = false;
    if (ui.drags.active) |a| for (events) |e| {
        if (releases(e, a.byDrop()) != null) break;
        if (e == .key and e.key.pressed and e.key.sym == .escape) {
            if (a.exported) ui.drags.cancel_out = true;
            ui.drags.stop();
            escape_taken = true;
            break;
        }
    };
    // #795: the drag this window handed out ended here (or its window
    // went): the others no longer see it.
    if (ui.own_drag) |o| if ((o.window == ui.building and (ui.drags.active == null or !ui.drags.active.?.exported)) or !ui.windows.isOpen(o.window)) ui.dropOwnDrag();
    // Only a frame that will be built counts (state unused for a frame
    // is dropped).
    ui.store.beginFrame();
    // ponytail: shared caches count the main window's frames only (a run
    // another window alone shapes is shaped again after each of the
    // main's); count a turn of every window's if that shows.
    if (is_main) {
        ui.runs.beginFrame();
        ui.icon_paths.beginFrame();
    }
    // Rankings are each window's own: its frames sweep them.
    ui.ranks.beginFrame(@backingInt(ui.building));
    // What this frame reads replaces what the last one did (#834).
    ui.reads.clear();
    _ = ui.auditTheme();
    ui.frames_begun += 1;
    // #1138: an input method composing as the frame begins; its events
    // say when it starts and stops (a frame built again hears the same).
    const composing = ui.composing;
    if (!ui.hold_events) for (events) |e| switch (e) {
        .preedit => |pe| ui.composing = pe.len > 0,
        .text => ui.composing = false,
        else => {},
    };
    // #1143: the main window's frames counted (ponytail: each window's
    // own counts once an app needs them; their nodes share paths).
    if (ui.building == .main) ui.counts.beginFrame();
    const inspecting = ui.inspector.on and ui.building == .main;
    if (inspecting) ui.inspector.beginFrame();
    return .{
        .arena = arena,
        .serial = ui.frames_begun,
        .counts = if (ui.counts.on and ui.building == .main) &ui.counts else null,
        .profile = if (ui.profile.on) &ui.profile else null,
        .inspector = if (inspecting) &ui.inspector else null,
        .io = ui.running_io,
        .waker = if (ui.running_io != null) &ui.waker else null,
        .width = width,
        .height = height,
        .scale = scale * ui.zoomNow(),
        .zoom = ui.zoomNow(),
        .client = .{ .x = 0, .y = 0, .w = width, .h = height },
        .time_ms = ui.clock_ms,
        .wall = ui.wall,
        .zone_changed = ui.zone_news,
        .edit_caps = ui.edit_caps,
        .local_zone = if (ui.local_zone) |*l| &l.zone else &time.Zone.utc,
        .events = events,
        .composing = composing,
        .debug = if (ui.hold_events) null else ui.debug,
        .fired = debug_fired,
        .debug_fired = debug_fired.items.len > 0,
        .opened = opened,
        .chosen = chosen,
        .picked_colors = picked_colors,
        .launch_tokens = launch_tokens,
        .print_setups = print_setups,
        .printed = printed,
        .glyphs = &ui.glyphs,
        .notification_actions = actions,
        .activations = activations,
        .tray_events = tray_events,
        .global_shortcuts = global_shortcuts,
        .secrets = secret_answers,
        .desktop = if (ui.desktop) |*d| d else null,
        .fetched = fetched,
        .chunks = chunks,
        .server_events = server_events,
        .socket_events = socket_events,
        .downloaded = downloaded,
        .transfers = transfers,
        .downloading = downloading,
        .net = &ui.net,
        .session = ui.session,
        .signed_in = signed_in,
        .signing_in = signing_in,
        .sign_in = &ui.sign_in,
        .url_schemes = ui.url_schemes,
        .exits = heard.exits,
        .timers = heard.timers,
        .fds = heard.fds,
        .posts = heard.posts,
        .sources = &ui.sources,
        .pointer = ui.pointer,
        .pointer_before = before,
        .scale_before = scale_before,
        .theme = ui.frameTheme(),
        .theme_source = ui.baseTheme(),
        .theme_made = ui.frameTheme(),
        .styles = ui.styles,
        .styles_slot = &ui.styles,
        .style_missing = &ui.style_missing,
        .dev = .{ .warned = &ui.dev_warned, .count = &ui.dev_warnings, .recent = &ui.diagnostics },
        .high_contrast = ui.high_contrast orelse (ui.system.contrast == .high),
        .accent = if (ui.follow_system) ui.system.accent else null,
        .contrast_warned = &ui.contrast_warned,
        .system = &ui.system,
        .reduced_motion = ui.reduced_motion,
        .focus_visible_always = ui.focus_visible == .always,
        .direction = ui.direction orelse if (ui.locale) |l| l.direction() else .ltr,
        .store = &ui.store,
        .input = &ui.input,
        .drags = &ui.drags,
        .escape_taken = escape_taken,
        .runs = &ui.runs,
        .icon_paths = &ui.icon_paths,
        .ranks = &ui.ranks,
        .reads = &ui.reads,
        .assets = &ui.assets,
        .targets = targets,
        .faces = ui.faces,
        .window_id = ui.building,
        .focused_window = ui.windows.focused,
        .windows = &ui.windows,
    };
}

/// Follows the pointer through one event: where it is (pixels), or null
/// when it isn't over the window. `scale` is the scale of `pointer`
/// (0 = unknown); a resize to another scale rescales the position.
pub fn trackPointer(pointer: *?Event.Point, scale: *f32, e: Event) void {
    switch (e) {
        .pointer_enter, .pointer_motion => |p| pointer.* = p,
        .pointer_button => |b| pointer.* = .{ .x = b.x, .y = b.y },
        .pointer_leave, .drag_leave => pointer.* = null,
        .drag_motion, .drop => |p| pointer.* = p,
        .drag_enter => |d| pointer.* = .{ .x = d.x, .y = d.y },
        .resize => |r| {
            if (pointer.*) |*p| if (scale.* != 0 and r.scale != scale.*) {
                p.x *= r.scale / scale.*;
                p.y *= r.scale / scale.*;
            };
            scale.* = r.scale;
        },
        else => {},
    }
}

const testing = std.testing;
/// Test-only: how many times `run` waited on the window.
var test_waits: usize = 0;

test "#530: each frame begun has a serial of its own, one past the last's: what a form tells frames apart by" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const a = try ui.begin(100, 100, 1);
    const b = try ui.begin(100, 100, 1);
    try testing.expect(a.serial != 0);
    try testing.expectEqual(a.serial + 1, b.serial);
}

test "#649: a ranking is kept per window: the same widget in two windows doesn't rank again each frame" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const Labels = struct {
        labels: []const []const u8,
        pub fn label(c: @This(), k: usize) ?[]const u8 {
            return c.labels[k];
        }
    };
    const ctx: Labels = .{ .labels = &.{ "open", "save", "close" } };
    const other: WindowId = @fromBackingInt(@intCast(1));
    // Turns of `run`: each window's frame; then two of the main window's
    // alone (the other one minimized: its ranking kept), then the other's.
    for (0..5) |round| for ([_]WindowId{ .main, other }, [_][]const u8{ "o", "s" }) |w, q| {
        if ((round == 2 or round == 3) and w == other) continue;
        if (round == 4 and w == .main) continue;
        ui.building = w;
        var f = try ui.begin(100, 100, 1);
        // The same call site, so the same id, in both windows.
        _ = try f.rank(f.id(@src(), 0), q, ctx.labels.len, ctx);
    };
    ui.building = .main;
    try testing.expectEqual(2, ui.ranks.misses);
}

test "the pointer is rescaled when the scale changes" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.addEvent(.{ .resize = .{ .width = 100, .height = 100, .scale = 1 } });
    ui.addEvent(.{ .pointer_enter = .{ .x = 10, .y = 20 } });
    _ = try ui.begin(100, 100, 1);
    ui.addEvent(.{ .resize = .{ .width = 200, .height = 200, .scale = 2 } });
    const f = try ui.begin(200, 200, 2);
    try testing.expectEqual(Event.Point{ .x = 10, .y = 20 }, f.pointer_before.?);
    try testing.expectEqual(Event.Point{ .x = 20, .y = 40 }, f.pointer.?);
}

test "the first frame's scale counts when no resize said it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.addEvent(.{ .pointer_enter = .{ .x = 10, .y = 20 } });
    _ = try ui.begin(100, 100, 1);
    ui.addEvent(.{ .resize = .{ .width = 200, .height = 200, .scale = 2 } });
    const f = try ui.begin(200, 200, 2);
    try testing.expectEqual(1, f.scale_before);
    try testing.expectEqual(Event.Point{ .x = 20, .y = 40 }, f.pointer.?);
}

test "a click moves the pointer" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 5, .y = 6 } });
    try testing.expectEqual(Event.Point{ .x = 5, .y = 6 }, (try ui.begin(10, 10, 1)).pointer.?);
}

test "the pointer position carries over frames until it leaves" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try testing.expectEqual(null, (try ui.begin(10, 10, 1)).pointer);
    ui.addEvent(.{ .pointer_enter = .{ .x = 1, .y = 2 } });
    ui.addEvent(.{ .pointer_motion = .{ .x = 3, .y = 4 } });
    try testing.expectEqual(Event.Point{ .x = 3, .y = 4 }, (try ui.begin(10, 10, 1)).pointer.?);
    try testing.expectEqual(Event.Point{ .x = 3, .y = 4 }, (try ui.begin(10, 10, 1)).pointer.?);
    ui.addEvent(.pointer_leave);
    try testing.expectEqual(null, (try ui.begin(10, 10, 1)).pointer);
}

test "pending events merge motion and stay bounded" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.addEvent(.{ .pointer_motion = .{ .x = 1, .y = 1 } });
    ui.addEvent(.{ .pointer_motion = .{ .x = 3, .y = 4 } });
    for (0..1000) |_| ui.addEvent(.close);
    const f = try ui.begin(10, 10, 1);
    try testing.expectEqual(@import("../platform/event.zig").Queue.capacity, f.events.len);
    try testing.expectEqual(Event.close, f.events[0]);
}

test "events reach the next frame, once" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.addEvent(.close);
    ui.addEvent(.{ .pointer_motion = .{ .x = 1, .y = 2 } });
    ui.addEvent(.{ .pointer_motion = .{ .x = 3, .y = 4 } });
    const f = try ui.begin(10, 10, 1);
    try testing.expectEqual(2, f.events.len);
    try testing.expectEqual(Event.close, f.events[0]);
    try testing.expectEqual(Event.Point{ .x = 3, .y = 4 }, f.events[1].pointer_motion);
    try testing.expectEqual(0, (try ui.begin(10, 10, 1)).events.len);
}

test "steady-state frames allocate nothing" {
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var ui = Ui.init(counting.allocator());
    defer ui.deinit();
    var after_warmup: usize = 0;
    for (0..50) |i| {
        var f = try ui.begin(800, 600, 1);
        for (0..1000) |_| try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = .{ .r = 0, .g = 0, .b = 0 } } });
        _ = try f.arena.alloc(u8, 3000); // widget scratch
        for (0..100) |k| { // interactive widgets with state
            const w = f.id(@src(), k);
            _ = try f.interact(w, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ .click = true });
            _ = try f.state(u32, w);
        }
        if (i == 2) after_warmup = counting.allocations;
    }
    try testing.expectEqual(after_warmup, counting.allocations);
}

test "a frame carries its size and starts empty" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(800, 600, 1.5);
    try f.draw(.pop_clip);
    f = try ui.begin(800, 600, 1.5);
    try testing.expectEqual(0, f.list.commands.items.len);
    try testing.expectEqual(1.5, f.scale);
    try testing.expectEqual(800, f.width);
}

test "render draws a built frame into a bitmap" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(4, 2, 1);
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 2 }, .color = Color.hex(0x000000) } });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 1, .y = 0, .w = 2, .h = 1 }, .color = Color.hex(0xffffff) } });
    var px: [8]u32 = @splat(0x12345678);
    var b: Bitmap = .{ .pixels = &px, .width = 4, .height = 2, .stride = 4 };
    try ui.render(&f, &b);
    try testing.expectEqualSlices(u32, &.{ 0xff000000, 0xffffffff, 0xffffffff, 0xff000000, 0xff000000, 0xff000000, 0xff000000, 0xff000000 }, &px);
}

fn widgetId(f: *const Frame, key: u64) Id {
    return f.id(@src(), key);
}

test "renders split across threads only when asked, in tests; on threads, the same pixels" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try testing.expectEqual(1, ui.render_threads.count); // tests draw on one thread
    var f = try ui.begin(320, 200, 1);
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 320, .h = 200 }, .color = Color.hex(0x1e1e2e) } });
    for (0..40) |i| {
        const k: f32 = @floatFromInt(i);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = k * 7.3, .y = k * 4.1, .w = 60.5, .h = 33.25 }, .color = Color.hexa(0x3584e4a0), .radius = .all(9) } });
    }
    const one = try testing.allocator.alloc(u32, 320 * 200);
    defer testing.allocator.free(one);
    const many = try testing.allocator.alloc(u32, 320 * 200);
    defer testing.allocator.free(many);
    var a: Bitmap = .{ .pixels = one, .width = 320, .height = 200, .stride = 320 };
    var b: Bitmap = .{ .pixels = many, .width = 320, .height = 200, .stride = 320 };
    try ui.render(&f, &a);
    try testing.expectEqual(1, ui.render_threads.bands);
    ui.render_threads.count = 4;
    ui.render_threads.io = testing.io;
    try ui.render(&f, &b);
    try testing.expectEqual(7, ui.render_threads.bands); // as many as 64K pixels take
    try testing.expectEqualSlices(u32, one, many);
}

test "run keeps a shrunk image averaged while frames draw it, and drops it after the first that doesn't" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 32, 32, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        frames: u32 = 0,
        photo: [64 * 64]u32 = @splat(0xff3584e4),
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = Color.hex(0x000000) } });
            // Seen, averaged into the cache, found there (moved a pixel a
            // frame, so each is drawn); then gone.
            if (app.frames <= 3) {
                const at: f32 = @floatFromInt(app.frames);
                try f.draw(.{ .image = .{ .bounds = .{ .x = at, .y = 2, .w = 8, .h = 8 }, .pixel_width = 64, .pixel_height = 64, .pixels = &app.photo } });
            }
            if (app.frames < 5) f.redraw = true;
        }
    };
    var app: App = .{};
    w.advance(1000); // time for the frames
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(app.frames >= 5);
    try testing.expectEqual(1, ui.images.hits);
    try testing.expectEqual(0, ui.images.count());
    try testing.expectEqual(0, ui.images.bytes);
}

test "widget ids are stable across frames and differ by scope" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(10, 10, 1);
    const outer = widgetId(&f, 0);
    try f.pushId(outer);
    const inner = widgetId(&f, 0); // same call and key, inside `outer`
    f.popId();
    try testing.expect(inner != outer);
    try testing.expectEqual(outer, widgetId(&f, 0));
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(outer, widgetId(&f, 0));
}

test "widget state lasts while the widget is built each frame" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(10, 10, 1);
    (try f.state(u32, widgetId(&f, 1))).* = 5;
    (try f.state(u32, widgetId(&f, 2))).* = 5;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(5, (try f.state(u32, widgetId(&f, 1))).*);
    // Widget 2 wasn't built last frame: its state is gone.
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(0, (try f.state(u32, widgetId(&f, 2))).*);
}

test "interact routes events to the widget's region from the last frame" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const rect: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    var f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), rect, .{ .click = true, .scroll = true });
    ui.addEvent(.{ .pointer_enter = .{ .x = 15, .y = 15 } });
    ui.addEvent(.{ .scroll = .{ .x = 0, .y = 15, .steps_y = 1, .source = .wheel } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 15, .y = 15 } });
    f = try ui.begin(100, 100, 1);
    const i = try f.interact(widgetId(&f, 0), rect, .{ .click = true, .scroll = true });
    try testing.expect(i.hovered and i.pressed and i.active);
    // The press goes to the widget pressed, so the app can take it in
    // order with the other events.
    try testing.expectEqualSlices(Id, &.{ .none, widgetId(&f, 0), widgetId(&f, 0) }, f.targets);
}

test "focusAfter: keys after a shortcut go where it moved the focus; those before stay" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const rect: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    var f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), rect, .{ .focus = true });
    f.focus(widgetId(&f, 0));
    try f.end();
    ui.addEvent(.{ .text = .init("a") });
    ui.addEvent(.{ .key = .{ .sym = .f, .code = 0, .pressed = true } });
    ui.addEvent(.{ .pointer_enter = .{ .x = 15, .y = 15 } });
    ui.addEvent(.{ .text = .init("b") });
    f = try ui.begin(100, 100, 1);
    const a = widgetId(&f, 0);
    const b = widgetId(&f, 1);
    try testing.expectEqualSlices(Id, &.{ a, a, .none, a }, f.targets);
    f.focusAfter(b, 1); // the key at 1 moved it
    try testing.expectEqualSlices(Id, &.{ a, a, .none, b }, f.targets);
    _ = try f.interact(a, rect, .{ .focus = true });
}

test "#650: focusAfter retargets from the shortcut's own target, and keeps a later Tab's move" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const ra: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    const rb: DrawList.Rect = .{ .x = 40, .y = 10, .w = 20, .h = 20 };
    var f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), ra, .{ .focus = true });
    _ = try f.interact(widgetId(&f, 1), rb, .{ .focus = true });
    f.focus(widgetId(&f, 0));
    try f.end();
    ui.addEvent(.{ .key = .{ .sym = .f, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    ui.addEvent(.{ .text = .init("c") });
    ui.addEvent(.{ .key = .{ .sym = .tab, .code = 0, .pressed = true } });
    ui.addEvent(.{ .text = .init("x") });
    f = try ui.begin(100, 100, 1);
    const a = widgetId(&f, 0);
    const b = widgetId(&f, 1);
    const field = widgetId(&f, 2);
    try testing.expectEqualSlices(Id, &.{ a, a, a, b }, f.targets);
    try testing.expectEqual(b, f.input.?.focused);
    f.focusAfter(field, 0);
    // "c" was typed for the shortcut's widget: the field's now. The Tab
    // moved the focus on: it stays where the Tab put it.
    try testing.expectEqualSlices(Id, &.{ a, field, a, b }, f.targets);
    try testing.expectEqual(b, f.input.?.focused);
    _ = try f.interact(a, ra, .{ .focus = true });
    _ = try f.interact(b, rb, .{ .focus = true });
}

test "review of #650: focusAfter leaves the focus where a later click put it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const ra: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    const rb: DrawList.Rect = .{ .x = 40, .y = 10, .w = 20, .h = 20 };
    var f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), ra, .{ .focus = true });
    _ = try f.interact(widgetId(&f, 1), rb, .{ .focus = true });
    f.focus(widgetId(&f, 0));
    try f.end();
    ui.addEvent(.{ .key = .{ .sym = .f, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 20 } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 20 } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 50, .y = 20 } });
    f = try ui.begin(100, 100, 1);
    const b = widgetId(&f, 1);
    try testing.expectEqual(b, f.input.?.focused);
    f.focusAfter(widgetId(&f, 2), 0);
    try testing.expectEqual(b, f.input.?.focused);
    _ = try f.interact(widgetId(&f, 0), ra, .{ .focus = true });
    _ = try f.interact(b, rb, .{ .focus = true });
}

test "review of #658: a click on the focused widget after the shortcut keeps the focus and the text after it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const ra: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    var f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), ra, .{ .click = true, .focus = true });
    f.focus(widgetId(&f, 0));
    try f.end();
    ui.addEvent(.{ .key = .{ .sym = .f, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 20, .y = 20 } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 20, .y = 20 } });
    ui.addEvent(.{ .text = .init("x") });
    f = try ui.begin(100, 100, 1);
    const a = widgetId(&f, 0);
    const field = widgetId(&f, 2);
    f.focusAfter(field, 0);
    try testing.expectEqual(a, f.input.?.focused);
    try testing.expectEqual(a, f.targets[4]);
    _ = try f.interact(a, ra, .{ .click = true, .focus = true });
}

test "review of #658: focus a handler gave before focusAfter doesn't stop it: the field gets the focus and the text" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const ra: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    var f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), ra, .{ .focus = true });
    f.focus(widgetId(&f, 0));
    try f.end();
    ui.addEvent(.{ .key = .{ .sym = .f, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    ui.addEvent(.{ .text = .init("c") });
    f = try ui.begin(100, 100, 1);
    const field = widgetId(&f, 2);
    f.focus(widgetId(&f, 1)); // an earlier handler's
    f.focusAfter(field, 0);
    try testing.expectEqual(field, f.input.?.focused);
    try testing.expectEqual(field, f.targets[1]);
    _ = try f.interact(widgetId(&f, 0), ra, .{ .focus = true });
}

test "every frame run builds is ended: its layers are in its list" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    const App = struct {
        fn build(_: void, f: *Frame) !void {
            try f.pushLayer(.popup);
            try colorRect(f, 9);
            try f.popLayer();
        }
    };
    const f = try ui.buildFrame(&w, true, 8, 4, 1, {}, App.build);
    try testing.expectEqual(1, f.list.commands.items.len);
    try testing.expect(f.focused);
}

fn colorRect(f: *Frame, c: u8) !void {
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = .{ .r = c, .g = 0, .b = 0 } } });
}

test "layers draw over the base, whenever they're built: by z, then in the order pushed" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(100, 100, 1);
    try colorRect(&f, 1);
    try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 5, .h = 5 } });
    try f.pushLayer(.tooltip);
    try colorRect(&f, 5);
    try f.popLayer();
    try f.pushLayer(.popup);
    try colorRect(&f, 3);
    try f.pushLayer(.popup); // a submenu: pushed later, drawn over its menu
    try colorRect(&f, 4);
    try f.popLayer();
    try f.popLayer();
    try f.draw(.pop_clip);
    try colorRect(&f, 2);
    try f.end();
    var order: [8]u8 = undefined;
    var n: usize = 0;
    for (f.list.commands.items) |c| {
        order[n] = switch (c) {
            .rect => |r| '0' + r.color.r,
            .push_clip => '(',
            .pop_clip => ')',
            else => '?',
        };
        n += 1;
    }
    // Layers start unclipped: the base's clip ends before them.
    try testing.expectEqualStrings("1()2345", order[0..n]);
}

test "#392: a popup's layer on a surface of its own: out of the window's list, its input still the window's; a popup in it opens from it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const rect: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    for (0..2) |frame| {
        if (frame == 1) {
            ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 15, .y = 15 } });
            ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 15, .y = 15 } });
        }
        var f = try ui.begin(100, 100, 1);
        f.popup_native = true;
        f.popup_places = &.{.{ .key = 7, .box = rect }};
        try colorRect(&f, 1);
        const ask: platform_frame.Popup = .{ .key = 7, .anchor = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .width = 20, .height = 20, .grab = true };
        try testing.expect(try f.pushPopup(.popup, ask));
        try colorRect(&f, 2);
        const top = try f.interact(widgetId(&f, 1), rect, .{ .click = true });
        var sub = ask;
        sub.key = 8;
        try testing.expect(try f.pushPopup(.popup, sub));
        try colorRect(&f, 3);
        try f.popLayer();
        try f.popLayer();
        try f.pushLayer(.tooltip); // a layer of the window's own
        try colorRect(&f, 4);
        try f.popLayer();
        const base = try f.interact(widgetId(&f, 2), rect, .{ .click = true });
        try f.end();
        try testing.expectEqual(2, f.list.commands.items.len); // the base and the tooltip
        try testing.expectEqual(2, f.native_layers.items.len);
        try testing.expectEqual(7, f.native_layers.items[0].key);
        try testing.expectEqual(2, f.native_layers.items[0].list.commands.items[0].rect.color.r);
        try testing.expectEqual(8, f.native_layers.items[1].key);
        try testing.expectEqual(2, f.popup_asks.items.len);
        try testing.expectEqual(0, f.popup_asks.items[0].parent);
        try testing.expectEqual(7, f.popup_asks.items[1].parent); // opened from the menu
        try testing.expectEqual(rect, f.popupPlace(7).?.box.?);
        try testing.expectEqual(null, f.popupPlace(8));
        if (frame == 1) try testing.expect(top.clicked and !base.clicked);
    }
    // Without them (the headless window, frames built by hand), a popup is
    // a layer like any.
    var f = try ui.begin(100, 100, 1);
    try testing.expect(!try f.pushPopup(.popup, .{ .key = 7, .anchor = rect, .width = 1, .height = 1 }));
    try colorRect(&f, 2);
    try f.popLayer();
    try f.end();
    try testing.expectEqual(1, f.list.commands.items.len);
    try testing.expectEqual(0, f.popup_asks.items.len);
}

test "#921: two grabbing popups built one after the other: the second opens from the first, the end of the grab chain; a tooltip beside them from the window" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(100, 100, 1);
    f.popup_native = true;
    const ask: platform_frame.Popup = .{ .key = 7, .anchor = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .width = 20, .height = 20, .grab = true };
    try testing.expect(try f.pushPopup(.popup, ask));
    try f.popLayer();
    var second = ask;
    second.key = 8;
    try testing.expect(try f.pushPopup(.popup, second));
    try f.popLayer();
    var tip = ask;
    tip.key = 9;
    tip.grab = false;
    try testing.expect(try f.pushPopup(.tooltip, tip));
    try f.popLayer();
    try f.end();
    try testing.expectEqual(3, f.popup_asks.items.len);
    try testing.expectEqual(0, f.popup_asks.items[0].parent);
    try testing.expectEqual(7, f.popup_asks.items[1].parent);
    try testing.expectEqual(0, f.popup_asks.items[2].parent);
}

test "a layer's regions take input before the base's beneath them" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const rect: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    for (0..2) |frame| {
        if (frame == 1) {
            ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 15, .y = 15 } });
            ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 15, .y = 15 } });
        }
        var f = try ui.begin(100, 100, 1);
        try f.pushLayer(.popup);
        const top = try f.interact(widgetId(&f, 1), rect, .{ .click = true });
        try f.popLayer();
        const base = try f.interact(widgetId(&f, 2), rect, .{ .click = true }); // built after, drawn under
        try f.end();
        if (frame == 1) try testing.expect(top.clicked and !base.clicked);
    }
}

test "touchpad gestures, pens and touches are input a frame acts on: it's built again before it's shown" {
    try testing.expect(actsOn(&.{.{ .gesture = .{ .kind = .pinch, .phase = .update, .scale = 1.5 } }}));
    try testing.expect(actsOn(&.{.{ .pen = .{ .tool = .pen, .phase = .motion, .pressure = 0.5 } }}));
    try testing.expect(actsOn(&.{.{ .touch = .{ .id = 1, .phase = .down } }}));
    try testing.expect(!actsOn(&.{.{ .pointer_motion = .{ .x = 1, .y = 1 } }}));
}

test "a frame that took input is built again before it is shown: what the input changed is drawn, even above it" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        white: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            // Drawn from the state before the press below changes it.
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = if (app.white) Color.hex(0xffffff) else Color.hex(0x000000) } });
            for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed) {
                app.white = true;
            };
        }
    };
    var app: App = .{};
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, w.presented);
    try testing.expectEqual(0xffffffff, w.bitmap().pixels[0]);
}

test "review of #548: each run renders through its own Io, unless the app set one" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        ui: *Ui,
        seen: ?*anyopaque = null,
        fn build(app: *@This(), _: *Frame) !void {
            app.seen = app.ui.render_threads.io.?.userdata;
        }
    };
    var app: App = .{ .ui = &ui };
    {
        // An earlier run's Io, gone before the next run.
        var first: std.Io.Threaded = .init_single_threaded;
        defer first.deinit();
        w.advance(100);
        try ui.run(first.io(), &w, &app, App.build);
        try testing.expectEqual(first.io().userdata, app.seen);
    }
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(std.testing.io.userdata, app.seen);
    // One the app set stays.
    var own: std.Io.Threaded = .init_single_threaded;
    defer own.deinit();
    ui.render_threads.io = own.io();
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(own.io().userdata, app.seen);
    try testing.expectEqual(own.io().userdata, ui.render_threads.io.?.userdata);
}

test "review of #615: requests and sign-ins run on the run's Io, let go when it returns, unless the app set one" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        ui: *Ui,
        net: ?*anyopaque = null,
        sign_in: ?*anyopaque = null,
        fn build(app: *@This(), _: *Frame) !void {
            app.net = app.ui.net.io.?.userdata;
            app.sign_in = app.ui.sign_in.io.?.userdata;
        }
    };
    var app: App = .{ .ui = &ui };
    {
        // An earlier run's Io, gone before the next run.
        var first: std.Io.Threaded = .init_single_threaded;
        defer first.deinit();
        w.advance(100);
        try ui.run(first.io(), &w, &app, App.build);
        try testing.expectEqual(first.io().userdata, app.net);
        try testing.expectEqual(first.io().userdata, app.sign_in);
        try testing.expect(ui.net.io == null);
        try testing.expect(ui.sign_in.io == null);
    }
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(std.testing.io.userdata, app.net);
    // One the app set stays.
    ui.net.io = std.testing.io;
    ui.sign_in.io = std.testing.io;
    var other: std.Io.Threaded = .init_single_threaded;
    defer other.deinit();
    w.advance(100);
    try ui.run(other.io(), &w, &app, App.build);
    try testing.expectEqual(std.testing.io.userdata, app.net);
    try testing.expectEqual(std.testing.io.userdata, ui.net.io.?.userdata);
    try testing.expectEqual(std.testing.io.userdata, ui.sign_in.io.?.userdata);
}

test "run drives a headless window: injected clicks change what's drawn, then it closes" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        clicks: u32 = 0,
        frames: u32 = 0,
        closed: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.events) |e| switch (e) {
                .pointer_button => |b| if (b.pressed) {
                    app.clicks += 1;
                },
                .close => app.closed = true,
                else => {},
            };
            f.cursor = .pointer;
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = Color.hex(0x000000) } });
            // One white column per click so far.
            const n: f32 = @floatFromInt(app.clicks);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = n, .h = f.height }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{};
    const click: Event.Button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 };
    w.inject(.{ .pointer_button = click });
    w.inject(.{ .pointer_button = click });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(app.closed);
    try testing.expectEqual(2, app.clicks);
    try testing.expectEqual(3, app.frames); // the events' frame, again without them (what they changed), then the closing one
    try testing.expectEqual(1, w.presented); // the closing frame isn't shown
    // Its timing is kept: one frame shown, its parts measured.
    try testing.expectEqual(1, ui.frames_shown);
    const t = ui.last_frame;
    try testing.expect(t.build_ns > 0 and t.render_ns > 0);
    try testing.expectEqual(t.build_ns + t.render_ns + t.present_ns, t.total());
    try testing.expectEqual(.pointer, w.cursor);
    const b = w.bitmap();
    try testing.expectEqual(0xffffffff, b.get(1, 3));
    try testing.expectEqual(0xff000000, b.get(2, 0));
}

test "touch: a tap clicks, a drag scrolls what's under it, and a fling carries it on after the finger lifts" {
    const Headless = @import("../platform/headless/Window.zig");
    const Scroll = @import("scroll.zig").Scroll;
    var w: Headless = try .open(testing.allocator, 100, 100, 1);
    defer w.close();
    w.advance(3000);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        w: *Headless,
        s: Scroll = .{},
        presses: u32 = 0,
        raw: u32 = 0,
        frames: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            // The touches come once a frame laid out what they land on.
            if (app.frames == 1) {
                const win = app.w;
                // A tap.
                win.inject(.{ .touch = .{ .id = 0, .phase = .down, .x = 50, .y = 50, .time = 10 } });
                win.inject(.{ .touch = .{ .id = 0, .phase = .up, .x = 50, .y = 50, .time = 60 } });
                // A drag up 50 px in 50 ms, lifted moving.
                win.inject(.{ .touch = .{ .id = 1, .phase = .down, .x = 50, .y = 80, .time = 100 } });
                for (1..6) |k| win.inject(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 80 - 10 * @as(f32, @floatFromInt(k)), .time = 100 + 10 * @as(u32, @intCast(k)) } });
                win.inject(.{ .touch = .{ .id = 1, .phase = .up, .x = 50, .y = 30, .time = 150 } });
            }
            for (f.events) |e| switch (e) {
                .pointer_button => |b| if (b.pressed) {
                    app.presses += 1;
                },
                .touch => app.raw += 1,
                else => {},
            };
            const view: DrawList.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
            try app.s.update(f, @fromBackingInt(1), .{ .hit = view, .view = view, .content_w = 100, .content_h = 100_000, .step = 40 });
        }
    };
    var app: App = .{ .w = &w };
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, app.presses);
    try testing.expectEqual(0, app.raw); // widgets hear a pointer, not fingers
    // 50 px dragged, then about 1 px/ms × 325 ms flung.
    try testing.expect(app.s.y > 300 and app.s.y < 400);
    try testing.expect(app.frames > 20); // a frame a step of the fling
    try testing.expect(!ui.touches.flinging());
}

test "touches read in the scale the events before them said: a queued resize counts at once" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.scale = 1;
    ui.addEvent(.{ .resize = .{ .width = 100, .height = 100, .scale = 2 } });
    // 12 px at scale 2 is 6 logical px: a tap, not a drag.
    ui.addEvent(.{ .touch = .{ .id = 0, .phase = .down, .x = 10, .y = 10 } });
    ui.addEvent(.{ .touch = .{ .id = 0, .phase = .motion, .x = 22, .y = 10 } });
    ui.addEvent(.{ .touch = .{ .id = 0, .phase = .up, .x = 22, .y = 10 } });
    var clicks: u32 = 0;
    var scrolls: u32 = 0;
    while (ui.pending.pop()) |e| switch (e) {
        .pointer_button => clicks += 1,
        .scroll => scrolls += 1,
        else => {},
    };
    try testing.expectEqual(2, clicks); // press and release
    try testing.expectEqual(0, scrolls);
}

test "a finger held while the scale changes keeps its place: no scroll from the change" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.scale = 1;
    ui.addEvent(.{ .touch = .{ .id = 0, .phase = .down, .x = 10, .y = 10 } });
    ui.addEvent(.{ .resize = .{ .width = 100, .height = 100, .scale = 2 } });
    // The same spot, now in pixels twice as small.
    ui.addEvent(.{ .touch = .{ .id = 0, .phase = .motion, .x = 20, .y = 20 } });
    while (ui.pending.pop()) |e| try testing.expect(e != .scroll);
}

test "#460: a pen's steps reach the frame, each followed by the pointer event it means" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const pen: Event.Pen = .{ .tool = .pen, .phase = .enter, .x = 2, .y = 3, .pressure = 0.5 };
    for ([_]Event.Pen.Phase{ .enter, .down, .up, .leave }) |phase| {
        var p = pen;
        p.phase = phase;
        ui.addEvent(.{ .pen = p });
    }
    const f = try ui.begin(10, 10, 1);
    try testing.expectEqual(8, f.events.len);
    try testing.expectEqual(Event.Pen.Phase.enter, f.events[0].pen.phase);
    try testing.expectEqual(Event{ .pointer_enter = .{ .x = 2, .y = 3 } }, f.events[1]);
    try testing.expectEqual(@as(f32, 0.5), f.events[2].pen.pressure);
    try testing.expect(f.events[3].pointer_button.pressed);
    try testing.expectEqual(Event.pointer_leave, f.events[7]);
}

test "touch: under reduced motion a drag stops where the finger lifts" {
    const Headless = @import("../platform/headless/Window.zig");
    const Scroll = @import("scroll.zig").Scroll;
    var w: Headless = try .open(testing.allocator, 100, 100, 1);
    defer w.close();
    w.advance(3000);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.reduced_motion = true;
    const App = struct {
        w: *Headless,
        s: Scroll = .{},
        frames: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            if (app.frames == 1) {
                app.w.inject(.{ .touch = .{ .id = 1, .phase = .down, .x = 50, .y = 80, .time = 100 } });
                app.w.inject(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 30, .time = 150 } });
                app.w.inject(.{ .touch = .{ .id = 1, .phase = .up, .x = 50, .y = 30, .time = 150 } });
            }
            const view: DrawList.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
            try app.s.update(f, @fromBackingInt(1), .{ .hit = view, .view = view, .content_w = 100, .content_h = 100_000, .step = 40 });
        }
    };
    var app: App = .{ .w = &w };
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(50, app.s.y);
}

test "a drag from another app: the window is told what would be taken; the drop's data reaches the target" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        got: [32]u8 = undefined,
        got_len: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.dropTarget(.{ .x = 0, .y = 0, .w = 4, .h = 4 }, &.{"text/uri-list"})) |d| if (d.dropped) {
                @memcpy(app.got[0..d.payload.data.len], d.payload.data);
                app.got_len = d.payload.data.len;
            };
        }
    };
    var app: App = .{};
    ui.addEvent(.{ .drag_enter = .{ .x = 6, .y = 1, .uris = true } }); // beside the target
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqual(null, w.acceptedDrag());
    ui.addEvent(.{ .drag_motion = .{ .x = 1, .y = 1 } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqualStrings("text/uri-list", w.acceptedDrag().?);
    try w.dropFrom("file:///a\r\n", 1, 1);
    while (w.nextEvent()) |e| ui.addEvent(e); // its resize, then the drop
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqualStrings("file:///a\r\n", app.got[0..app.got_len]);
}

/// An app with a drag source on the left half of an 8×4 window and a
/// target of its kind on the right; what each saw last frame.
const DragOutApp = struct {
    kind: []const u8 = "text/uri-list",
    data: []const u8 = "file:///a\r\n",
    dragging: bool = false,
    ended: ?drag.Outcome = null,
    dropped: bool = false,

    const Headless = @import("../platform/headless/Window.zig");

    fn build(app: *DragOutApp, f: *Frame) !void {
        const id = f.id(@src(), 0);
        const i = try f.interact(id, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .{ .click = true });
        app.dragging = try f.dragSource(id, i, .{ .kind = app.kind, .data = app.data, .actions = .{ .copy = true, .move = true } });
        app.ended = f.dragEnded(id);
        if (f.dropTarget(.{ .x = 4, .y = 0, .w = 4, .h = 4 }, &.{app.kind})) |d| if (d.dropped) {
            app.dropped = true;
        };
    }

    /// Builds a frame with the window's events and those given.
    fn frame(app: *DragOutApp, ui: *Ui, w: *Headless, events: []const Event) !void {
        while (w.nextEvent()) |e| ui.addEvent(e);
        for (events) |e| ui.addEvent(e);
        _ = try ui.buildFrame(w, true, 8, 4, 1, app, build);
    }

    /// Presses the source and drags it out past the left edge.
    fn dragOut(app: *DragOutApp, ui: *Ui, w: *Headless) !void {
        try app.frame(ui, w, &.{});
        try app.frame(ui, w, &.{.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 } }});
        try app.frame(ui, w, &.{.{ .pointer_motion = .{ .x = -3, .y = 1 } }});
    }
};

test "a drag of files leaving the window goes to other apps; its source hears they moved it, in a later frame, once" {
    var w: DragOutApp.Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: DragOutApp = .{};
    try app.dragOut(&ui, &w);
    try testing.expect(app.dragging);
    const out = w.outgoing orelse return error.TestExpectedOutgoing;
    try testing.expectEqualStrings("file:///a\r\n", out.items.find("text/uri-list").?);
    try testing.expect(out.actions.copy and out.actions.move and !out.actions.ask);
    try app.frame(&ui, &w, &.{.pointer_leave}); // the compositor takes the pointer
    try testing.expect(app.dragging);
    try testing.expectEqual(null, app.ended);
    w.finishDrag(.move);
    try app.frame(&ui, &w, &.{});
    try testing.expectEqual(.move, app.ended.?);
    try testing.expect(!app.dragging);
    try app.frame(&ui, &w, &.{});
    try testing.expectEqual(null, app.ended);
}

test "a drag out refused is cancelled; an app's own kind, or one let go as it leaves, never goes out" {
    var w: DragOutApp.Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: DragOutApp = .{};
    try app.dragOut(&ui, &w);
    try app.frame(&ui, &w, &.{.pointer_leave}); // the compositor takes the pointer
    w.finishDrag(.cancelled);
    try app.frame(&ui, &w, &.{.{ .pointer_enter = .{ .x = 1, .y = 1 } }});
    try testing.expectEqual(.cancelled, app.ended.?);

    app.kind = "zui/thing";
    try app.dragOut(&ui, &w);
    try testing.expect(app.dragging);
    try testing.expectEqual(null, w.outgoing);
    try app.frame(&ui, &w, &.{.{ .pointer_motion = .{ .x = -5, .y = 2 } }});
    try testing.expectEqual(null, w.outgoing);
    try app.frame(&ui, &w, &.{.{ .pointer_button = .{ .button = .left, .pressed = false, .x = -5, .y = 2 } }});
    try app.frame(&ui, &w, &.{});
    try testing.expect(!app.dragging);

    app.kind = "text/plain";
    try app.frame(&ui, &w, &.{.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 } }});
    try app.frame(&ui, &w, &.{
        .{ .pointer_motion = .{ .x = -3, .y = 1 } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = -3, .y = 1 } },
    });
    try testing.expectEqual(null, w.outgoing);
    try app.frame(&ui, &w, &.{});
    try testing.expect(!app.dragging);
}

test "a drag out brought back over the window is the app's own: its target takes it, and a later end isn't the source's" {
    var w: DragOutApp.Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: DragOutApp = .{ .kind = "text/plain", .data = "words" };
    try app.dragOut(&ui, &w);
    try app.frame(&ui, &w, &.{.pointer_leave});
    try app.frame(&ui, &w, &.{.{ .drag_enter = .{ .x = 5, .y = 1, .text = true } }});
    try testing.expect(app.dragging);
    try testing.expectEqualStrings("text/plain", w.acceptedDrag().?);
    try testing.expectEqualStrings("words", ui.drags.payload().?.data);
    try app.frame(&ui, &w, &.{.{ .drop = .{ .x = 5, .y = 1 } }});
    try testing.expect(app.dropped);
    w.finishDrag(.copy); // the platform's own end of the drop
    try app.frame(&ui, &w, &.{});
    try testing.expect(!app.dragging);
    try testing.expectEqual(null, app.ended);
}

test "review of #548: a drag out brought back dropped, its platform end in the same batch: the target takes it, the source hears no end" {
    var w: DragOutApp.Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: DragOutApp = .{ .kind = "text/plain", .data = "words" };
    try app.dragOut(&ui, &w);
    try app.frame(&ui, &w, &.{.pointer_leave});
    try app.frame(&ui, &w, &.{.{ .drag_enter = .{ .x = 5, .y = 1, .text = true } }});
    w.inject(.{ .drop = .{ .x = 5, .y = 1 } });
    w.finishDrag(.copy);
    try app.frame(&ui, &w, &.{});
    try testing.expect(app.dropped);
    try app.frame(&ui, &w, &.{});
    try testing.expect(!app.dragging);
    try testing.expectEqual(null, app.ended);
}

test "Escape cancels a drag out, and the platform is told; no end is heard" {
    var w: DragOutApp.Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: DragOutApp = .{};
    try app.dragOut(&ui, &w);
    try testing.expect(w.outgoing != null);
    try app.frame(&ui, &w, &.{.{ .key = .{ .sym = .escape, .code = 1, .pressed = true } }});
    try testing.expect(!app.dragging);
    try testing.expectEqual(null, w.outgoing);
    try testing.expectEqual(1, w.drags_cancelled);
    try testing.expectEqual(null, app.ended);
}

test "a drag out the platform can't take (out of memory) stays in the app, tried once, and still drops there" {
    testing.log_level = .err; // its warnings are expected (#606)
    var w: DragOutApp.Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    const gpa = w.gpa;
    w.gpa = failing.allocator();
    var app: DragOutApp = .{};
    try app.dragOut(&ui, &w);
    w.gpa = gpa;
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(null, w.outgoing);
    try testing.expect(app.dragging);
    try app.frame(&ui, &w, &.{.{ .pointer_motion = .{ .x = -6, .y = 1 } }});
    try testing.expectEqual(null, w.outgoing); // not tried again
    try app.frame(&ui, &w, &.{.{ .pointer_motion = .{ .x = 5, .y = 1 } }});
    try app.frame(&ui, &w, &.{.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 5, .y = 1 } }});
    try testing.expect(app.dropped);
}

test "a frame that changed nothing isn't counted as shown" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        frames: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            f.redraw = app.frames == 1; // a second frame, the same
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = Color.hex(0x000000) } });
        }
    };
    var app: App = .{};
    w.until = 1000; // time for the second frame's callback
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(3, app.frames); // two, then the closing one
    try testing.expectEqual(1, w.presented);
    try testing.expectEqual(1, ui.frames_shown);
}

test "two far-apart changes are drawn and shown as two small areas" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        clicks: f32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed) {
                app.clicks += 1;
            };
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = Color.hex(0x000000) } });
            // A caret at the top left and a clock at the bottom right,
            // both moved by a click.
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 10 + app.clicks, .y = 10, .w = 1, .h = 16 }, .color = Color.hex(0xffffff) } });
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 350, .y = 280, .w = 30 + app.clicks, .h = 10 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &w, &app, App.build);
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    const Area = Headless.Area;
    try testing.expectEqualSlices(Area, &.{
        .{ .x = 10, .y = 10, .width = 2, .height = 16 },
        .{ .x = 350, .y = 280, .width = 31, .height = 10 },
    }, w.damaged().?);
    try testing.expectEqual(0xffffffff, w.bitmap().get(11, 12));
    try testing.expectEqual(0xffffffff, w.bitmap().get(380, 285));
}

test "a headless resize to the same pixel size repaints everything" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fn build(_: *@This(), f: *Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 4 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(0xffffffff, w.bitmap().get(1, 1));
    try w.resize(8, 4, 2); // new scale, same pixels: the same draw list
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(0xffffffff, w.bitmap().get(1, 1));
}

test "a change of glyph settings redraws text whose commands are the same" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 40, 30, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    const App = struct {
        id: u16,
        glyph: u16,
        fn build(app: *@This(), f: *Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = Color.hex(0xffffff) } });
            try f.draw(.{ .glyph = .{ .font = app.id, .id = app.glyph, .size = 11.6, .x = 10, .y = 20, .color = Color.hex(0x000000) } });
        }
    };
    var app: App = .{ .id = ui.faces[0].id, .glyph = ui.faces[0].font.glyphIndex('x') };
    try ui.run(std.testing.io, &w, &app, App.build);
    const before = try testing.allocator.dupe(u32, w.bitmap().pixels);
    defer testing.allocator.free(before);
    ui.glyphs.contrast = .off;
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(!std.mem.eql(u32, before, w.bitmap().pixels));
    const plain = try testing.allocator.dupe(u32, w.bitmap().pixels);
    defer testing.allocator.free(plain);
    ui.glyphs.hint_max_px = 0;
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(!std.mem.eql(u32, plain, w.bitmap().pixels));
}

test "a hinted glyph taken away leaves nothing behind" {
    const Headless = @import("../platform/headless/Window.zig");
    const App = struct {
        id: u16,
        glyph: u16,
        shown: bool,
        fn build(app: *@This(), f: *Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = Color.hex(0xffffff) } });
            // Box drawing, stretched a row above its unhinted box.
            if (app.shown) try f.draw(.{ .glyph = .{ .font = app.id, .id = app.glyph, .size = 11.6, .x = 10, .y = 40, .color = Color.hex(0x000000) } });
        }
    };
    var pixels: [2][]u32 = undefined;
    for (0..2) |k| {
        var w: Headless = try .open(testing.allocator, 30, 50, 1);
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        const mono = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").mono);
        var app: App = .{ .id = try ui.glyphs.addFont(mono), .glyph = mono.glyphIndex(0x2569), .shown = k == 0 };
        try ui.run(std.testing.io, &w, &app, App.build);
        app.shown = false;
        try ui.run(std.testing.io, &w, &app, App.build);
        pixels[k] = try testing.allocator.dupe(u32, w.bitmap().pixels);
    }
    defer for (pixels) |p| testing.allocator.free(p);
    try testing.expectEqualSlices(u32, pixels[1], pixels[0]);
}

test "described widgets get their state from input routing, nested under open nodes" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const rect: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    var f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), rect, .{ .click = true });
    ui.addEvent(.{ .pointer_enter = .{ .x = 15, .y = 15 } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 15, .y = 15 } });
    f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), rect, .{ .click = true });
    try f.beginNode(.{ .role = .window, .label = "app", .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 } });
    try f.describe(.{ .id = widgetId(&f, 0), .role = .button, .label = "OK", .bounds = rect });
    try f.describe(.{ .id = widgetId(&f, 1), .role = .button, .label = "No", .bounds = rect, .disabled = true });
    f.endNode();
    const n = f.semantics.nodes.items;
    try testing.expectEqual(3, n.len);
    try testing.expectEqual(Semantics.State{ .hovered = true, .pressed = true }, n[1].state);
    try testing.expectEqual(Semantics.State{ .disabled = true }, n[2].state);
    try testing.expectEqual(0, n[2].parent.?);
}

test "#426: a toggle button described pressed is pressed, without the pointer" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(100, 100, 1);
    try f.describe(.{ .id = widgetId(&f, 0), .role = .toggle_button, .label = "Bold", .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .pressed = true });
    try testing.expectEqual(Semantics.State{ .pressed = true }, f.semantics.nodes.items[0].state);
}

test "a toggle button held down while off is not pressed: its state is its own, not the pointer's" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const rect: DrawList.Rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    var f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), rect, .{ .click = true });
    ui.addEvent(.{ .pointer_enter = .{ .x = 15, .y = 15 } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 15, .y = 15 } });
    f = try ui.begin(100, 100, 1);
    _ = try f.interact(widgetId(&f, 0), rect, .{ .click = true });
    try testing.expect(f.interaction(widgetId(&f, 0)).active);
    try f.describe(.{ .id = widgetId(&f, 0), .role = .toggle_button, .label = "Bold", .bounds = rect });
    try testing.expectEqual(Semantics.State{ .hovered = true }, f.semantics.nodes.items[0].state);
}

test "described states and relations reach the node; relate adds one later" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const rect: DrawList.Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    var f = try ui.begin(100, 100, 1);
    const tab = widgetId(&f, 0);
    const panel = widgetId(&f, 1);
    try f.describe(.{ .id = tab, .role = .tab, .bounds = rect, .selected = true, .controls = panel });
    try f.describe(.{ .id = widgetId(&f, 2), .role = .menuitem, .bounds = rect, .checkable = true, .has_popup = true, .expandable = true, .busy = true, .required = true });
    try f.beginNode(.{ .id = panel, .role = .tab_panel, .bounds = rect, .labelled_by = tab });
    f.endNode();
    f.relate(tab, .described_by, panel);
    f.relate(widgetId(&f, 9), .controls, tab); // no such node: nothing
    const n = f.semantics.nodes.items;
    try testing.expectEqual(Semantics.State{ .selected = true }, n[0].state);
    try testing.expectEqual(panel, n[0].controls);
    try testing.expectEqual(panel, n[0].described_by);
    try testing.expectEqual(Semantics.State{ .checkable = true, .has_popup = true, .expandable = true, .busy = true, .required = true }, n[1].state);
    try testing.expectEqual(tab, n[2].labelled_by);
    try testing.expectEqual(Id.none, n[2].controls);
}

test "run keeps the last built frame's semantic tree" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fn build(_: *@This(), f: *Frame) !void {
            try f.describe(.{ .role = .window, .label = "hello", .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height } });
        }
    };
    var app: App = .{};
    try testing.expectEqual(0, ui.semantics.len);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, ui.semantics.len);
    try testing.expectEqualStrings("hello", ui.semantics[0].label);
    try testing.expectEqual(8, ui.semantics[0].bounds.w);
}

test "review of #480: screen readers get the scale the tree was built at, not a newer one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 40, 20, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fn build(_: void, f: *Frame) !void {
            try f.describe(.{ .role = .button, .bounds = .{ .x = 10, .y = 0, .w = 10, .h = 10 } });
        }
    };
    _ = try ui.buildFrame(&w, true, 40, 20, 1, {}, App.build);
    // The scale changes before the next frame is built: the bounds are
    // still at 1.
    try w.resize(80, 40, 2);
    const v = accessibleView(&ui, true);
    try testing.expectEqual(1, v.scale);
    try testing.expectEqual(40, v.width);
    try testing.expectEqual(20, v.height);
}

test "review of #480: a bridge the app takes away leaves no retries behind" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var bridge: Bridge = .{ .gpa = testing.allocator, .conn = .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') } };
    defer bridge.deinit();
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    // More calls than a poll answers: the first poll leaves work.
    for (0..Bridge.max_messages + 1) |_| _ = try bus.call(.{ .path = Bridge.root_path, .interface = "org.freedesktop.DBus.Peer", .member = "Ping" }, .{});

    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    w.advance(1000);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.accessibility = &bridge;
    const App = struct {
        fn build(u: *Ui, _: *Frame) !void {
            u.accessibility = null;
        }
    };
    test_waits = 0;
    try ui.run(std.testing.io, &w, &ui, App.build);
    // A frame, its callback, the end; not a wait every `retry_ms`.
    try testing.expect(test_waits < 10);
}

test "an animation on a headless window draws one frame per frame_ms of time given" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        frames: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            for (f.events) |e| if (e == .close) return;
            app.frames += 1;
            f.redraw = true; // animating: a new frame every refresh
            const x: f32 = @floatFromInt(app.frames % 4);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{};
    w.advance(80);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(6, app.frames); // at 0, 16, 32, 48, 64 and 80
    try testing.expectEqual(80, w.clock);
    w.advance(32);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(9, app.frames); // at 80 (after the pause), 96 and 112
}

test "a wake builds a frame, once however many came" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        ui: *Ui,
        frames: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            for (f.events) |e| if (e == .close) return;
            app.frames += 1;
            // A background job finishing during the first frame.
            if (app.frames == 1) for (0..3) |_| app.ui.wake();
            const x: f32 = @floatFromInt(app.frames % 4);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{ .ui = &ui };
    w.advance(80);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(2, app.frames);
}

test "a repeating timer is heard in frames at its beats on the headless clock, a one-shot once" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        beat: Sources.Timer,
        once: Sources.Timer,
        heard: [16]i64 = undefined,
        n: usize = 0,
        once_at: ?i64 = null,
        builds: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.builds += 1;
            for (f.timers) |t| {
                if (t == app.beat and app.n < app.heard.len) {
                    app.heard[app.n] = f.time_ms;
                    app.n += 1;
                }
                if (t == app.once) {
                    try testing.expectEqual(null, app.once_at);
                    app.once_at = f.time_ms;
                }
            }
            // Stopped from a frame, by the frame's own handle.
            if (app.n == 3) f.sources.?.removeTimer(app.beat);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{ .beat = try ui.sources.addTimer(100, true), .once = try ui.sources.addTimer(250, false) };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualSlices(i64, &.{ 100, 200, 300 }, app.heard[0..app.n]);
    try testing.expectEqual(250, app.once_at);
    try testing.expectEqual(0, ui.sources.timers.items.len);
    // Not a frame a ms: the first, the beats, the one-shot, each built
    // twice (with what it heard, then without), the close.
    try testing.expect(app.builds <= 12);
}

test "a timer started before run counts from run's first clock, not from zero" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    // The system clock starts anywhere: here a minute in.
    w.clock = 60_000;
    w.until = 60_000;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        once: Sources.Timer,
        at: ?i64 = null,
        fn build(app: *@This(), f: *Frame) !void {
            for (f.timers) |t| if (t == app.once) {
                app.at = f.time_ms;
            };
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{ .once = try ui.sources.addTimer(1000, false) };
    w.advance(2000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(61_000, app.at);
}

test "a post and a pipe written before run are heard in the first frame, once each" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var p: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })));
    defer _ = linux.close(p[0]);
    defer _ = linux.close(p[1]);
    try ui.sources.watchFd(p[0], .{ .readable = true });
    _ = linux.write(p[1], "x", 1);
    try ui.post(.{ .kind = 3, .value = 42 });
    const App = struct {
        fd: i32,
        posts: u32 = 0,
        reads: u32 = 0,
        frames: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.posts) |q| {
                try testing.expectEqual(Sources.Post{ .kind = 3, .value = 42 }, q);
                app.posts += 1;
            }
            for (f.fds) |r| {
                try testing.expectEqual(app.fd, r.fd);
                try testing.expect(r.ready.readable);
                var buf: [8]u8 = undefined;
                _ = linux.read(r.fd, &buf, buf.len);
                app.reads += 1;
            }
            if (app.frames == 1) {
                try testing.expectEqual(1, f.posts.len);
                try testing.expectEqual(1, f.fds.len);
            }
        }
    };
    var app: App = .{ .fd = p[0] };
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, app.posts);
    try testing.expectEqual(1, app.reads);
}

test "#633: a child process's exit is heard once in a frame" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const child = try ui.sources.spawn(testing.io, &.{ "sh", "-c", "exit 5" }, .{ .stdin = .ignore, .stdout = .ignore });
    const ts: linux.timespec = .{ .sec = 0, .nsec = 300 * std.time.ns_per_ms };
    _ = linux.nanosleep(&ts, null); // it has ended by the first frame
    const App = struct {
        exits: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            for (f.exits) |e| {
                try testing.expectEqual(Sources.Status{ .exited = 5 }, e.status);
                app.exits += 1;
            }
        }
    };
    var app: App = .{};
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, app.exits);
    ui.sources.kill(child);
}

test "a post from a frame is heard in the next frame" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        ui: *Ui,
        frames: u32 = 0,
        heard_in: ?u32 = null,
        fn build(app: *@This(), f: *Frame) !void {
            for (f.events) |e| if (e == .close) return;
            app.frames += 1;
            if (f.posts.len > 0) app.heard_in = app.frames;
            if (app.frames == 1) try app.ui.post(.{ .kind = 1 });
            const x: f32 = @floatFromInt(app.frames % 4);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{ .ui = &ui };
    w.advance(80);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(2, app.heard_in);
}

test "frames built by hand have no sources; begin hands over what came" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const hand: Frame = .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1 };
    try testing.expectEqual(null, hand.sources);
    const t = try ui.sources.addTimer(0, false);
    _ = ui.sources.tick(0);
    const f = try ui.begin(1, 1, 1);
    try testing.expectEqual(&ui.sources, f.sources.?);
    try testing.expectEqualSlices(Sources.Timer, &.{t}, f.timers);
}

test "#685: portal dialogs from a window's frames name that window as their parent" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    const App = struct {
        fn build(_: *@This(), _: *Frame) !void {}
    };
    var app: App = .{};
    var w: Headless = try .open(testing.allocator, 100, 50, 1);
    defer w.close();
    w.export_handle = "h1";
    try ui.run(testing.io, &w, &app, App.build);
    const d = &ui.desktop.?;
    try testing.expectEqualStrings("wayland:h1", d.parent_buf[0..d.parent_len]);
    // A window with no handle: none.
    var w2: Headless = try .open(testing.allocator, 100, 50, 1);
    defer w2.close();
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(0, d.parent_len);
}

test "#1059: a window that knows the desktop's settings (Windows') gives them to run, and their changes: the theme follows" {
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const orange = Color.hex(0xed5b00);
    const App = struct {
        w: *Headless,
        frames: usize = 0,
        themes: [2]Theme = undefined,
        fn build(a: *@This(), f: *Frame) !void {
            if (f.close_requested) return; // the last, never shown
            if (a.frames < 2) a.themes[a.frames] = f.theme.*;
            a.frames += 1;
            if (a.frames == 1) a.w.setSystem(.{ .color_scheme = .light, .contrast = .high });
        }
    };
    var w: Headless = try .open(testing.allocator, 100, 50, 1);
    defer w.close();
    w.until = 1000; // time for the frames the change asks
    w.setSystem(.{ .color_scheme = .dark, .accent = orange, .reduced_motion = true });
    var app: App = .{ .w = &w };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.frames >= 2);
    try testing.expectEqual(Theme.dark.withAccent(orange), app.themes[0]);
    try testing.expectEqual(Theme.light.highContrast(), app.themes[1]); // changed while running: a frame shows it
    try testing.expectEqual(System.Contrast.high, ui.system.contrast.?);
}

test "#791: portal dialogs from an X11 window name it x11:<xid>" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const Fake = @import("../platform/x11/test_server.zig").Fake;
    const X11 = @import("../platform/x11/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    var w = try X11.open(testing.allocator, try @import("../platform/x11/Connection.zig").open(testing.allocator, f.takeClient(), null, 0, 1000), "t");
    defer w.close();
    f.flusher = w.conn;
    const App = struct {
        fn build(_: *@This(), fr: *Frame) !void {
            fr.closeWindow();
        }
    };
    var app: App = .{};
    try ui.run(testing.io, &w, &app, App.build);
    var want: [16]u8 = undefined;
    const d = &ui.desktop.?;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "x11:{x}", .{w.window}), d.parent_buf[0..d.parent_len]);
}

test "the theme follows the desktop: a SettingChanged on the bus, and the next frame is dark" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const wire = @import("../platform/dbus/wire.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    // The bus answers AddMatch; the portal says light, with GNOME's
    // orange accent.
    var add = try test_bus.waitMessage(&bus);
    try bus.reply(add.message, .{});
    add.deinit(testing.allocator);
    var read = try test_bus.waitMessage(&bus);
    defer read.deinit(testing.allocator);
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
    try w.uint32(2);
    try w.structure();
    try w.string("accent-color");
    try w.variant("(ddd)");
    try w.structure();
    for ([_]f64{ 0.929, 0.357, 0 }) |x| try w.double(x);
    try w.endArray(inner);
    try w.endArray(outer);
    try bus.reply(read.message, .{ .signature = "a{sa{sv}}", .bytes = body.items });

    const App = struct {
        bus: *Connection,
        schemes: [4]Theme.Scheme = undefined,
        accents: [4]Color = undefined,
        frames: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.schemes[app.frames] = f.theme.scheme;
            app.accents[app.frames] = f.theme.colors.accent;
            app.frames += 1;
            // The user picks dark while the first frame is up.
            if (app.frames == 1) try schemeSignal(app.bus, 1);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{ .bus = &bus };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(2, app.frames); // the first, then the close
    try testing.expectEqual(.light, app.schemes[0]);
    try testing.expectEqual(.dark, app.schemes[1]);
    try testing.expectEqual(Theme.light.withAccent(.hex(0xed5b00)).colors.accent, app.accents[0]);
    try testing.expectEqual(Theme.dark.withAccent(.hex(0xed5b00)).colors.accent, app.accents[1]);
    try testing.expectEqual(.dark, ui.system.color_scheme.?);

    // An app that picks its own theme keeps it.
    ui.follow_system = false;
    ui.theme = .light;
    win.advance(16);
    app.frames = 0;
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(.light, app.schemes[0]);
}

test "a link opened from a frame: the portal's answer wakes the loop and the next frame hears it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const wire = @import("../platform/dbus/wire.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    // AddMatch and ReadAll: no settings portal here.
    for (0..2) |_| {
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        try bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    }

    const App = struct {
        bus: *Connection,
        frames: usize = 0,
        id: u32 = 0,
        heard: [4][]const Opened = undefined,
        refused: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            app.heard[app.frames] = try f.arena.dupe(Opened, f.opened);
            app.frames += 1;
            if (app.frames != 1) return;
            app.refused = f.openUri("javascript:alert(1)") == error.UnsafeUri;
            app.id = try f.openUri("https://example.org");
            // The portal: AddMatch, then OpenURI answered with its
            // Request; the user picks a browser.
            var add = try test_bus.waitMessage(app.bus);
            add.deinit(testing.allocator);
            var call = try test_bus.waitMessage(app.bus);
            defer call.deinit(testing.allocator);
            try testing.expectEqualStrings("OpenURI", call.message.header.fields.member.?);
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.objectPath("/org/freedesktop/portal/desktop/request/1_1/t");
            try app.bus.reply(call.message, .{ .signature = "o", .bytes = body.items });
            body.clearRetainingCapacity();
            w = .init(testing.allocator, &body);
            try w.uint32(0);
            try w.endArray(try w.beginArray('{'));
            try app.bus.signal("/org/freedesktop/portal/desktop/request/1_1/t", "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = body.items });
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{ .bus = &bus };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expect(app.refused);
    try testing.expectEqual(2, app.frames); // the first, then the close
    try testing.expectEqual(0, app.heard[0].len);
    try testing.expectEqualSlices(Opened, &.{.{ .id = app.id, .result = .opened }}, app.heard[1]);
}

test "a secret looked up from a frame: the keyring's answer wakes the loop and the next frame hears it; no desktop is NoKeyring" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    const key: secrets.Key = .{ .app_id = "com.example.App", .account = "alice" };
    {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var f = try ui.begin(8, 4, 1);
        try testing.expectError(error.NoKeyring, f.lookUpSecret(key));
        try testing.expectError(error.NoKeyring, f.storeSecret(key, "s", "l"));
        try testing.expectError(error.NoKeyring, f.deleteSecret(key));
    }
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    for (0..2) |_| {
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        try bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    }
    const App = struct {
        bus: *Connection,
        frames: usize = 0,
        id: u32 = 0,
        heard: [4][]const secrets.Answer = undefined,
        fn build(app: *@This(), f: *Frame) !void {
            app.heard[app.frames] = try f.arena.dupe(secrets.Answer, f.secrets);
            app.frames += 1;
            if (app.frames != 1) return;
            app.id = try f.lookUpSecret(key);
            // No keyring on this bus.
            var call = try test_bus.waitMessage(app.bus);
            defer call.deinit(testing.allocator);
            try testing.expectEqualStrings("OpenSession", call.message.header.fields.member.?);
            try app.bus.replyError(call.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{ .bus = &bus };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(2, app.frames);
    try testing.expectEqual(0, app.heard[0].len);
    try testing.expectEqual(1, app.heard[1].len);
    try testing.expectEqual(app.id, app.heard[1][0].id);
    try testing.expectError(error.NoKeyring, app.heard[1][0].result);
}

test "a secret heard is zeroed when the next frame begins, a held rebuild of the same frame too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    defer _ = linux.close(sp[1]);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    const keyring = &ui.desktop.?.keyring;
    try keyring.answers.append(testing.allocator, .{ .id = 1, .op = .look_up, .result = try testing.allocator.dupe(u8, "s3cret") });
    const f = try ui.begin(8, 4, 1);
    try testing.expectEqualStrings("s3cret", (try f.secrets[0].result).?);
    try testing.expectEqual(1, keyring.handed.items.len);
    // The frame heard something: `run` builds it again, holding events.
    ui.hold_events = true;
    defer ui.hold_events = false;
    _ = try ui.begin(8, 4, 1);
    try testing.expectEqual(0, keyring.handed.items.len);
}

test "a request from a frame: the next frame hears its answer, body in its arena (the wake: Net's \"an answer wakes the loop's waker\")" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    const App = struct {
        server: *TestServer,
        ui: *Ui,
        frames: usize = 0,
        id: u32 = 0,
        heard: std.ArrayList(u8) = .empty,
        heard_id: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.fetched) |got| {
                app.heard_id = got.id;
                try app.heard.appendSlice(testing.allocator, (try got.result).body);
            }
            if (app.frames != 1) return;
            var buf: [64]u8 = undefined;
            app.id = try f.fetch(.{ .url = app.server.url(&buf, "/") });
            const c = try app.server.accept();
            defer TestServer.done(c);
            _ = try c.readRequest();
            try c.send("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
            // Answered before this frame ends: the headless clock runs
            // ahead of the worker's real time otherwise.
            var tries: usize = 0;
            while (!app.ui.net.answered()) : (tries += 1) {
                if (tries > 5000) return error.TestTimedOut;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .server = &server, .ui = &ui };
    defer app.heard.deinit(testing.allocator);
    try ui.run(testing.io, &win, &app, App.build);
    try testing.expectEqual(app.id, app.heard_id);
    try testing.expectEqualStrings("hello", app.heard.items);
}

test "a streamed request from a frame: its bytes in the next frames' chunks, a frame's worth each, then its answer" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    const App = struct {
        server: *TestServer,
        ui: *Ui,
        frames: usize = 0,
        id: u32 = 0,
        heard: std.ArrayList(u8) = .empty,
        status: u16 = 0,
        /// Frames that heard bytes, and the one that heard the answer.
        chunk_frames: usize = 0,
        answered_after: ?usize = null,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.chunks) |c| {
                try testing.expectEqual(app.id, c.id);
                try testing.expect(app.answered_after == null);
                if (c.head) |h| app.status = h.status;
                try testing.expect(c.data.len <= 2);
                try app.heard.appendSlice(testing.allocator, c.data);
            }
            if (f.chunks.len > 0) app.chunk_frames += 1;
            for (f.fetched) |got| {
                try testing.expectEqualStrings("", (try got.result).body);
                app.answered_after = app.chunk_frames;
            }
            if (app.frames != 1) return;
            var buf: [64]u8 = undefined;
            app.id = try f.fetch(.{ .url = app.server.url(&buf, "/"), .stream = .{ .frame_bytes = 2 } });
            const c = try app.server.accept();
            defer TestServer.done(c);
            _ = try c.readRequest();
            try c.send("HTTP/1.1 201 Created\r\nContent-Length: 5\r\n\r\nhello");
            var tries: usize = 0;
            while (app.ui.net.busy()) : (tries += 1) {
                if (tries > 5000) return error.TestTimedOut;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .server = &server, .ui = &ui };
    defer app.heard.deinit(testing.allocator);
    try ui.run(testing.io, &win, &app, App.build);
    try testing.expectEqualStrings("hello", app.heard.items);
    try testing.expectEqual(201, app.status);
    try testing.expectEqual(3, app.chunk_frames);
    try testing.expectEqual(3, app.answered_after.?);
}

test "#803: a frame listens to Server-Sent Events: opened and each event in later frames' server_events, none after unlisten" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    const App = struct {
        server: *TestServer,
        ui: *Ui,
        frames: usize = 0,
        id: u32 = 0,
        opened: bool = false,
        data: std.ArrayList(u8) = .empty,
        after_unlisten: usize = 0,
        stopped: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            if (app.stopped) app.after_unlisten += f.server_events.len;
            for (f.server_events) |e| {
                try testing.expectEqual(app.id, e.id);
                switch (e.kind) {
                    .open => app.opened = true,
                    .message => |m| try app.data.appendSlice(testing.allocator, m.data),
                    else => {},
                }
            }
            if (app.data.items.len == 2 and !app.stopped) {
                f.unlisten(app.id);
                app.stopped = true;
            }
            if (app.frames != 1) return;
            var buf: [64]u8 = undefined;
            app.id = try f.listen(.{ .url = app.server.url(&buf, "/events") });
            const c = try app.server.accept();
            _ = try c.readRequest();
            try c.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: a\n\ndata: b\n\n");
            // Left open: the listen ends it. Heard by the loop's wake.
            var tries: usize = 0;
            while (!app.ui.net.answered()) : (tries += 1) {
                if (tries > 5000) return error.TestTimedOut;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            TestServer.done(c);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .server = &server, .ui = &ui };
    defer app.data.deinit(testing.allocator);
    try ui.run(testing.io, &win, &app, App.build);
    try testing.expect(app.opened);
    try testing.expectEqualStrings("ab", app.data.items);
    try testing.expect(app.stopped);
    try testing.expectEqual(0, app.after_unlisten);
}

test "#804: a frame opens a WebSocket: open and messages in later frames' socket_events, sends and a close from frames" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    const App = struct {
        server: *TestServer,
        ui: *Ui,
        conn: ?*TestServer.Conn = null,
        frames: usize = 0,
        id: u32 = 0,
        opened: bool = false,
        heard: std.ArrayList(u8) = .empty,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.socket_events) |e| {
                try testing.expectEqual(app.id, e.id);
                switch (e.kind) {
                    .open => app.opened = true,
                    .text => {
                        try app.heard.appendSlice(testing.allocator, e.data);
                        try f.sendSocket(app.id, .text, "back");
                        f.closeSocket(app.id, 1000, "bye");
                        // Read by the server now, while the writer runs:
                        // `run`'s end stops it, sent or not.
                        try expectSentBack(app.conn.?);
                    },
                    else => {},
                }
            }
            if (app.frames != 1) return;
            var buf: [64]u8 = undefined;
            const url = std.fmt.bufPrint(&buf, "ws://127.0.0.1:{d}/", .{app.server.port()}) catch unreachable;
            app.id = try f.socket(.{ .url = url });
            const c = try app.server.accept();
            app.conn = c;
            _ = try TestServer.upgrade(c, "");
            try c.send("\x81\x02hi");
            var tries: usize = 0;
            while (!app.ui.net.answered()) : (tries += 1) {
                if (tries > 5000) return error.TestTimedOut;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            // The text too, before the frame ends.
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .server = &server, .ui = &ui };
    defer app.heard.deinit(testing.allocator);
    try ui.run(testing.io, &win, &app, App.build);
    const c = app.conn orelse return error.TestNoConnection;
    defer TestServer.done(c);
    try testing.expect(app.opened);
    try testing.expectEqualStrings("hi", app.heard.items);
}

/// What #804's frame sent, as the server reads it: its text, then its close.
fn expectSentBack(c: *@import("../net/test_server.zig").Conn) !void {
    const r = &c.reader.interface;
    const h1 = try r.takeArray(2);
    try testing.expectEqual(0x81, h1[0]);
    try testing.expectEqual(0x80 | 4, h1[1]);
    const m1 = try r.takeArray(4);
    const b1 = try r.takeArray(4);
    var back: [4]u8 = undefined;
    for (&back, b1, 0..) |*o, x, i| o.* = x ^ m1[i % 4];
    try testing.expectEqualStrings("back", &back);
    try testing.expectEqual(0x88, (try r.takeArray(2))[0]);
}

test "a request to a server that never answers times out on the headless clock" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    const App = struct {
        server: *TestServer,
        net: *@import("../net/Net.zig"),
        conn: ?*TestServer.Conn = null,
        frames: usize = 0,
        heard_at: ?i64 = null,
        timed_out: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.fetched) |got| {
                app.heard_at = f.time_ms;
                app.timed_out = got.result == error.Timeout;
            }
            if (app.frames != 1) return;
            var buf: [64]u8 = undefined;
            _ = try f.fetch(.{ .url = app.server.url(&buf, "/"), .timeouts = .{ .idle_ms = 1000 } });
            app.conn = try app.server.accept();
            _ = try app.conn.?.readRequest();
            // The worker counts what it sent in real time; seen late by a
            // poll of the stepped clock, it would move the idle deadline.
            try @import("../net/Net.zig").waitQuiet(app.net);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    // Little past the deadline: the clock steps there in a blink of real
    // time, so the answer must be handed over on the clock's turn, not
    // whenever the worker gets to it.
    win.advance(1100);
    var app: App = .{ .server = &server, .net = &ui.net };
    defer if (app.conn) |c| TestServer.done(c);
    try ui.run(testing.io, &win, &app, App.build);
    try testing.expect(app.timed_out);
    try testing.expect(app.heard_at.? >= 1000);
}

test "kept awake while frames ask: Inhibit after the first, its Request closed after the first that doesn't" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const wire = @import("../platform/dbus/wire.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    for (0..2) |_| { // AddMatch and ReadAll: no settings portal here
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        try bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    }
    const handle = "/org/freedesktop/portal/desktop/request/1_1/t";
    const App = struct {
        bus: *Connection,
        frames: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            switch (app.frames) {
                1 => {
                    var reason: [16]u8 = undefined; // the app's own buffer, gone after
                    try f.keepAwake(.{ .idle = true }, try std.fmt.bufPrint(&reason, "Playing {d}", .{1}));
                    try f.keepAwake(.{ .sleep = true }, "Downloading"); // joined; the first reason
                    f.redrawIn(100);
                },
                2 => { // not asked: released once the portal answers
                    var call = try test_bus.waitMessage(app.bus);
                    defer call.deinit(testing.allocator);
                    try testing.expectEqualStrings("Inhibit", call.message.header.fields.member.?);
                    var r = call.message.reader();
                    _ = try r.string();
                    try testing.expectEqual(12, try r.uint32());
                    var options = try r.array();
                    var entry = try options.structure();
                    _ = try entry.string();
                    var v = try entry.variant();
                    try testing.expectEqualStrings("Playing 1", try v.string());
                    var body: std.ArrayList(u8) = .empty;
                    defer body.deinit(testing.allocator);
                    var w: wire.Writer = .init(testing.allocator, &body);
                    try w.objectPath(handle);
                    try app.bus.reply(call.message, .{ .signature = "o", .bytes = body.items });
                },
                else => {},
            }
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .bus = &bus };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(3, app.frames); // the close's too
    var close = try test_bus.waitMessage(&bus);
    defer close.deinit(testing.allocator);
    try testing.expectEqualStrings("Close", close.message.header.fields.member.?);
    try testing.expectEqualStrings(handle, close.message.header.fields.path.?);
}

test "review of #548: another window's frame not asking leaves the main window's keepAwake held" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    for (0..2) |_| { // AddMatch and ReadAll: no settings portal here
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        try bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    }
    const App = struct {
        frames: [2]u32 = .{ 0, 0 },
        fn build(app: *@This(), f: *Frame) !void {
            const k: usize = if (f.window_id == .main) 0 else 1;
            app.frames[k] += 1;
            // The main window exports; the other (settings) never asks.
            if (k == 0) try f.keepAwake(.{ .idle = true }, "Exporting");
            f.redrawIn(100);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    win.advance(1000);
    var app: App = .{};
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expect(app.frames[0] > 2 and app.frames[1] > 2);
    // One Inhibit, never let go: the other window's frames take nothing
    // from it.
    var inhibits: usize = 0;
    while (true) {
        var m = (try bus.next()) orelse blk: {
            bus.receive() catch break;
            break :blk (try bus.next()) orelse break;
        };
        defer m.deinit(testing.allocator);
        const member = m.message.header.fields.member orelse "";
        try testing.expect(!std.mem.eql(u8, member, "Close"));
        if (std.mem.eql(u8, member, "Inhibit")) inhibits += 1;
    }
    try testing.expectEqual(1, inhibits);
}

test "the tray: registered after the first frame asking, a click and a menu choice heard in a frame, gone with the first not asking" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const wire = @import("../platform/dbus/wire.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    const action = @import("action.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    for (0..2) |_| { // AddMatch and ReadAll: no settings portal here
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        try bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    }
    const App = struct {
        bus: *Connection,
        win: *Headless,
        frames: usize = 0,
        shown: bool = false,
        heard: usize = 0,
        fired: usize = 0,
        const acts = [_]@import("action.zig").Action{
            .{ .name = "app.show", .label = "Show" },
            .{ .name = "app.quit", .label = "Quit", .shortcut = .ctrl(.q) },
        };
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            const icon: @import("../icons/icons.zig").Icon = .{ .width = 24, .height = 24, .shapes = &.{.{ .d = "M6 6L18 6L18 18Z" }} };
            if (app.fired < 2) app.shown = f.tray(.{ .id = "zui-test", .title = "Test", .icon = icon, .menu = &.{ .{ .action = &acts[0] }, .{ .separator = true }, .{ .action = &acts[1] } } });
            app.heard += f.tray_events.len;
            for (f.tray_events) |e| if (e == .chosen) try testing.expectEqual(2, e.chosen.item);
            for (try action.dispatch(f, &acts)) |i| {
                try testing.expectEqual(1, i);
                app.fired += 1;
            }
            if (app.frames == 2) {
                // Registered after the first frame, with the icon drawn.
                var add = try test_bus.waitMessage(app.bus);
                add.deinit(testing.allocator);
                var name = try test_bus.waitMessage(app.bus);
                name.deinit(testing.allocator);
                var reg = try test_bus.waitMessage(app.bus);
                defer reg.deinit(testing.allocator);
                try testing.expectEqualStrings("RegisterStatusNotifierItem", reg.message.header.fields.member.?);
                try testing.expectEqual(2, f.desktop.?.tray.item.?.icons.len);
                try app.bus.reply(reg.message, .{});
                // A host: a click on the icon, then Quit (id 3) chosen.
                var body: std.ArrayList(u8) = .empty;
                defer body.deinit(testing.allocator);
                var w: wire.Writer = .init(testing.allocator, &body);
                try w.int32(5);
                try w.int32(6);
                _ = try app.bus.call(.{ .path = "/StatusNotifierItem", .interface = "org.kde.StatusNotifierItem", .member = "Activate" }, .{ .signature = "ii", .bytes = body.items });
                body.clearRetainingCapacity();
                w = .init(testing.allocator, &body);
                try w.int32(3);
                try w.string("clicked");
                try w.variant("s");
                try w.string("");
                try w.uint32(0);
                _ = try app.bus.call(.{ .path = "/MenuBar", .interface = "com.canonical.dbusmenu", .member = "Event" }, .{ .signature = "isvu", .bytes = body.items });
                // A shortcut in the same frame as the tray's: both heard.
                app.win.pressKey(.{ .code = 24, .sym = .q, .mods = .{ .ctrl = true }, .pressed = true }, "");
            }
            if (app.fired < 2) f.redrawIn(50);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .bus = &bus, .win = &win };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expect(app.shown);
    try testing.expectEqual(2, app.heard); // the click and the choice, once each
    try testing.expectEqual(2, app.fired); // the shortcut and the choice
    // The first frame without a tray let it go.
    var replies: usize = 0;
    while (true) {
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        if (m.message.header.kind == .method_return) {
            replies += 1;
            continue;
        }
        try testing.expectEqualStrings("ReleaseName", m.message.header.fields.member.?);
        break;
    }
    try testing.expectEqual(2, replies);
}

test "a notification's action wakes the loop and the next frame hears it, once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const wire = @import("../platform/dbus/wire.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    for (0..2) |_| { // AddMatch and ReadAll: no settings portal here
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        try bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    }
    const App = struct {
        bus: *Connection,
        frames: usize = 0,
        heard: [4]usize = @splat(0),
        name: [16]u8 = undefined,
        fn build(app: *@This(), f: *Frame) !void {
            app.heard[app.frames] = f.notification_actions.len;
            if (f.notification_actions.len > 0) {
                const a = &f.notification_actions[0];
                try testing.expectEqualStrings("build-done", a.id());
                @memcpy(app.name[0..a.name().len], a.name());
            }
            app.frames += 1;
            if (app.frames != 1) return;
            try f.notify(.{ .id = "build-done", .title = "zui test", .buttons = &.{.{ .label = "Open", .action = "open" }} });
            // The notification server: AddMatch, Notify answered with
            // its id; the user clicks Open.
            var add = try test_bus.waitMessage(app.bus);
            add.deinit(testing.allocator);
            var call = try test_bus.waitMessage(app.bus);
            defer call.deinit(testing.allocator);
            try testing.expectEqualStrings("Notify", call.message.header.fields.member.?);
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.uint32(3);
            try app.bus.reply(call.message, .{ .signature = "u", .bytes = body.items });
            body.clearRetainingCapacity();
            w = .init(testing.allocator, &body);
            try w.uint32(3);
            try w.string("open");
            try app.bus.signal("/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActionInvoked", .{ .signature = "us", .bytes = body.items });
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{ .bus = &bus };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(2, app.frames); // the first, then the close
    try testing.expectEqual(0, app.heard[0]);
    try testing.expectEqual(1, app.heard[1]);
    try testing.expectEqualStrings("open", app.name[0..4]);
}

test "#809: a frame's global shortcuts are bound through the portal; a press reaches a later frame as its action" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const wire = @import("../platform/dbus/wire.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    for (0..2) |_| { // AddMatch and ReadAll: no settings portal here
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        try bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    }
    const session = "/org/freedesktop/portal/desktop/session/1_2/zui_gs2";
    const App = struct {
        bus: *Connection,
        step: usize = 0,
        trigger: [16]u8 = @splat(0),
        fired: usize = 0,
        const acts = [_]action_.Action{.{ .name = "quit", .label = "Quit", .shortcut = .ctrl(.q) }};

        /// The portal answers `call` with Request `handle`, then ends it
        /// with `results` (a session handle, or nothing).
        fn answer(app: *@This(), call: wire.Message, handle: []const u8, with_session: bool) !void {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.objectPath(handle);
            try app.bus.reply(call, .{ .signature = "o", .bytes = body.items });
            body.clearRetainingCapacity();
            w = .init(testing.allocator, &body);
            try w.uint32(0);
            const a = try w.beginArray('{');
            if (with_session) {
                try w.structure();
                try w.string("session_handle");
                try w.variant("o");
                try w.objectPath(session);
            }
            try w.endArray(a);
            try app.bus.signal(handle, "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = body.items });
        }

        /// What the app sent comes within 2 s (`waitMessage` alone waits forever).
        fn sent(app: *@This()) !void {
            var fds = [_]linux.pollfd{.{ .fd = app.bus.fd, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&fds, 1, 2000) == 0) return error.TestNothingSent;
        }

        fn build(app: *@This(), f: *Frame) !void {
            f.globalShortcuts(&acts);
            for (try action_.dispatch(f, &acts)) |k| app.fired += @intFromBool(k == 0);
            switch (app.step) {
                0 => {},
                1 => { // the first frame's end: AddMatches, CreateSession
                    try app.sent();
                    for (0..3) |_| {
                        var m = try test_bus.waitMessage(app.bus);
                        m.deinit(testing.allocator);
                    }
                    var create = try test_bus.waitMessage(app.bus);
                    defer create.deinit(testing.allocator);
                    try testing.expectEqualStrings("CreateSession", create.message.header.fields.member.?);
                    try app.answer(create.message, "/org/freedesktop/portal/desktop/request/1_2/zui_gs1", true);
                },
                2 => { // BindShortcuts, then a press
                    try app.sent();
                    var bind = try test_bus.waitMessage(app.bus);
                    defer bind.deinit(testing.allocator);
                    try testing.expectEqualStrings("BindShortcuts", bind.message.header.fields.member.?);
                    var r = bind.message.reader();
                    _ = try r.objectPath();
                    var list = try r.array();
                    var e = try list.structure();
                    try testing.expectEqualStrings("quit", try e.string());
                    var opts = try e.array();
                    while (opts.peek() != null) {
                        var kv = try opts.structure();
                        const k = try kv.string();
                        var v = try kv.variant();
                        const val = try v.string();
                        if (std.mem.eql(u8, k, "preferred_trigger")) @memcpy(app.trigger[0..val.len], val);
                    }
                    try app.answer(bind.message, "/org/freedesktop/portal/desktop/request/1_2/zui_gs3", false);
                    var body: std.ArrayList(u8) = .empty;
                    defer body.deinit(testing.allocator);
                    var w: wire.Writer = .init(testing.allocator, &body);
                    try w.objectPath(session);
                    try w.string("quit");
                    try w.uint64(1);
                    const a = try w.beginArray('{');
                    try w.endArray(a);
                    try app.bus.signal("/org/freedesktop/portal/desktop", "org.freedesktop.portal.GlobalShortcuts", "Activated", .{ .signature = "osta{sv}", .bytes = body.items });
                },
                else => {},
            }
            app.step += 1;
            // ponytail: a headless window's wait doesn't watch the bus, so
            // the press is heard by the closing frame; the wake itself
            // (`hearLoop.touch`) is checked on a real window only.
            if (app.step < 3) f.redrawIn(10);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .bus = &bus };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqualStrings("CTRL+q", std.mem.sliceTo(&app.trigger, 0));
    try testing.expectEqual(1, app.fired);
}

test "#810: a frame asking for other apps' windows starts the list, sees it once it comes, and focuses one; frames that don't ask never watch" {
    const Headless = @import("../platform/headless/Window.zig");
    const listed = [_]platform_frame.ForeignWindow{
        .{ .id = @fromBackingInt(@intCast(1)), .title = "Editor", .app_id = "org.example.Edit" },
        .{ .id = @fromBackingInt(@intCast(2)), .title = "Files", .app_id = "org.example.Files" },
    };
    // A frame that never asks.
    {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var win: Headless = try .open(testing.allocator, 8, 4, 1);
        defer win.close();
        win.setForeign(&listed);
        const Quiet = struct {
            fn build(_: *@This(), _: *Frame) !void {}
        };
        var q: Quiet = .{};
        try ui.run(std.testing.io, &win, &q, Quiet.build);
        try testing.expectEqual(0, win.foreign_watched);
    }
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.setForeign(&listed);
    win.advance(1000);
    const App = struct {
        lens: [8]usize = @splat(99),
        n: usize = 0,
        asked: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            const list = f.foreignWindows() orelse return error.TestNoList;
            if (app.n < app.lens.len) app.lens[app.n] = list.len;
            app.n += 1;
            if (list.len == 2 and !app.asked) {
                try testing.expectEqualStrings("Files", list[1].title);
                try testing.expect(f.activateForeign(list[1].id));
                try testing.expect(!f.activateForeign(@fromBackingInt(@intCast(9))));
                app.asked = true;
            }
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(0, app.lens[0]); // asked, not yet watched
    try testing.expectEqual(2, app.lens[app.n - 1]);
    try testing.expectEqual(1, win.foreign_watched);
    try testing.expectEqual(@as(?platform_frame.ForeignWindow.Id, @fromBackingInt(@intCast(2))), win.foreign_activated);
}

test "#810: review: asked only by the frame that took input (built again without it), the list still starts" {
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.setForeign(&.{});
    const App = struct {
        fn build(_: *@This(), f: *Frame) !void {
            for (f.events) |e| if (e == .key) {
                _ = f.foreignWindows();
            };
        }
    };
    var app: App = .{};
    win.advance(1000);
    win.inject(.{ .key = .{ .code = 30, .pressed = true } });
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(1, win.foreign_watched);
}

test "#810: review: a closing frame asking for other apps' windows starts the list" {
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.setForeign(&.{});
    const App = struct {
        fn build(_: *@This(), f: *Frame) !void {
            if (f.close_requested) _ = f.foreignWindows();
        }
    };
    var app: App = .{};
    win.advance(1000);
    win.inject(.close);
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(1, win.foreign_watched);
}

test "#808: review: a lock asked by the frame that took input is done, though nothing more is drawn" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fn build(_: *@This(), f: *Frame) !void {
            if (f.window_id != .main) return;
            for (f.events) |e| if (e == .key) f.lockSession();
        }
    };
    var app: App = .{};
    w.advance(1000);
    w.inject(.{ .key = .{ .code = 30, .pressed = true } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(.locked, w.lock_state);
}

test "#810: ext's list alone: windows listed, none focusable" {
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    const listed = [_]platform_frame.ForeignWindow{.{ .id = @fromBackingInt(@intCast(1)), .title = "A", .app_id = "a" }};
    win.setForeign(&listed);
    win.foreign_activatable = false;
    const App = struct {
        seen: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            const list = f.foreignWindows() orelse return error.TestNoList;
            if (list.len == 1) {
                app.seen = true;
                try testing.expect(!f.activateForeign(list[0].id));
            }
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expect(app.seen);
    try testing.expectEqual(null, win.foreign_activated);
}

test "#810: without a window list, foreignWindows is null and nothing is watched" {
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    const App = struct {
        nulls: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.foreignWindows() == null) app.nulls += 1;
            try testing.expect(!f.activateForeign(@fromBackingInt(@intCast(1))));
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expect(app.nulls > 0);
    try testing.expectEqual(0, win.foreign_watched);
}

test "#924: a frame listing the outputs starts the watch and sees them once they come; a change builds every window without input" {
    const Headless = @import("../platform/headless/Window.zig");
    const one = [_]platform_frame.Output{.{ .name = "DP-1", .width = 1707, .height = 960, .scale = 1.5 }};
    const two = [_]platform_frame.Output{ one[0], .{ .name = "HDMI-1", .description = "TV", .width = 1920, .height = 1080 } };
    // A frame that never asks: nothing watched.
    {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var win: Headless = try .open(testing.allocator, 8, 4, 1);
        defer win.close();
        win.setOutputs(&one);
        const Quiet = struct {
            fn build(_: *@This(), _: *Frame) !void {}
        };
        var q: Quiet = .{};
        try ui.run(std.testing.io, &win, &q, Quiet.build);
        try testing.expectEqual(0, win.outputs_watched);
    }
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.setOutputs(&one);
    win.advance(1000);
    const App = struct {
        win: *Headless,
        two: []const platform_frame.Output,
        first: usize = 99,
        main_last: usize = 0,
        other_last: usize = 0,
        other: ?WindowId = null,
        changed: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            const list = f.outputs() orelse return error.TestNoList;
            if (f.window_id != .main) {
                app.other_last = list.len;
                return;
            }
            if (app.first == 99) app.first = list.len;
            app.main_last = list.len;
            if (app.other == null) app.other = try f.openWindow(.{ .width = 4, .height = 4 });
            if (list.len == 1 and app.other_last == 1 and !app.changed) {
                try testing.expectEqualStrings("DP-1", list[0].name);
                try testing.expectEqual(1.5, list[0].scale);
                app.changed = true;
                app.win.setOutputs(app.two); // a monitor plugged in
            }
        }
    };
    var app: App = .{ .win = &win, .two = &two };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(0, app.first); // asked, not yet watched
    try testing.expect(app.changed);
    try testing.expectEqual(2, app.main_last);
    try testing.expectEqual(2, app.other_last);
    try testing.expectEqual(1, win.outputs_watched);
}

test "#924: asked only by the frame that took input, the outputs are still watched; without outputs, null and nothing watched" {
    const Headless = @import("../platform/headless/Window.zig");
    {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var win: Headless = try .open(testing.allocator, 8, 4, 1);
        defer win.close();
        win.setOutputs(&.{});
        const App = struct {
            fn build(_: *@This(), f: *Frame) !void {
                for (f.events) |e| if (e == .key) {
                    _ = f.outputs();
                };
            }
        };
        var app: App = .{};
        win.advance(1000);
        win.inject(.{ .key = .{ .code = 30, .pressed = true } });
        try ui.run(std.testing.io, &win, &app, App.build);
        try testing.expectEqual(1, win.outputs_watched);
    }
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    const App = struct {
        nulls: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.outputs() == null) app.nulls += 1;
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expect(app.nulls > 0);
    try testing.expectEqual(0, win.outputs_watched);
    // A frame begun outside `run` has no window to ask.
    var f = try ui.begin(8, 4, 1);
    try testing.expectEqual(null, f.outputs());
    try f.end();
}

test "#924: outputs the system lists only after a frame first asked are watched once they come" {
    const Headless = @import("../platform/headless/Window.zig");
    const one = [_]platform_frame.Output{.{ .name = "DP-1", .width = 1920, .height = 1080 }};
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    const App = struct {
        win: *Headless,
        one: []const platform_frame.Output,
        nulls: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.outputs() != null) return;
            app.nulls += 1;
            // The system's list comes after the first asking frame.
            if (app.nulls == 1) f.redrawIn(10) else app.win.setOutputs(app.one);
        }
    };
    var app: App = .{ .win = &win, .one = &one };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(2, app.nulls);
    try testing.expectEqual(1, win.outputs_watched);
    const listed = try win.outputList(testing.allocator);
    defer testing.allocator.free(listed);
    try testing.expectEqual(1, listed.len);
}

test "without a desktop, notifying says there's no portal" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(8, 4, 1);
    try testing.expectError(error.NoPortal, f.notify(.{ .id = "x", .title = "zui test" }));
    try testing.expectError(error.NoPortal, f.withdraw("x"));
    try testing.expectError(error.InvalidNotification, f.notify(.{ .id = "", .title = "zui test" }));
    try testing.expectEqual(0, f.notification_actions.len);
}

test "keeping awake without a desktop does nothing" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(8, 4, 1);
    try f.keepAwake(.{ .idle = true }, "x");
    try testing.expect(f.keep_awake.idle);
}

test "a tray without a desktop (or off Linux) isn't shown, and nothing breaks" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(8, 4, 1);
    try testing.expect(!f.tray(.{ .id = "zui-test", .title = "x" }));
    try testing.expectEqualStrings("zui-test", f.tray_item.?.id);
    try testing.expectEqual(0, f.tray_events.len);
}

test "without a desktop, opening says there's no portal" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(8, 4, 1);
    try testing.expectError(error.NoPortal, f.openUri("https://example.org"));
    try testing.expectError(error.NoPortal, f.openFile("/dev/null"));
    try testing.expectError(error.NoPortal, f.openDirectory("/dev/null"));
    try testing.expectEqual(0, f.opened.len);
}

test "without a desktop, choosing a file says there's no portal" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(8, 4, 1);
    try testing.expectError(error.NoPortal, f.chooseFile(.open, .{}));
    try testing.expectEqual(0, f.chosen.len);
}

test "a file chosen from a frame: the portal's answer wakes the loop and the next frame has the paths" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const wire = @import("../platform/dbus/wire.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    const App = struct {
        t: *TestDesktop,
        frames: usize = 0,
        id: u32 = 0,
        heard: [4][]const Chosen = undefined,
        fn build(app: *@This(), f: *Frame) !void {
            const got = try f.arena.alloc(Chosen, f.chosen.len);
            for (got, f.chosen) |*to, from| to.* = try from.dupe(f.arena);
            app.heard[app.frames] = got;
            app.frames += 1;
            if (app.frames != 1) return;
            app.id = try f.chooseFile(.open, .{ .title = "Open" });
            // The portal: AddMatch, then OpenFile answered with its
            // Request; the user picks a file.
            var add = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            add.deinit(testing.allocator);
            var call = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            defer call.deinit(testing.allocator);
            try testing.expectEqualStrings("OpenFile", call.message.header.fields.member.?);
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.objectPath("/org/freedesktop/portal/desktop/request/1_1/t");
            try app.t.bus.reply(call.message, .{ .signature = "o", .bytes = body.items });
            body.clearRetainingCapacity();
            w = .init(testing.allocator, &body);
            try w.uint32(0);
            const dict = try w.beginArray('{');
            try w.structure();
            try w.string("uris");
            try w.variant("as");
            const uris = try w.beginArray('s');
            try w.string("file:///home/me/notes%20today.txt");
            try w.endArray(uris);
            try w.endArray(dict);
            try app.t.bus.signal("/org/freedesktop/portal/desktop/request/1_1/t", "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = body.items });
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{ .t = &t };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(2, app.frames); // the first, then the close
    try testing.expectEqual(0, app.heard[0].len);
    try testing.expectEqual(1, app.heard[1].len);
    try testing.expectEqual(app.id, app.heard[1][0].id);
    try testing.expectEqual(.chosen, app.heard[1][0].result);
    try testing.expectEqualStrings("/home/me/notes today.txt", app.heard[1][0].paths[0]);
}

test "#812: without a desktop, printing says there's no portal" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(8, 4, 1);
    try testing.expectError(error.NoPortal, f.print(.{ .title = "Report" }));
    try testing.expectError(error.NoPortal, f.printPages(null, "Report", &.{}));
    try testing.expectEqual(0, f.print_setups.len);
    try testing.expectEqual(0, f.printed.len);
}

test "#812: a page is drawn apart from the window: at scale 1, no node, region, Tab stop or command left behind, its button deaf" {
    const t_ui = @import("../widgets/test_ui.zig");
    const widgets = @import("../widgets/widgets.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // The same widget on the window and the page (an app printing what
    // it shows): the page's has an id of its own.
    const Same = struct {
        fn button(f: *Frame, label: []const u8) !bool {
            return widgets.button(f, @src(), .{ .x = 0, .y = 0, .w = 100, .h = 30 }, label, .{});
        }
    };
    var pressed: [2][2]bool = undefined;
    for (0..2) |frame| {
        if (frame == 1) t_ui.click(&t.ui, 10, 10);
        var f = try t.frame(200, 100, 2);
        pressed[frame][0] = try Same.button(&f, "Window");
        try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 50, .h = 50 } });
        const commands = f.list.commands.items.len;
        const nodes = f.semantics.nodes.items.len;
        const regions = f.input.?.next.items.len;
        var page = try f.beginPage(400, 300);
        try testing.expectEqual(1, f.scale);
        try testing.expectEqual(400, f.client.w);
        try testing.expectEqual(null, f.clip()); // the window's clip isn't the page's
        try testing.expectEqual(0, f.list.commands.items.len);
        try widgets.label(&f, .{ .x = 20, .y = 40, .w = 200, .h = 20 }, "Page", .{});
        pressed[frame][1] = try Same.button(&f, "Page");
        try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 10, .h = 10 } }); // left open: the page's own
        const got = try page.end();
        try testing.expectEqual(400, got.width);
        try testing.expectEqual(300, got.height);
        try testing.expect(got.commands.len > 2);
        try testing.expectEqual(2, f.scale);
        try testing.expectEqual(200, f.client.w);
        try testing.expectEqual(50, f.clip().?.w);
        try testing.expectEqual(commands, f.list.commands.items.len);
        try testing.expectEqual(nodes, f.semantics.nodes.items.len);
        try testing.expectEqual(regions, f.input.?.next.items.len);
        try testing.expect(!f.inert);
        try f.draw(.pop_clip);
        try f.end();
    }
    try testing.expectEqualSlices(bool, &.{ true, false }, &pressed[1]);
}

test "#812 review: a page's widgets are its own: the window's dialog, focus and nodes untouched; the page's dialog and toasts drawn on it, over it, nothing of them in the window" {
    const t_ui = @import("../widgets/test_ui.zig");
    const widgets = @import("../widgets/widgets.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Built = struct {
        // One call on the window and on the page: one `@src()`.
        fn dialog(f: *Frame, open: *bool) !void {
            if (try widgets.beginDialog(f, @src(), open, 120, 80, .{ .title = "Sure?" })) |d| {
                _ = try widgets.button(f, @src(), d.rect, "OK", .{});
                try d.end();
            }
        }
    };
    var window_open = true;
    var toasts: widgets.Toasts = .{};
    for (0..2) |frame| {
        if (frame == 1) t_ui.key(&t.ui, .escape);
        _ = toasts.show("Saved", .{});
        var f = try t.frame(300, 200, 1);
        _ = try widgets.button(&f, @src(), .{ .x = 0, .y = 0, .w = 100, .h = 30 }, "Window", .{});
        const button_node = f.semantics.nodes.items.len - 1;
        const button_id = f.semantics.nodes.items[button_node].id;
        const focused = f.input.?.focused;
        var page_open = true;
        var page = try f.beginPage(400, 300);
        try widgets.label(&f, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, "Page", .{});
        const base = f.list.commands.items.len;
        try Built.dialog(&f, &page_open);
        _ = try widgets.toasts(&f, @src(), &toasts);
        try f.describeBy(button_id, "from the page");
        f.focus(button_id);
        const got = try page.end();
        // Its dialog isn't the window's: the window's Escape isn't its.
        try testing.expect(page_open);
        try testing.expect(!f.escape_taken);
        var backdrop: ?usize = null;
        for (got.commands, 0..) |c, i| if (c == .rect and c.rect.color.a == 0x80 and c.rect.bounds.w == 400) {
            backdrop = i;
        };
        try testing.expect(backdrop.? >= base); // over the page's own
        try testing.expectEqual(0, f.layers.items.len);
        try testing.expectEqual(0, f.dialogs.items.len);
        try testing.expectEqual(focused, f.input.?.focused);
        try testing.expectEqualStrings("", f.semantics.nodes.items[button_node].description);
        try Built.dialog(&f, &window_open);
        try f.end();
        var traps: usize = 0;
        for (f.input.?.next.items) |r| traps += @intFromBool(r.sense.trap);
        try testing.expectEqual(@as(usize, @intFromBool(window_open)), traps); // the window's dialog's alone
        for (f.list.commands.items) |c| if (c == .rect) try testing.expect(c.rect.bounds.w != 400);
    }
    try testing.expect(!window_open); // its Escape
}

test "#812 review: a page is drawn in the light theme (its high contrast in high contrast), with motion cut and no frames asked" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]bool{ false, true }) |high| {
        var f = try t.frame(300, 200, 1);
        f.high_contrast = high;
        f.reduced_motion = false;
        f.popup_native = true;
        const theme = f.theme;
        var page = try f.beginPage(400, 300);
        const want = if (high) Theme.light.highContrast() else Theme.light;
        try testing.expectEqual(want.colors.text, f.theme.colors.text);
        try testing.expectEqual(want.colors.background, f.theme.colors.background);
        try testing.expect(f.reduceMotion());
        f.redrawIn(10);
        f.redraw = true;
        // A popup on a page is on the page, not a surface of its own.
        try testing.expect(!try f.pushPopup(.popup, .{ .key = 7, .anchor = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .width = 20, .height = 20 }));
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 1, .y = 2, .w = 3, .h = 4 }, .color = .hex(0x123456) } });
        try f.popLayer();
        try testing.expectEqual(0, f.popup_asks.items.len);
        const got = try page.end();
        try testing.expect(got.commands[got.commands.len - 1] == .rect);
        try testing.expect(f.popup_native);
        f.popup_native = false;
        try testing.expectEqual(theme, f.theme);
        try testing.expect(!f.reduceMotion());
        try testing.expectEqual(null, f.redraw_in);
        try testing.expect(!f.redraw);
        // The window's own again: its focus moves.
        const id = f.id(@src(), 0);
        f.focus(id);
        try testing.expectEqual(id, f.input.?.focused);
        try f.end();
    }
}

test "#812 review: a page given up (`cancel`, an errdefer) leaves the frame as it was: the window built after it as if it never was" {
    const t_ui = @import("../widgets/test_ui.zig");
    const widgets = @import("../widgets/widgets.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Page = struct {
        fn draw(f: *Frame) !pdf_writer.Page {
            var page = try f.beginPage(400, 300);
            errdefer page.cancel();
            try f.pushLayer(.modal);
            try f.dialogs.append(f.arena, f);
            try f.popups.append(f.arena, f);
            try f.beginNode(.{ .role = .group, .label = "Half", .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 } });
            try f.pushId(f.id(@src(), 1));
            try f.pushTheme(Theme.dark);
            try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 10, .h = 10 } });
            if (f.list.commands.items.len > 0) return error.OutOfMemory;
            return page.end();
        }
    };
    var f = try t.frame(300, 200, 2);
    const theme = f.theme;
    try testing.expectError(error.OutOfMemory, Page.draw(&f));
    try testing.expectEqual(2, f.scale);
    try testing.expectEqual(300, f.width);
    try testing.expectEqual(theme, f.theme);
    try testing.expectEqual(0, f.list.commands.items.len);
    try testing.expectEqual(0, f.layers.items.len);
    try testing.expectEqual(0, f.open_layers.items.len);
    try testing.expectEqual(0, f.semantics.nodes.items.len);
    try testing.expectEqual(0, f.semantics.open.items.len);
    try testing.expectEqual(0, f.themes.items.len);
    try testing.expectEqual(0, f.scopes.items.len);
    try testing.expectEqual(0, f.dialogs.items.len);
    try testing.expectEqual(0, f.popups.items.len);
    try testing.expect(!f.inert);
    try testing.expectEqual(null, f.clip());
    _ = try widgets.button(&f, @src(), .{ .x = 0, .y = 0, .w = 100, .h = 30 }, "Window", .{});
    try testing.expectEqual(0, f.semantics.nodes.items[0].depth);
    try f.end(); // its asserts: nothing left open
}

test "review of #997: a page whose deferred end ran out of memory is given up; the window's own flag is kept apart from the page's" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    // A style's end on the page that couldn't pop.
    var page = try f.beginPage(400, 300);
    f.out_of_memory = true;
    try testing.expectError(error.OutOfMemory, page.end());
    try testing.expect(!f.out_of_memory); // the page's, not the window's
    try testing.expectEqual(1, f.scale);
    // The window's own, set before the page, outlives a page that went well.
    f.out_of_memory = true;
    page = try f.beginPage(400, 300);
    try testing.expect(!f.out_of_memory);
    _ = try page.end();
    try testing.expect(f.out_of_memory);
    try testing.expectError(error.OutOfMemory, f.end());
}

test "review of #997: a page has transforms and cards of its own: the window's open ones neither move it nor are touched, cancelled too" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    try f.pushTransform(.translation(100, 0));
    _ = try f.beginWithin(f.id(@src(), 0), .{ .x = 0, .y = 0, .w = 50, .h = 50 });
    for (0..2) |k| {
        var page = try f.beginPage(400, 300);
        try testing.expectEqual(null, f.openTransform());
        try testing.expectEqual(0, f.withins.items.len);
        try f.pushTransform(.scaling(2, 2));
        _ = try f.beginWithin(f.id(@src(), 1), .{ .x = 0, .y = 0, .w = 10, .h = 10 });
        if (k == 0) page.cancel() else _ = try page.end();
        try testing.expectEqual(1, f.transforms.items.len);
        try testing.expectEqual(1, f.withins.items.len);
        try testing.expectEqual(@as(f32, 100), f.openTransform().?.e);
    }
    f.endWithin();
    try f.popTransform();
    try f.end();
}

test "review of #961: a page hears none of the window's events, has a dialog stack and focus group of its own; the window's untouched, cancelled too" {
    const t_ui = @import("../widgets/test_ui.zig");
    const widgets = @import("../widgets/widgets.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Page = struct {
        fn draw(f: *Frame, toasts: *widgets.Toasts, cancel: bool) !void {
            var page = try f.beginPage(400, 300);
            errdefer page.cancel();
            try testing.expectEqual(0, f.events.len); // the window's Escape isn't the page's
            try testing.expectEqual(null, f.focus_group);
            var open = true;
            if (try widgets.beginDialog(f, @src(), &open, 120, 80, .{ .title = "Page" })) |d| {
                _ = try widgets.button(f, @src(), d.rect, "OK", .{});
                try d.end();
            }
            _ = try widgets.toasts(f, @src(), toasts);
            try f.beginFocusGroup(f.id(@src(), 0), .{});
            if (cancel) {
                page.cancel();
                return;
            }
            f.endFocusGroup();
            _ = try page.end();
        }
    };
    for ([_]bool{ false, true }) |cancel| {
        var toasts: widgets.Toasts = .{};
        _ = toasts.show("Saved", .{});
        t_ui.key(&t.ui, .escape);
        var f = try t.frame(300, 200, 1);
        const events = f.events;
        try testing.expect(events.len > 0);
        // A window dialog opening this frame, a page drawn inside it.
        var open = true;
        const d = (try widgets.beginDialog(&f, @src(), &open, 200, 150, .{ .title = "Window", .key = @intFromBool(cancel) })).?;
        _ = try widgets.button(&f, @src(), d.rect, "Print", .{});
        const group = f.id(@src(), 0);
        try f.beginFocusGroup(group, .{});
        try Page.draw(&f, &toasts, cancel);
        try testing.expectEqual(1, toasts.len); // its toasts kept: no Escape heard
        try testing.expectEqual(events.ptr, f.events.ptr);
        try testing.expectEqual(group, f.focus_group.?.id);
        f.endFocusGroup();
        try testing.expectEqual(1, f.dialogs.items.len);
        try d.end();
        // The window dialog's first control focused as it opened.
        const print = for (f.semantics.nodes.items) |n| {
            if (std.mem.eql(u8, n.label, "Print")) break n.id;
        } else return error.NoNode;
        try testing.expectEqual(print, f.input.?.focused);
        try f.end();
    }
}

test "#812 review: no pages to print are refused before anything is written; a bus that can't pass files before the PDF is made" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ true, false }) |fds| {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var t: TestDesktop = try .initFds(&ui, fds);
        defer t.bus.deinit();
        var f = try ui.begin(8, 4, 1);
        try testing.expectError(error.InvalidOptions, f.printPages(null, "x", &.{}));
        var page = try f.beginPage(100, 100);
        const pages = [_]pdf_writer.Page{try page.end()};
        if (!fds) {
            // Asked before the PDF is made: no memory spent on it.
            var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
            ui.desktop.?.gpa = failing.allocator();
            defer ui.desktop.?.gpa = testing.allocator;
            try testing.expectError(error.NoPortal, f.printPages(null, "x", &pages));
        }
        try testing.expect(ui.desktop.?.canPrint() == fds);
        try testing.expectEqual(0, ui.desktop.?.opens.items.len);
        try f.end();
    }
}

test "#812: printing end to end: the dialog's answer, a page drawn at its size, the PDF as an fd, how it went" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const wire = @import("../platform/dbus/wire.zig");
    const Headless = @import("../platform/headless/Window.zig");
    const widgets = @import("../widgets/widgets.zig");
    const pdf = @import("../media/pdf/pdf.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .initFds(&ui, true);
    defer t.bus.deinit();
    const App = struct {
        t: *TestDesktop,
        keep: *std.heap.ArenaAllocator,
        frames: usize = 0,
        dialog: u32 = 0,
        job: u32 = 0,
        setup: ?PrintSetup = null,
        heard: ?Printed = null,
        text: []u8 = &.{},
        size: [2]f32 = .{ 0, 0 },

        fn respond(app: *@This(), handle: []const u8, results: []const u8) !void {
            try app.t.bus.signal(handle, "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = results });
        }

        fn answer(app: *@This(), call: wire.Message, handle: []const u8) !void {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.objectPath(handle);
            try app.t.bus.reply(call, .{ .signature = "o", .bytes = body.items });
        }

        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.print_setups) |p| if (p.id == app.dialog) {
                app.setup = try p.dupe(app.keep.allocator()); // the frame's arena goes with it
                const size = p.page_setup.pageSize();
                app.size = .{ size.width, size.height };
                var page = try f.beginPage(size.width, size.height);
                const r = p.page_setup.printable();
                try widgets.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = 24 }, "Hello", .{});
                const pages = [_]pdf_writer.Page{try page.end()};
                app.job = try f.printPages(p.token, "Doc", &pages);
                var call = try TestDesktop.test_bus.waitMessage(&app.t.bus);
                defer call.deinit(testing.allocator);
                try testing.expectEqualStrings("Print", call.message.header.fields.member.?);
                var r2 = call.message.reader();
                _ = try r2.string();
                try testing.expectEqualStrings("Doc", try r2.string());
                const fd = call.takeFd(try r2.unixFd()) orelse return error.TestNoFd;
                defer _ = std.os.linux.close(fd);
                var bytes: std.ArrayList(u8) = .empty;
                defer bytes.deinit(testing.allocator);
                var buf: [4096]u8 = undefined;
                while (true) {
                    const n = std.os.linux.read(fd, &buf, buf.len);
                    if (std.os.linux.errno(n) != .SUCCESS or n == 0) break;
                    try bytes.appendSlice(testing.allocator, buf[0..n]);
                }
                var d = try pdf.Document.open(testing.allocator, bytes.items, .{});
                defer d.deinit();
                app.text = try d.textOf(testing.allocator, 0);
                try app.answer(call.message, "/org/freedesktop/portal/desktop/request/1_1/b");
                try app.respond("/org/freedesktop/portal/desktop/request/1_1/b", &.{ 0, 0, 0, 0, 0, 0, 0, 0 });
            };
            for (f.printed) |p| if (p.id == app.job) {
                app.heard = p;
            };
            if (app.frames != 1) return;
            app.dialog = try f.print(.{ .title = "Doc" });
            var add = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            add.deinit(testing.allocator);
            var call = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            defer call.deinit(testing.allocator);
            try testing.expectEqualStrings("PreparePrint", call.message.header.fields.member.?);
            try app.answer(call.message, "/org/freedesktop/portal/desktop/request/1_1/a");
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.uint32(0);
            const dict = try w.beginArray('{');
            try w.structure();
            try w.string("token");
            try w.variant("u");
            try w.uint32(3);
            try w.endArray(dict);
            try app.respond("/org/freedesktop/portal/desktop/request/1_1/a", body.items);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000); // time for both round trips
    var keep: std.heap.ArenaAllocator = .init(testing.allocator);
    defer keep.deinit();
    var app: App = .{ .t = &t, .keep = &keep };
    defer testing.allocator.free(app.text);
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(3, app.setup.?.token);
    try testing.expectApproxEqAbs(793.7, app.size[0], 0.05); // A4: none said
    try testing.expect(std.mem.indexOf(u8, app.text, "Hello") != null);
    try testing.expectEqual(app.job, app.heard.?.id);
    try testing.expectEqual(.printed, app.heard.?.result);
}

test "#812: a print portal that never answers blocks nothing: the run ends, nothing heard" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .initFds(&ui, true);
    defer t.bus.deinit();
    const App = struct {
        frames: usize = 0,
        heard: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            app.heard += f.print_setups.len + f.printed.len;
            if (app.frames == 1) {
                _ = try f.print(.{});
                var page = try f.beginPage(100, 100);
                const pages = [_]pdf_writer.Page{try page.end()};
                _ = try f.printPages(null, "x", &pages);
            }
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{};
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(2, app.frames); // the first, then the close
    try testing.expectEqual(0, app.heard);
}

/// The portal's side of a save dialog: `call` answered with its Request,
/// then chose `uri`.
fn answerSave(t: *TestDesktop, call: @import("../platform/dbus/wire.zig").Message, uri: []const u8) !void {
    const wire = @import("../platform/dbus/wire.zig");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.objectPath("/org/freedesktop/portal/desktop/request/1_1/s");
    try t.bus.reply(call, .{ .signature = "o", .bytes = body.items });
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.uint32(0);
    const dict = try w.beginArray('{');
    try w.structure();
    try w.string("uris");
    try w.variant("as");
    const uris = try w.beginArray('s');
    try w.string(uri);
    try w.endArray(uris);
    try w.endArray(dict);
    try t.bus.signal("/org/freedesktop/portal/desktop/request/1_1/s", "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = body.items });
}

test "#813: exported as a PDF: the save dialog filtered to PDFs, \"Untitled.pdf\" suggested, the page saved where chosen" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    const widgets = @import("../widgets/widgets.zig");
    const pdf = @import("../media/pdf/pdf.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const uri = try std.fmt.allocPrint(testing.allocator, "file://{s}/my%20doc.pdf", .{dir});
    defer testing.allocator.free(uri);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    const App = struct {
        t: *TestDesktop,
        uri: []const u8,
        frames: usize = 0,
        id: u32 = 0,
        saved: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.chosen) |c| if (c.id == app.id and c.result == .chosen) {
                var page = try f.beginPage(400, 200);
                try widgets.label(f, .{ .x = 20, .y = 20, .w = 300, .h = 24 }, "Saved", .{});
                const pages = [_]pdf_writer.Page{try page.end()};
                try f.savePdf(c.paths[0], &pages, .{});
                app.saved = true;
            };
            if (app.frames != 1) return;
            const text_filter = [_]file_chooser.Filter{.{ .name = "Text", .globs = &.{"*.txt"} }};
            app.id = try f.exportPdf(.{ .title = "Export", .filters = &text_filter });
            var add = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            add.deinit(testing.allocator);
            var call = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            defer call.deinit(testing.allocator);
            try testing.expectEqualStrings("SaveFile", call.message.header.fields.member.?);
            const body = call.message.body;
            try testing.expect(std.mem.indexOf(u8, body, "Untitled.pdf") != null);
            try testing.expect(std.mem.indexOf(u8, body, "application/pdf") != null);
            try testing.expect(std.mem.indexOf(u8, body, "*.pdf").? < std.mem.indexOf(u8, body, "*.txt").?); // PDF first
            try answerSave(app.t, call.message, app.uri);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .t = &t, .uri = uri };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expect(app.saved);
    const bytes = try tmp.dir.readFileAlloc(testing.io, "my doc.pdf", testing.allocator, .limited(1 << 24));
    defer testing.allocator.free(bytes);
    var d = try pdf.Document.open(testing.allocator, bytes, .{});
    defer d.deinit();
    const text = try d.textOf(testing.allocator, 0);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Saved", text);
}

test "#813: an export keeps the app's suggested name; strings that aren't D-Bus strings refused; no saving outside run nor of no pages, nor exporting without a desktop" {
    {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var f = try ui.begin(8, 4, 1);
        try testing.expectError(error.NoPortal, f.exportPdf(.{}));
        try testing.expectError(error.NoIo, f.savePdf("/nowhere/x.pdf", &.{.{ .commands = &.{}, .width = 10, .height = 10 }}, .{}));
        try testing.expectError(error.InvalidOptions, f.savePdf("/nowhere/x.pdf", &.{}, .{})); // a PDF of no pages
        try f.end();
    }
    if (builtin.os.tag != .linux) return;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    var f = try ui.begin(8, 4, 1);
    try testing.expectError(error.InvalidOptions, f.exportPdf(.{ .title = "a\x00b" }));
    _ = try f.exportPdf(.{ .current_name = "Report.pdf" });
    var add = try TestDesktop.test_bus.waitMessage(&t.bus);
    add.deinit(testing.allocator);
    var call = try TestDesktop.test_bus.waitMessage(&t.bus);
    defer call.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, call.message.body, "Report.pdf") != null);
    try testing.expect(std.mem.indexOf(u8, call.message.body, "Untitled") == null);
    try testing.expect(std.mem.indexOf(u8, call.message.body, "*.pdf") != null);
    try f.end();
}

/// What `Frame.dropMedia` and `pasteMedia` take, best first (#883): a
/// file's name, else an image's data.
const media_drops = [_][]const u8{ drag.Drags.uri_kind, drag.Drags.png_kind, drag.Drags.jpeg_kind };

/// `Frame.openMedia`'s filter: what `zui.media` reads.
const media_filters = [_]file_chooser.Filter{.{ .name = "Pictures and documents", .globs = &media_load.globs, .mimes = &media_load.mimes }};

/// #883's pictures: two PNGs of different sizes and a JPEG.
const media_fixtures = struct {
    const png13 = @embedFile("../media/testdata/bmp/bgr24.png"); // 13 × 7
    const png16 = @embedFile("../media/testdata/ico/bmp16.png"); // 16 × 16
    const jpeg = @embedFile("../media/testdata/jpeg/g420.jpg");
};

/// What asset `name` is in a frame of its own, and its width when ready.
fn mediaState(ui: *Ui, name: []const u8) struct { tag: std.meta.Tag(Assets.Asset), w: f32, failure: ?Assets.Failure } {
    const a = ui.assets.get(name, ui.frames_begun + 1, 0);
    return .{ .tag = a, .w = if (a == .ready) a.ready.size().w else 0, .failure = if (a == .failed) a.failed else null };
}

test "#883: a picture opened through the file dialog: filtered to what media reads, the file chosen added as an asset, heard by its id" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const wire = @import("../platform/dbus/wire.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pic.png", .data = media_fixtures.png16 });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const uri = try std.fmt.allocPrint(testing.allocator, "file://{s}/pic.png", .{dir});
    defer testing.allocator.free(uri);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    const App = struct {
        t: *TestDesktop,
        uri: []const u8,
        frames: usize = 0,
        id: u32 = 0,
        heard: ?u32 = null,
        last: std.meta.Tag(Assets.Asset) = .loading,
        width: f32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.chosen) |c| app.heard = c.id;
            if (app.heard != null) {
                const a = f.asset("picked");
                app.last = a;
                if (a == .ready) app.width = a.ready.size().w;
            }
            if (app.frames != 1) return;
            app.id = try f.openMedia("picked", .{ .title = "Open Image", .multiple = true });
            var add = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            add.deinit(testing.allocator);
            var call = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            defer call.deinit(testing.allocator);
            try testing.expectEqualStrings("OpenFile", call.message.header.fields.member.?);
            // Filtered to what media reads, by MIME type and glob.
            for ([_][]const u8{ "image/png", "application/pdf", "image/svg+xml", "*.webp", "*.JPG" }) |want|
                try testing.expect(std.mem.indexOf(u8, call.message.body, want) != null);
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.objectPath("/org/freedesktop/portal/desktop/request/1_1/t");
            try app.t.bus.reply(call.message, .{ .signature = "o", .bytes = body.items });
            body.clearRetainingCapacity();
            w = .init(testing.allocator, &body);
            try w.uint32(0);
            const dict = try w.beginArray('{');
            try w.structure();
            try w.string("uris");
            try w.variant("as");
            const uris = try w.beginArray('s');
            try w.string(app.uri);
            try w.endArray(uris);
            try w.endArray(dict);
            try app.t.bus.signal("/org/freedesktop/portal/desktop/request/1_1/t", "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = body.items });
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{ .t = &t, .uri = uri };
    win.advance(1000);
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(app.id, app.heard.?);
    try testing.expectEqual(.ready, app.last);
    try testing.expectEqual(16, app.width);
    try testing.expectEqual(0, ui.assets.opens.items.len); // answered: forgotten
}

test "#883: a file dropped on a media target and an image dropped from another app become the asset; a link to no local file adds nothing" {
    // ponytail: `file:` URIs are read as POSIX paths (`open_uri.filePath`):
    // drops and pastes of files come only from Linux backends so far; tested on
    // Windows once its backend takes drops (a `C:\` path's URI).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a b.png", .data = media_fixtures.png13 });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const list = try std.fmt.allocPrint(testing.allocator, "# a comment\r\nhttps://example.org/x.png\r\nfile://{s}/a%20b.png\r\n", .{dir});
    defer testing.allocator.free(list);
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        dropped: usize = 0,
        over: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            const d = try f.dropMedia(.{ .x = 0, .y = 0, .w = 4, .h = 4 }, "dropped") orelse return;
            app.over = true;
            if (d.dropped) app.dropped += 1;
        }
    };
    var app: App = .{};
    // A file from a file manager.
    ui.addEvent(.{ .drag_enter = .{ .x = 1, .y = 1, .uris = true, .text = true } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqualStrings("text/uri-list", w.acceptedDrag().?);
    try w.dropFrom(list, 1, 1);
    while (w.nextEvent()) |e| ui.addEvent(e);
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqual(1, app.dropped);
    var s = mediaState(&ui, "dropped");
    try testing.expectEqual(.ready, s.tag);
    try testing.expectEqual(13, s.w);
    // An image from a browser: its PNG's bytes, copied.
    ui.addEvent(.{ .drag_enter = .{ .x = 1, .y = 1, .png = true, .jpeg = true } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqualStrings("image/png", w.acceptedDrag().?);
    try w.dropFrom(media_fixtures.png16, 1, 1);
    while (w.nextEvent()) |e| ui.addEvent(e);
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqual(2, app.dropped);
    s = mediaState(&ui, "dropped");
    try testing.expectEqual(.ready, s.tag);
    try testing.expectEqual(16, s.w);
    // A JPEG alone.
    ui.addEvent(.{ .drag_enter = .{ .x = 1, .y = 1, .jpeg = true } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqualStrings("image/jpeg", w.acceptedDrag().?);
    try w.dropFrom(media_fixtures.jpeg, 1, 1);
    while (w.nextEvent()) |e| ui.addEvent(e);
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    s = mediaState(&ui, "dropped");
    try testing.expectEqual(.ready, s.tag);
    try testing.expectEqual(.jpeg, ui.assets.entries.get("dropped").?.media.?.kind);
    // Text alone isn't taken; a list of links to no local file adds
    // nothing: the JPEG stays.
    ui.addEvent(.{ .drag_enter = .{ .x = 1, .y = 1, .text = true } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqual(null, w.acceptedDrag());
    ui.addEvent(.drag_leave);
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    ui.addEvent(.{ .drag_enter = .{ .x = 1, .y = 1, .uris = true } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try w.dropFrom("https://example.org/x.png\r\n", 1, 1);
    while (w.nextEvent()) |e| ui.addEvent(e);
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqual(4, app.dropped);
    try testing.expectEqual(.jpeg, ui.assets.entries.get("dropped").?.media.?.kind);
}

test "#883: an image pasted, a copied file pasted; text alone pastes nothing" {
    // ponytail: `file:` URIs are read as POSIX paths (`open_uri.filePath`):
    // drops and pastes of files come only from Linux backends so far; tested on
    // Windows once its backend takes drops (a `C:\` path's URI).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.png", .data = media_fixtures.png13 });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const list = try std.fmt.allocPrint(testing.allocator, "file://{s}/c.png\r\n", .{dir});
    defer testing.allocator.free(list);
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        pasted: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            app.pasted = try f.pasteMedia("pasted");
        }
    };
    var app: App = .{};
    _ = try w.setClipboardData(&.{ .{ .mime = formats.html, .data = "<img>" }, .{ .mime = formats.png, .data = media_fixtures.png16 } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expect(app.pasted);
    var s = mediaState(&ui, "pasted");
    try testing.expectEqual(.ready, s.tag);
    try testing.expectEqual(16, s.w);
    // A file copied in a file manager: its path, read from disk.
    _ = try w.setClipboardData(&.{ .{ .mime = "text/uri-list", .data = list }, .{ .mime = formats.text, .data = list } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expect(app.pasted);
    s = mediaState(&ui, "pasted");
    try testing.expectEqual(13, s.w);
    try testing.expect(ui.assets.entries.get("pasted").?.source == .path);
    _ = try w.setClipboardData(&.{.{ .mime = formats.text, .data = "words" }});
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expect(!app.pasted);
    try testing.expectEqual(13, mediaState(&ui, "pasted").w);
}

test "#883: a file of a type media doesn't read is refused with a message; a JPEG it can't read names its format" {
    // ponytail: `file:` URIs are read as POSIX paths (`open_uri.filePath`):
    // drops and pastes of files come only from Linux backends so far; tested on
    // Windows once its backend takes drops (a `C:\` path's URI).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "just words\n" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const list = try std.fmt.allocPrint(testing.allocator, "file://{s}/notes.txt\r\n", .{dir});
    defer testing.allocator.free(list);
    // Arithmetic coding: a JPEG zui doesn't read.
    const jpeg = try testing.allocator.dupe(u8, media_fixtures.jpeg);
    defer testing.allocator.free(jpeg);
    const sof = std.mem.indexOf(u8, jpeg, "\xff\xc0").?;
    jpeg[sof + 1] = 0xc9;
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fn build(_: *@This(), f: *Frame) !void {
            _ = try f.pasteMedia("x");
        }
    };
    var app: App = .{};
    _ = try w.setClipboardData(&.{.{ .mime = "text/uri-list", .data = list }});
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    var buf: [128]u8 = undefined;
    var s = mediaState(&ui, "x");
    try testing.expectEqual(Assets.Failure{ .err = error.Unsupported }, s.failure.?);
    try testing.expectEqualStrings("Not a picture or document that can be opened.", try std.fmt.bufPrint(&buf, "{f}", .{s.failure.?}));
    _ = try w.setClipboardData(&.{.{ .mime = formats.jpeg, .data = jpeg }});
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    s = mediaState(&ui, "x");
    try testing.expectEqual(Assets.Failure{ .err = error.Unsupported, .kind = .jpeg }, s.failure.?);
    try testing.expectEqualStrings("This JPEG can't be read: it uses a feature that isn't supported.", try std.fmt.bufPrint(&buf, "{f}", .{s.failure.?}));
    // Damaged: its format named too.
    _ = try w.setClipboardData(&.{.{ .mime = formats.png, .data = media_fixtures.png16[0..40] }});
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    s = mediaState(&ui, "x");
    try testing.expectEqualStrings("This PNG is damaged.", try std.fmt.bufPrint(&buf, "{f}", .{s.failure.?}));
}

test "#569: picking a color from a frame: the next frame offers it and hears the color" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const wire = @import("../platform/dbus/wire.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    const App = struct {
        t: *TestDesktop,
        frames: usize = 0,
        id: u32 = 0,
        can: [4]bool = undefined,
        heard: [4][]const PickedColor = undefined,
        fn build(app: *@This(), f: *Frame) !void {
            app.can[app.frames] = try f.canPickColor();
            app.heard[app.frames] = try f.arena.dupe(PickedColor, f.picked_colors);
            app.frames += 1;
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            if (app.frames == 1) {
                // The portal says its version: 2, it can pick.
                var get = try TestDesktop.test_bus.waitMessage(&app.t.bus);
                defer get.deinit(testing.allocator);
                try testing.expectEqualStrings("Get", get.message.header.fields.member.?);
                try w.variant("u");
                try w.uint32(2);
                try app.t.bus.reply(get.message, .{ .signature = "v", .bytes = body.items });
                body.clearRetainingCapacity();
                w = .init(testing.allocator, &body);
                app.id = try f.pickColor();
                var add = try TestDesktop.test_bus.waitMessage(&app.t.bus);
                add.deinit(testing.allocator);
                var call = try TestDesktop.test_bus.waitMessage(&app.t.bus);
                defer call.deinit(testing.allocator);
                try testing.expectEqualStrings("PickColor", call.message.header.fields.member.?);
                try w.objectPath("/org/freedesktop/portal/desktop/request/1_1/t");
                try app.t.bus.reply(call.message, .{ .signature = "o", .bytes = body.items });
                body.clearRetainingCapacity();
                w = .init(testing.allocator, &body);
                try w.uint32(0);
                const dict = try w.beginArray('{');
                try w.structure();
                try w.string("color");
                try w.variant("(ddd)");
                try w.structure();
                for ([_]f64{ 0, 0, 1 }) |x| try w.double(x);
                try w.endArray(dict);
                try app.t.bus.signal("/org/freedesktop/portal/desktop/request/1_1/t", "org.freedesktop.portal.Request", "Response", .{ .signature = "ua{sv}", .bytes = body.items });
            }
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{ .t = &t };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(2, app.frames); // the first, then the close
    try testing.expectEqualSlices(bool, &.{ false, true }, app.can[0..2]);
    try testing.expectEqual(0, app.heard[0].len);
    try testing.expectEqualSlices(PickedColor, &.{.{ .id = app.id, .result = .picked, .color = .hex(0x0000ff) }}, app.heard[1]);
}

test "without a desktop, no color can be picked" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(8, 4, 1);
    try testing.expect(!try f.canPickColor());
    try testing.expectError(error.NoPortal, f.pickColor());
    try testing.expectEqual(0, f.picked_colors.len);
}

/// Sends the Settings portal's `SettingChanged` for color-scheme.
fn schemeSignal(bus: anytype, scheme: u32) !void {
    const wire = @import("../platform/dbus/wire.zig");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var bw: wire.Writer = .init(testing.allocator, &buf);
    try bw.string("org.freedesktop.appearance");
    try bw.string("color-scheme");
    try bw.variant("u");
    try bw.uint32(scheme);
    try bus.signal("/org/freedesktop/portal/desktop", "org.freedesktop.portal.Settings", "SettingChanged", .{ .signature = "ssv", .bytes = buf.items });
}

test "#416: pushTheme draws with a theme until pop; pushes nest" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(10, 10, 1);
    const app = f.theme;
    try f.pushTheme(.light);
    try testing.expectEqual(Theme.light, f.theme.*);
    var mine = Theme.dark;
    mine.colors.surface = .hex(0x000000);
    try f.pushTheme(mine);
    try testing.expectEqual(mine, f.theme.*);
    f.pop();
    try testing.expectEqual(Theme.light, f.theme.*);
    f.pop();
    try testing.expectEqual(app, f.theme);
    try f.end();
}

test "#416: a style is laid over the theme in effect, a scoped one too; an empty one changes nothing" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(10, 10, 1);
    const app = f.theme;
    try f.pushStyle(.{});
    try testing.expectEqual(app, f.theme); // not even a copy
    f.pop();
    try f.pushTheme(.light);
    try f.pushStyle(.{ .colors = .{ .control = .hex(0xdce0e8) }, .padding = 4 });
    try testing.expectEqual(Theme.light.styled(.{ .colors = .{ .control = .hex(0xdce0e8) }, .padding = 4 }), f.theme.*);
    f.pop();
    f.pop();
    try f.end();
}

test "#416: a style over a theme the app set as f.theme is laid over that theme, not Ui.theme" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.theme = .light;
    var f = try ui.begin(10, 10, 1);
    f.theme = &Theme.dark; // as the widgets example's switch does
    try f.pushStyle(.{ .padding = 4 });
    try testing.expectEqual(Theme.dark.styled(.{ .padding = 4 }), f.theme.*);
    f.pop();
    try testing.expectEqual(&Theme.dark, f.theme);
    try f.pushStyle(.{ .radius = 2 }); // and again after a pop
    try testing.expectEqual(Theme.dark.styled(.{ .radius = 2 }), f.theme.*);
    f.pop();
    try f.end();
}

test "#416: in high contrast a scoped theme is drawn as its highContrast, a style laid over the theme before it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.high_contrast = true;
    var f = try ui.begin(10, 10, 1);
    try f.pushTheme(.light);
    try testing.expectEqual(Theme.light.highContrast(), f.theme.*);
    // A destructive button's red accent: still red, made to read at 7:1.
    const red: Color = .hex(0xe01b24);
    try f.pushStyle(.{ .colors = .{ .accent = red }, .radius = 10 });
    try testing.expectEqual(Theme.light.styled(.{ .colors = .{ .accent = red }, .radius = 10 }).highContrast(), f.theme.*);
    const a = f.theme.colors.accent;
    try testing.expect(a.r > a.g and a.r > a.b);
    try testing.expectEqual(.aaa, f.theme.level);
    f.pop();
    f.pop();
    try f.end();
}

test "#416: a scoped theme takes the desktop's accent while following it; a style naming the accent keeps its own" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const orange: Color = .hex(0xed5b00);
    ui.system.accent = orange;
    var f = try ui.begin(10, 10, 1);
    try f.pushTheme(.light);
    try testing.expectEqual(Theme.light.withAccent(orange), f.theme.*);
    try f.pushStyle(.{ .colors = .{ .accent = .hex(0x0b3d91) } });
    try testing.expectEqual(Color.hex(0x0b3d91), f.theme.colors.accent);
    f.pop();
    f.pop();
    try f.end();
    // The app keeps its own: so does a scoped theme.
    ui.follow_system = false;
    f = try ui.begin(10, 10, 1);
    try f.pushTheme(.light);
    try testing.expectEqual(Theme.light, f.theme.*);
    f.pop();
    try f.end();
}

test "#416: a style under its contrast minimum is warned of once, not every frame; the enclosing theme's own failures aren't" {
    testing.log_level = .err; // its warnings are expected (#606)
    if (builtin.mode != .debug) return error.SkipZigTest; // warned only in Debug builds (`enterTheme`)
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var bad = Theme.dark;
    bad.colors.text_muted = bad.colors.surface; // the app's own failure
    ui.theme = bad;
    for (0..2) |_| {
        var f = try ui.begin(10, 10, 1);
        // Text on a control this light: 1.6:1 or so.
        try f.pushStyle(.{ .colors = .{ .control = .hex(0x9a9a9a) } });
        f.pop();
        try f.end();
    }
    // Text and the accent on control: two pairs, once each (muted text,
    // the app's own failure, reads on this gray).
    try testing.expectEqual(2, ui.contrast_warned.len);
    // Another failing color is another warning.
    var f = try ui.begin(10, 10, 1);
    try f.pushStyle(.{ .colors = .{ .control = .hex(0xa0a0a0) } });
    f.pop();
    try f.end();
    try testing.expectEqual(4, ui.contrast_warned.len);
}

fn pushBoth(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var f: Frame = .{ .arena = arena.allocator(), .width = 1, .height = 1, .scale = 1, .high_contrast = true };
    const before = f.theme;
    f.pushTheme(.light) catch |e| {
        try testing.expectEqual(before, f.theme); // nothing half done
        return e;
    };
    try testing.expectEqual(Theme.light.highContrast(), f.theme.*);
    f.pushStyle(.{ .radius = 3 }) catch |e| {
        try testing.expectEqual(Theme.light.highContrast(), f.theme.*);
        return e;
    };
    f.pop();
    f.pop();
    try testing.expectEqual(before, f.theme);
}

test "#416: a push that runs out of memory leaves the theme as it was" {
    try testing.checkAllAllocationFailures(testing.allocator, pushBoth, .{});
}

test "frames carry the app's theme, dark until it picks another" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(Theme.dark.colors.background, f.theme.colors.background);
    ui.theme = .light;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(.light, f.theme.scheme);
    // A frame made by hand has one too.
    const hand: Frame = .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1 };
    try testing.expectEqual(.dark, hand.theme.scheme);
}

test "#957: an app's styles file: its theme the frames', high contrast made of it; Frame.style gives a named style, a missing one null, warned of once a name" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var set: zui_styles.Styles = .{ .arena = .init(testing.allocator), .theme = .light, .names = &.{"card"}, .styles = &.{.{ .radius = 12 }} };
    defer set.deinit();
    ui.styles = &set;
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(.light, f.theme.scheme);
    try testing.expectEqual(@as(?f32, 12), f.style("card").?.radius);
    try testing.expect(f.style("nope") == null);
    try testing.expect(f.style("nope") == null);
    try testing.expectEqual(@as(usize, if (builtin.mode == .debug) 1 else 0), ui.style_missing.len);
    f = try ui.begin(10, 10, 1);
    try testing.expect(f.style("nope") == null);
    try testing.expect(f.style("other") == null);
    try testing.expectEqual(@as(usize, if (builtin.mode == .debug) 2 else 0), ui.style_missing.len); // each name once, across frames
    // A style pushed in such a frame lays over the file's theme.
    try f.pushStyle(.{ .radius = 3 });
    try testing.expectEqual(.light, f.theme.scheme);
    f.pop();
    ui.high_contrast = true;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(set.theme.?.highContrast(), f.theme.*);
    // High contrast made of the file's theme, never the app's made last.
    ui.styles = null;
    ui.theme = .light;
    f = try ui.begin(10, 10, 1);
    var other: zui_styles.Styles = .{ .arena = .init(testing.allocator), .theme = .dark };
    defer other.deinit();
    ui.styles = &other;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(Theme.dark.highContrast(), f.theme.*);
    ui.theme = .dark;
    // A set without a theme leaves the app's; none, no styles.
    ui.high_contrast = null;
    var bare = try zui_styles.Styles.load(testing.allocator, ".{ .styles = .{ .card = .{} } }", null);
    defer bare.deinit();
    ui.styles = &bare;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(Theme.dark, f.theme.*);
    ui.styles = null;
    f = try ui.begin(10, 10, 1);
    try testing.expect(f.style("card") == null);
    // A frame made by hand has none.
    var hand: Frame = .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1 };
    try testing.expect(hand.style("card") == null);
}

test "high contrast, the desktop's: frames draw with the theme's high-contrast form, the app's theme kept" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.theme = .light;
    ui.system.contrast = .high;
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(Theme.light.highContrast(), f.theme.*);
    try testing.expectEqual(Theme.light, ui.theme);
    // The app switches theme: the next frame is that one, in high contrast.
    ui.theme = .dark;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(Theme.dark.highContrast(), f.theme.*);
    ui.system.contrast = .normal;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(Theme.dark, f.theme.*);
}

test "high contrast, the app's choice: true or false beats the desktop's, null follows it again" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.high_contrast = true;
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(.aaa, f.theme.level);
    ui.system.contrast = .high;
    ui.high_contrast = false;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(Theme.dark, f.theme.*);
    ui.high_contrast = null;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(.aaa, f.theme.level);
    // Without the app following the desktop's colors, its contrast still
    // counts: the two are separate choices.
    ui.follow_system = false;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(.aaa, f.theme.level);
}

test "the contrast audit checks the theme frames draw with: a high-contrast form under 7:1 is warned of" {
    testing.log_level = .err; // its warnings are expected (#606)
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.high_contrast = true;
    try testing.expectEqual(0, ui.auditTheme());
    // An app's theme past `highContrast` is still held to 7:1 when it
    // sets one at that level itself (no high contrast asked).
    ui.high_contrast = false;
    var mine = Theme.dark.highContrast();
    mine.colors.text_muted = .hex(0x8a8a8a); // 5.9:1 on black: AA, not AAA
    ui.theme = mine;
    try testing.expect(ui.auditTheme() > 0);
}

test "a theme that fails the contrast audit is warned about once, not every frame" {
    testing.log_level = .err; // its warnings are expected (#606)
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try testing.expectEqual(0, ui.auditTheme()); // dark reads well
    var bad: Theme = .light;
    bad.colors.text_muted = bad.colors.background;
    ui.theme = bad;
    const warned = ui.auditTheme();
    try testing.expect(warned > 0);
    try testing.expectEqual(0, ui.auditTheme()); // the same theme again
    ui.theme = .dark;
    try testing.expectEqual(0, ui.auditTheme());
    ui.theme = bad; // switched back: warned again
    try testing.expectEqual(warned, ui.auditTheme());
}

test "frames say whether the window is focused, and a change of focus redraws" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        seen: std.ArrayList(bool) = .empty,
        w: *Headless,
        fn build(app: *@This(), f: *Frame) !void {
            for (f.events) |e| if (e == .close) return;
            try app.seen.append(testing.allocator, f.focused);
            app.w.activated = false; // focus goes, with no event (as a configure)
        }
    };
    var app: App = .{ .w = &w };
    defer app.seen.deinit(testing.allocator);
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, App.build); // one run sees the change
    try testing.expectEqualSlices(bool, &.{ true, false }, app.seen.items);
}

test "a frame's title becomes the window's, sent only when it changes" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        title: []const u8,
        fn build(app: *@This(), f: *Frame) !void {
            f.title = app.title;
        }
    };
    var app: App = .{ .title = "a.txt - swala" };
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("a.txt - swala", w.title());
    try testing.expectEqual(1, w.titles_set);
    w.advance(16);
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, w.titles_set);
    app.title = "● a.txt - swala";
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("● a.txt - swala", w.title());
}

test "a frame copies to the window's clipboard and pastes from it" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        pasted: [32]u8 = undefined,
        pasted_len: ?usize = null,
        frames: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            const got = try f.paste();
            if (app.frames == 0) try testing.expectEqual(null, got); // empty at first
            app.frames += 1;
            app.pasted_len = if (got) |g| g.len else null;
            if (got) |g| @memcpy(app.pasted[0..g.len], g);
            try testing.expectEqual(Clipboard.Copied.published, try f.copy("copied"));
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("copied", w.clipboard().?);
    w.advance(16);
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("copied", app.pasted[0..app.pasted_len.?]);
}

test "a frame copies HTML with its plain text, and a paste takes the best format it asks for" {
    testing.log_level = .err; // its warnings are expected (#606)
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        frames: usize = 0,
        got: [3]?[]const u8 = @splat(null),
        fn build(app: *@This(), f: *Frame) !void {
            defer app.frames += 1;
            if (app.frames == 0) {
                try testing.expectEqual(Clipboard.Copied.published, try f.copyData(&.{
                    .{ .mime = formats.html, .data = "<b>rich</b>" },
                    .{ .mime = formats.text, .data = "rich" },
                }));
                try testing.expectEqual(Clipboard.Copied.failed, try f.copyData(&.{.{ .mime = "", .data = "x" }}));
                return;
            }
            const best = try f.pasteData(&.{ formats.png, formats.html, formats.text });
            const plain = try f.pasteData(&.{formats.text});
            const none = try f.pasteData(&.{formats.png});
            try testing.expectEqual(null, none);
            if (best) |b| {
                try testing.expectEqualStrings(formats.html, b.mime);
                try keep(&app.got[0], b.data);
            }
            if (plain) |p| try keep(&app.got[1], p.data);
        }
        fn keep(slot: *?[]const u8, data: []const u8) !void {
            if (slot.*) |old| testing.allocator.free(old);
            slot.* = try testing.allocator.dupe(u8, data);
        }
    };
    var app: App = .{};
    defer for (app.got) |g| if (g) |x| testing.allocator.free(x);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("<b>rich</b>", w.clipboardAs(formats.html).?);
    try testing.expectEqualStrings("rich", w.clipboard().?); // a bad copy changed nothing
    for (&app.got) |*g| if (g.*) |x| {
        testing.allocator.free(x);
        g.* = null;
    };
    // Held, as another app's data is read: nothing, then the paste event.
    w.holdPaste();
    w.advance(16);
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(null, app.got[0]);
    w.releasePaste();
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("<b>rich</b>", app.got[0].?);
    try testing.expectEqualStrings("rich", app.got[1].?);
}

/// A 3 × 2 image: opaque colors and one transparent pixel.
fn clipboardImage() [6]u32 {
    return .{ 0xffff0000, 0xff00ff00, 0xff0000ff, 0xff123456, 0x00000000, 0xffffffff };
}

test "an image copies as a PNG and pastes back pixel for pixel" {
    testing.log_level = .err; // its warnings are expected (#606)
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        frames: usize = 0,
        pasted: ?[6]u32 = null,
        size: [2]u32 = .{ 0, 0 },
        fn build(app: *@This(), f: *Frame) !void {
            defer app.frames += 1;
            if (app.frames == 0) {
                var px = clipboardImage();
                const b: Bitmap = .{ .pixels = &px, .width = 3, .height = 2, .stride = 3 };
                try testing.expectEqual(Clipboard.Copied.published, try f.copyImage(b));
                const empty: Bitmap = .{ .pixels = &.{}, .width = 0, .height = 0, .stride = 0 };
                try testing.expectEqual(Clipboard.Copied.failed, try f.copyImage(empty));
                return;
            }
            const img = (try f.pasteImage()) orelse return;
            app.size = .{ img.width, img.height };
            if (img.pixels.len == 6) app.pasted = img.pixels[0..6].*;
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &w, &app, App.build);
    const file = w.clipboardAs(formats.png).?;
    try testing.expectEqualStrings(media_png.signature, file[0..8]);
    w.advance(16);
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual([2]u32{ 3, 2 }, app.size);
    try testing.expectEqual(clipboardImage(), app.pasted.?);
}

test "a pasted image is decoded within its budget: a JPEG too, nothing for garbage or one too big" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        size: ?[2]u32 = null,
        fn build(app: *@This(), f: *Frame) !void {
            app.size = if (try f.pasteImage()) |img| .{ img.width, img.height } else null;
        }
    };
    var app: App = .{};
    // Not a PNG at all.
    _ = try w.setClipboardData(&.{.{ .mime = formats.png, .data = "\x89PNG but not" }});
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(null, app.size);
    // A real PNG whose header says 8192 × 8192: refused before its
    // pixels are allocated (the arena would need 256 MiB).
    var px: [1]u32 = .{0xff000000};
    const one = try png_file.encode(testing.allocator, .{ .pixels = &px, .width = 1, .height = 1, .stride = 1 });
    defer testing.allocator.free(one);
    std.mem.writeInt(u32, one[16..20], 8192, .big);
    std.mem.writeInt(u32, one[20..24], 8192, .big);
    std.mem.writeInt(u32, one[29..33], std.hash.Crc32.hash(one[12..29]), .big);
    _ = try w.setClipboardData(&.{.{ .mime = formats.png, .data = one }});
    w.advance(16);
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(null, app.size);
    // A JPEG, when there's no PNG.
    const jpg = try std.Io.Dir.cwd().readFileAlloc(testing.io, "src/ui/media/testdata/jpeg/g444.jpg", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(jpg);
    _ = try w.setClipboardData(&.{ .{ .mime = formats.jpeg, .data = jpg }, .{ .mime = formats.text, .data = "a photo" } });
    w.advance(16);
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    const want = try media_jpeg.decode(testing.allocator, jpg, .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual([2]u32{ want.width, want.height }, app.size.?);
}

test "a frame sets the primary selection and pastes from it, the clipboard left alone" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        pasted: [32]u8 = undefined,
        pasted_len: ?usize = null,
        fn build(app: *@This(), f: *Frame) !void {
            const got = try f.pastePrimary();
            app.pasted_len = if (got) |g| g.len else null;
            if (got) |g| @memcpy(app.pasted[0..g.len], g);
            try testing.expectEqual(Clipboard.Copied.published, try f.copyPrimary("selected"));
            try testing.expectEqual(null, try f.paste());
        }
    };
    var app: App = .{};
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("selected", w.primarySelection().?);
    try testing.expectEqual(null, w.clipboard());
    w.advance(16);
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("selected", app.pasted[0..app.pasted_len.?]);
}

test "a frame's text area goes to the window, only when it changes" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        area: ?Event.Area,
        fn build(app: *@This(), f: *Frame) !void {
            f.text_area = app.area;
        }
    };
    var app: App = .{ .area = .{ .x = 1, .y = 2, .w = 1, .h = 9 } };
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(app.area, w.text_area);
    try testing.expectEqual(1, w.text_areas_set);
    w.advance(16);
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, w.text_areas_set);
    app.area = null;
    w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(null, w.text_area);
}

test "copy says whether the text was published, kept in the window, or refused" {
    testing.log_level = .err; // its warnings are expected (#606)
    const Refusing = struct {
        pub fn setClipboard(_: *@This(), _: []const u8) error{BrokenPipe}!bool {
            return error.BrokenPipe;
        }
        pub fn readClipboard(_: *@This(), _: std.mem.Allocator) error{BrokenPipe}!?[]u8 {
            return null;
        }
    };
    var w: Refusing = .{};
    const c = Clipboard.of(&w).?;
    try testing.expectEqual(Clipboard.Copied.failed, try c.set(c.window, "text"));
    const LocalOnly = struct {
        pub fn setClipboard(_: *@This(), _: []const u8) error{}!bool {
            return false; // kept in the window: no other app sees it
        }
        pub fn readClipboard(_: *@This(), _: std.mem.Allocator) error{}!?[]u8 {
            return null;
        }
    };
    var local: LocalOnly = .{};
    const lc = Clipboard.of(&local).?;
    try testing.expectEqual(Clipboard.Copied.local, try lc.set(lc.window, "text"));
    // Text only: formats are refused, nothing pastes as one.
    try testing.expectEqual(null, lc.set_data);
    try testing.expectEqual(null, lc.read_data);
}

test "a backend without a primary selection has none; one that fails is logged, not returned" {
    testing.log_level = .err; // its warnings are expected (#606)
    const ClipboardOnly = struct {
        pub fn setClipboard(_: *@This(), _: []const u8) error{}!bool {
            return true;
        }
        pub fn readClipboard(_: *@This(), _: std.mem.Allocator) error{}!?[]u8 {
            return null;
        }
    };
    var only: ClipboardOnly = .{};
    try testing.expectEqual(null, Clipboard.primaryOf(&only));
    const Refusing = struct {
        pub fn setPrimary(_: *@This(), _: []const u8) error{BrokenPipe}!bool {
            return error.BrokenPipe;
        }
        pub fn readPrimary(_: *@This(), _: std.mem.Allocator) error{BrokenPipe}!?[]u8 {
            return error.BrokenPipe;
        }
    };
    var w: Refusing = .{};
    const p = Clipboard.primaryOf(&w).?;
    try testing.expectEqual(Clipboard.Copied.failed, try p.set(p.window, "text"));
    try testing.expectEqual(null, try p.read(p.window, testing.allocator));
}

/// An app that remembers what its frames looked like.
const FrameSpy = struct {
    content: DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    window: WindowFrame = .{},
    frames: usize = 0,
    closed: bool = false,
    fn build(app: *@This(), f: *Frame) !void {
        app.content = f.client;
        app.window = f.window;
        app.frames += 1;
        for (f.events) |e| if (e == .close) {
            app.closed = true;
        };
        f.title = "notes";
    }
};

fn spyFaces(ui: *Ui) !void {
    const sans = try testing.allocator.create(@import("../font/Font.zig"));
    sans.* = try .parse(@import("../font/bundled.zig").sans);
    const faces = try testing.allocator.alloc(Face, 1);
    faces[0] = .{ .font = sans, .id = try ui.glyphs.addFont(sans.*) };
    ui.faces = faces;
}

fn freeFaces(ui: *Ui) void {
    testing.allocator.destroy(@constCast(ui.faces[0].font));
    testing.allocator.free(ui.faces);
}

fn nodeLabeled(ui: *const Ui, name: []const u8) ?DrawList.Rect {
    for (ui.semantics) |n| if (std.mem.eql(u8, n.label, name)) return n.bounds;
    return null;
}

test "a window the app decorates gets zui's title bar; content starts below it" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    w.offers_decorations = false; // GNOME
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    var app: FrameSpy = .{};
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expectEqual(.client, app.window.decorations);
    try testing.expect(nodeLabeled(&ui, "Close") != null);
    const f = try ui.begin(400, 300, 1);
    const h = @import("../widgets/window.zig").titleBarHeight(&f);
    try testing.expect(h > 20 and h < 60);
    try testing.expectEqual(DrawList.Rect{ .x = 0, .y = h, .w = 400, .h = 300 - h }, app.content);
}

test "a window the system decorates: the whole window is content, no title bar" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    var app: FrameSpy = .{};
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expectEqual(.server, w.decorations);
    try testing.expectEqual(DrawList.Rect{ .x = 0, .y = 0, .w = 400, .h = 300 }, app.content);
    try testing.expectEqual(null, nodeLabeled(&ui, "Close"));
}

test "an app with its own title bar keeps the decorations and the whole window" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    ui.title_bar = .app;
    var app: FrameSpy = .{};
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expectEqual(.client, w.decorations); // asked for
    try testing.expectEqual(DrawList.Rect{ .x = 0, .y = 0, .w = 400, .h = 300 }, app.content);
    try testing.expectEqual(null, nodeLabeled(&ui, "Close"));
    // zui still resizes the window from its borders.
    w.advance(100);
    w.inject(.{ .pointer_motion = .{ .x = 1, .y = 150 } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 150 } });
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expectEqualSlices(platform_frame.Request, &.{.{ .resize = .{ .left = true } }}, w.requests());
}

test "the app's initial size and limits: the first frame has them" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    try w.setLimits(.{ .min_width = 500, .max_width = 500 });
    try w.setSize(640, 480);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    var app: FrameSpy = .{};
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expectEqual(DrawList.Rect{ .x = 0, .y = 0, .w = 500, .h = 480 }, app.content);
    try testing.expectEqual(platform_frame.Limits{ .min_width = 500, .max_width = 500 }, app.window.limits);
}

test "zui's close button closes the window: the app sees close and run returns" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    w.offers_decorations = false; // GNOME
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    var app: FrameSpy = .{};
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    const close = nodeLabeled(&ui, "Close").?;
    const x = close.x + close.w / 2;
    const y = close.y + close.h / 2;
    w.advance(100);
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expect(app.closed);
    try testing.expectEqualSlices(platform_frame.Request, &.{.close}, w.requests());
}

test "a change of window state redraws with the new state" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    w.offers_decorations = false; // GNOME
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    var app: FrameSpy = .{};
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    const frames = app.frames;
    w.state.maximized = true;
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expect(app.frames > frames);
    try testing.expect(app.window.state.maximized);
    try testing.expect(nodeLabeled(&ui, "Restore") != null);
}

test "#228: the maximize button zui draws is told to the window, none without a title bar" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    w.offers_decorations = false; // GNOME: zui's title bar
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    var app: FrameSpy = .{};
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    const b = w.maximize_button.?;
    try testing.expectEqual(nodeLabeled(&ui, "Maximize").?, b);
    w.state.fullscreen = true; // no title bar: no button
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expectEqual(@as(?DrawList.Rect, null), w.maximize_button);
}

test "fullscreen, zui's title bar goes: the whole window is content" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    w.offers_decorations = false; // GNOME
    w.state.fullscreen = true;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    var app: FrameSpy = .{};
    try ui.run(std.testing.io, &w, &app, FrameSpy.build);
    try testing.expectEqual(DrawList.Rect{ .x = 0, .y = 0, .w = 400, .h = 300 }, app.content);
    try testing.expectEqual(null, nodeLabeled(&ui, "Close"));
}

test "a frame can ask for another later: built then, not before, with the time" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        times: [8]i64 = undefined,
        n: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (app.n < app.times.len) app.times[app.n] = f.time_ms;
            app.n += 1;
            if (app.n == 1) f.redrawIn(500);
        }
    };
    var app: App = .{};
    w.advance(2000);
    try ui.run(std.testing.io, &w, &app, App.build);
    // The third is the last, for the close at the end of the time given.
    try testing.expectEqual(3, app.n);
    try testing.expectEqualSlices(i64, &.{ 0, 500, 2000 }, app.times[0..3]);
}

test "#534: a left press after a release waits for the next frame, so each frame has one click" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const click = [_]Event{
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = 1, .y = 1 } },
    };
    const key: Event = .{ .key = .{ .sym = .a, .code = 0, .pressed = true } };
    for (click ++ [_]Event{key} ++ click ++ [_]Event{key}) |e| ui.addEvent(e);
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(3, f.events.len); // the first click and the key after it
    try f.end();
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(3, f.events.len);
    try f.end();
    try testing.expectEqual(0, ui.pending.len);
    // A right or middle press doesn't end it; nor does a left press with
    // no release before it.
    for ([_]Event{
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 } },
        .{ .pointer_button = .{ .button = .right, .pressed = true, .x = 1, .y = 1 } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = 1, .y = 1 } },
        .{ .pointer_button = .{ .button = .middle, .pressed = true, .x = 1, .y = 1 } },
    }) |e| ui.addEvent(e);
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(4, f.events.len);
    try f.end();
}

test "#534: clicks before a frame: a window request from the first's frame isn't lost to the second's" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 100, 100, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fn build(_: *@This(), f: *Frame) !void {
            if ((try f.interact(f.id(@src(), 0), .{ .x = 0, .y = 0, .w = 50, .h = 50 }, .{ .click = true })).clicked) f.window_request = .maximize;
            _ = try f.interact(f.id(@src(), 1), .{ .x = 50, .y = 50, .w = 50, .h = 50 }, .{ .click = true });
        }
    };
    var app: App = .{};
    try ui.run(testing.io, &w, &app, App.build);
    for ([_]f32{ 10, 70 }) |at| {
        w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = at, .y = at } });
        w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = at, .y = at } });
    }
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqualSlices(platform_frame.Request, &.{.maximize}, w.requests());
}

test "#534: a widget focused by code in the first frame of a split keeps the focus through the next" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const click = [_]Event{
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 5, .y = 5 } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = 5, .y = 5 } },
    };
    var open = false;
    var field: Id = .none;
    for (0..4) |frame| {
        if (frame == 1) for (click ++ click) |e| ui.addEvent(e);
        var f = try ui.begin(100, 100, 1);
        // A press here opens a field, which takes the focus once built.
        if ((try f.interact(f.id(@src(), 0), .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ .click = true })).clicked and !open) {
            open = true;
            field = f.id(@src(), 1);
            _ = try f.interact(field, .{ .x = 0, .y = 50, .w = 50, .h = 20 }, .{ .focus = true });
            f.focus(field);
        } else if (open) _ = try f.interact(field, .{ .x = 0, .y = 50, .w = 50, .h = 20 }, .{ .focus = true });
        try f.end();
    }
    try testing.expectEqual(field, ui.input.focused);
}

test "two drops from other apps before a frame: each reaches the target with its own data" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        got: [8]u8 = undefined,
        got_len: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.dropTarget(.{ .x = 0, .y = 0, .w = 4, .h = 4 }, &.{"text/plain"})) |d| if (d.dropped) {
                @memcpy(app.got[app.got_len..][0..d.payload.data.len], d.payload.data);
                app.got_len += d.payload.data.len;
            };
        }
    };
    var app: App = .{};
    w.inject(.{ .drag_enter = .{ .x = 1, .y = 1, .text = true } });
    while (w.nextEvent()) |e| ui.addEvent(e);
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build); // takes text
    // Three drags dropped before the app builds a frame.
    try w.dropFrom("A", 1, 1);
    for ("BC") |c| {
        w.inject(.{ .drag_enter = .{ .x = 1, .y = 1, .text = true } });
        try w.dropFrom(&.{c}, 1, 1);
    }
    while (w.nextEvent()) |e| ui.addEvent(e);
    for (0..4) |_| _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqualStrings("ABC", app.got[0..app.got_len]);
}

test "review of #997: a drop target built through a transform takes a drop where it's drawn, at a point in its own space; none under one that can't be drawn" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 200, 60, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        t: Transform2D,
        dropped: ?Event.Point = null,
        fn build(app: *@This(), f: *Frame) !void {
            try f.pushTransform(app.t);
            if (f.dropTarget(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, &.{"text/plain"})) |d| if (d.dropped) {
                app.dropped = d.at;
            };
            try f.popTransform();
        }
    };
    for ([_]Transform2D{ .translation(100, 0), .scaling(0, 0) }) |t| {
        var app: App = .{ .t = t };
        w.inject(.{ .drag_enter = .{ .x = 110, .y = 10, .text = true } });
        while (w.nextEvent()) |e| ui.addEvent(e);
        _ = try ui.buildFrame(&w, true, 200, 60, 1, &app, App.build);
        try w.dropFrom("A", 110, 10);
        while (w.nextEvent()) |e| ui.addEvent(e);
        for (0..3) |_| _ = try ui.buildFrame(&w, true, 200, 60, 1, &app, App.build);
        if (t.a == 0) {
            try testing.expect(app.dropped == null);
        } else {
            try testing.expect(app.dropped != null);
            try testing.expectApproxEqAbs(@as(f32, 10), app.dropped.?.x, 0.01);
            try testing.expectApproxEqAbs(@as(f32, 10), app.dropped.?.y, 0.01);
        }
    }
}

test "another app's text, dropped while the target took text, isn't taken as files" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        kinds: []const []const u8 = &.{"text/plain"},
        dropped: ?[]const u8 = null,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.dropTarget(.{ .x = 0, .y = 0, .w = 4, .h = 4 }, app.kinds)) |d| if (d.dropped) {
                app.dropped = d.payload.kind;
            };
        }
    };
    var app: App = .{};
    ui.addEvent(.{ .drag_enter = .{ .x = 1, .y = 1, .text = true, .uris = true } });
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqualStrings("text/plain", w.acceptedDrag().?);
    try w.dropFrom("hello", 1, 1); // read as text
    while (w.nextEvent()) |e| ui.addEvent(e);
    app.kinds = &.{"text/uri-list"}; // the target changed meanwhile
    _ = try ui.buildFrame(&w, true, 8, 4, 1, &app, App.build);
    try testing.expectEqual(null, app.dropped);
}

test "single instance: the first launch owns the name; a second's files and URIs of the app's scheme reach the next frame, once, and its token the window" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Connection = @import("../platform/dbus/Connection.zig");
    const wire = @import("../platform/dbus/wire.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    for (0..2) |_| { // AddMatch and ReadAll: no settings portal here
        var m = try test_bus.waitMessage(&bus);
        defer m.deinit(testing.allocator);
        try bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
    }
    // The bus gives the name (on a thread: singleInstance waits for it).
    const Owner = struct {
        fn answer(b: *Connection) void {
            var m = test_bus.waitMessage(b) catch return;
            defer m.deinit(testing.allocator);
            var body: [4]u8 = undefined;
            std.mem.writeInt(u32, &body, 1, .little);
            b.reply(m.message, .{ .signature = "u", .bytes = &body }) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, Owner.answer, .{&bus});
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    ui.url_schemes = &.{ "com.example.App", "not-reverse-dns" };
    try testing.expectEqual(.first, try ui.singleInstance(&env, "org.example.App", &.{}));
    thread.join();

    const App = struct {
        bus: *Connection,
        frames: usize = 0,
        heard: [4]usize = @splat(0),
        file: [32]u8 = undefined,
        uri: [32]u8 = undefined,
        fn build(app: *@This(), f: *Frame) !void {
            if (app.frames < app.heard.len) app.heard[app.frames] = f.activations.len;
            if (f.activations.len > 0) {
                try testing.expectEqual(2, f.activations[0].files.len);
                @memcpy(app.file[0..f.activations[0].files[0].len], f.activations[0].files[0]);
                @memcpy(app.uri[0..f.activations[0].files[1].len], f.activations[0].files[1]);
            }
            app.frames += 1;
            if (app.frames != 1) return;
            // Another launch opens a file.
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try application.writeOpen(&w, &.{ "file:///tmp/notes.txt", "com.example.App:/cb?state=s", "not-reverse-dns:/x" }, "tok");
            _ = try app.bus.call(.{ .path = "/org/example/App", .interface = application.interface, .member = "Open" }, .{ .signature = "asa{sv}", .bytes = body.items });
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    var app: App = .{ .bus = &bus };
    win.advance(100); // time for a second frame, shown
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(0, app.heard[0]);
    try testing.expectEqual(1, app.heard[1]);
    for (app.heard[2..@min(app.frames, app.heard.len)]) |n| try testing.expectEqual(0, n); // once
    try testing.expectEqualStrings("/tmp/notes.txt", app.file[0..14]);
    try testing.expectEqualStrings("com.example.app:/cb?state=s", app.uri[0..27]);
    try testing.expectEqualStrings("tok", win.activationToken().?);
    var reply = try test_bus.waitMessage(&bus);
    defer reply.deinit(testing.allocator);
    try testing.expectEqual(.method_return, reply.message.header.kind);
}

/// A desktop on one end of a socket pair, the test's bus on the other,
/// its AddMatch and ReadAll answered (no settings portal).
const TestDesktop = struct {
    const Connection = @import("../platform/dbus/Connection.zig");
    const test_bus = @import("../platform/dbus/test_bus.zig");
    bus: Connection,

    fn init(ui: *Ui) !TestDesktop {
        return initFds(ui, false);
    }

    /// As `init`; `fds`: whether fds may be passed.
    fn initFds(ui: *Ui, fds: bool) !TestDesktop {
        const linux = std.os.linux;
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
        ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = fds, .guid = @splat('0') });
        var t: TestDesktop = .{ .bus = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = fds, .guid = @splat('0') } };
        errdefer t.bus.deinit();
        for (0..2) |_| {
            var m = try test_bus.waitMessage(&t.bus);
            defer m.deinit(testing.allocator);
            try t.bus.replyError(m.message, "org.freedesktop.DBus.Error.ServiceUnknown", "none");
        }
        return t;
    }

    /// Another launch calls `Open` with a file and `token`.
    fn open(t: *TestDesktop, token: []const u8) !void {
        const wire = @import("../platform/dbus/wire.zig");
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try application.writeOpen(&w, &.{"file:///tmp/notes.txt"}, token);
        _ = try t.bus.call(.{ .path = "/org/example/App", .interface = application.interface, .member = "Open" }, .{ .signature = "asa{sv}", .bytes = body.items });
    }

    /// An `Open` with both an xdg-activation token and an X11 startup id.
    fn openWith(t: *TestDesktop, data: application.PlatformData) !void {
        const wire = @import("../platform/dbus/wire.zig");
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try application.writeOpenWith(&w, &.{"file:///tmp/notes.txt"}, data);
        _ = try t.bus.call(.{ .path = "/org/example/App", .interface = application.interface, .member = "Open" }, .{ .signature = "asa{sv}", .bytes = body.items });
    }
};

test "review of #487: a hidden window comes to the front with another launch's token" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    ui.desktop.?.app_path_len = @intCast(application.objectPath("org.example.App", &ui.desktop.?.app_path_buf).len);
    const App = struct {
        t: *TestDesktop,
        frames: usize = 0,
        fn build(app: *@This(), _: *Frame) !void {
            app.frames += 1;
            if (app.frames == 1) try app.t.open("tok");
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.frame_ms = 1000; // minimized: no frame callback while it runs
    win.advance(500);
    var app: App = .{ .t = &t };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqualStrings("tok", win.activationToken() orelse "");
}

test "#564: another launch's token activates the window the app names, else the first still open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    ui.desktop.?.app_path_len = @intCast(application.objectPath("org.example.App", &ui.desktop.?.app_path_buf).len);
    const App = struct {
        t: *TestDesktop,
        frames: usize = 0,
        token: []const u8 = "tok",
        fn build(app: *@This(), f: *Frame) !void {
            if (f.window_id != .main) return;
            app.frames += 1;
            if (app.frames == 1) try app.t.open(app.token);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    ui.activation_window = other;
    win.advance(500);
    var app: App = .{ .t = &t };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqualStrings("tok", ui.platformWindow(Headless, other).?.activationToken() orelse "");
    try testing.expectEqual(null, win.activationToken());
}

test "#931: another launch's startup id beside its token reaches the window the app names, which picks between them" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    ui.desktop.?.app_path_len = @intCast(application.objectPath("org.example.App", &ui.desktop.?.app_path_buf).len);
    const App = struct {
        t: *TestDesktop,
        frames: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.window_id != .main) return;
            app.frames += 1;
            if (app.frames == 1) try app.t.openWith(.{ .token = "xdg-tok", .startup_id = "launcher-2_TIME9" });
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    ui.activation_window = other;
    win.advance(500);
    var app: App = .{ .t = &t };
    try ui.run(std.testing.io, &win, &app, App.build);
    const to = ui.platformWindow(Headless, other).?;
    try testing.expectEqualStrings("xdg-tok", to.activationToken() orelse "");
    try testing.expectEqualStrings("launcher-2_TIME9", to.startupId() orelse "");
    try testing.expectEqual(null, win.activationToken());
}

test "review of #487: a token that comes with input reaches the window" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    ui.desktop.?.app_path_len = @intCast(application.objectPath("org.example.App", &ui.desktop.?.app_path_buf).len);
    const App = struct {
        t: *TestDesktop,
        win: *Headless,
        frames: usize = 0,
        heard: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.heard += f.activations.len;
            app.frames += 1;
            if (app.frames != 1) return;
            try app.t.open("tok");
            app.win.inject(.{ .key = .{ .sym = .f, .code = 0, .pressed = true } });
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(100);
    var app: App = .{ .t = &t, .win = &win };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expectEqual(1, app.heard); // once
    try testing.expectEqualStrings("tok", win.activationToken() orelse "");
}

test "review of #487: a frame that hears a notification's action shows what it changed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    const App = struct {
        t: *TestDesktop,
        frames: usize = 0,
        white: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            // Drawn before the action below changes it.
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = if (app.white) Color.hex(0xffffff) else Color.hex(0x000000) } });
            if (f.notification_actions.len > 0) app.white = true;
            app.frames += 1;
            if (app.frames != 1) return;
            const wire = @import("../platform/dbus/wire.zig");
            try f.notify(.{ .id = "build-done", .title = "zui test", .buttons = &.{.{ .label = "Open", .action = "open" }} });
            var add = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            add.deinit(testing.allocator);
            var call = try TestDesktop.test_bus.waitMessage(&app.t.bus);
            defer call.deinit(testing.allocator);
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(testing.allocator);
            var w: wire.Writer = .init(testing.allocator, &body);
            try w.uint32(3);
            try app.t.bus.reply(call.message, .{ .signature = "u", .bytes = body.items });
            body.clearRetainingCapacity();
            w = .init(testing.allocator, &body);
            try w.uint32(3);
            try w.string("open");
            try app.t.bus.signal("/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActionInvoked", .{ .signature = "us", .bytes = body.items });
        }
    };
    var win: Headless = try .open(testing.allocator, 4, 4, 1);
    defer win.close();
    win.advance(100);
    var app: App = .{ .t = &t };
    try ui.run(std.testing.io, &win, &app, App.build);
    try testing.expect(app.white);
    try testing.expectEqual(0xffffffff, win.bitmap().pixels[0]);
}

test "review of #487: output the bus hasn't taken yet: the loop comes back to send it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    // The bus stops reading: calls wait in the desktop's out buffer.
    const d = &ui.desktop.?;
    while (!d.conn.wantsWrite()) _ = try d.call("org.example.Nothing", "Pad", .{});
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    test_waits = 0;
    try ui.run(std.testing.io, &win, &ui, struct {
        fn build(_: *Ui, _: *Frame) !void {}
    }.build);
    // Not one wait to the end: a try every `retry_ms`.
    try testing.expect(test_waits >= 1000 / Bridge.retry_ms / 2);
}

test "single instance without a session bus: an instance of its own, no activations" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", "/nonexistent-zui-test");
    try env.put("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent-zui-test/bus");
    try testing.expectEqual(.first, try ui.singleInstance(&env, "org.example.App", &.{"a.txt"}));
    const f = try ui.begin(8, 4, 1);
    try testing.expectEqual(0, f.activations.len);
}

/// An app that asks before closing: the first close it hears it refuses
/// (a "save changes?" dialog would show), the next it takes.
const CloseAsker = struct {
    asked: u32 = 0,
    frames: u32 = 0,
    fn build(app: *@This(), f: *Frame) !void {
        app.frames += 1;
        if (f.close_requested) {
            app.asked += 1;
            if (app.asked == 2) f.closeWindow();
        }
        // The "save changes?" dialog, once asked: a white window.
        const shade = if (app.asked > 0) Color.hex(0xffffff) else Color.hex(0x000000);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = shade } });
    }
};

test "confirm_close: a close is asked, the window stays; asked again and answered, run returns" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.confirm_close = true;
    var app: CloseAsker = .{};
    w.advance(1000);
    w.inject(.close);
    try ui.run(std.testing.io, &w, &app, CloseAsker.build);
    // Refused: the loop ran to the end of the time given, which isn't a
    // close the app is asked about.
    try testing.expectEqual(1, app.asked);
    try testing.expectEqual(1000, w.clock);
    try testing.expectEqual(0xffffffff, w.bitmap().get(1, 1)); // the dialog shown
    w.advance(1000);
    w.inject(.close); // a second close arrives as the first did
    try ui.run(std.testing.io, &w, &app, CloseAsker.build);
    try testing.expectEqual(2, app.asked);
    try testing.expect(w.clock < 2000); // returned at the app's word
}

test "without confirm_close a close ends run, as before" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: CloseAsker = .{};
    w.advance(1000);
    w.inject(.close);
    try ui.run(std.testing.io, &w, &app, CloseAsker.build);
    try testing.expectEqual(1, app.asked); // heard in the last frame
    try testing.expect(w.clock < 1000);
}

test "closeWindow ends run without a close asked (a Quit menu item)" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const Quit = struct {
        fn build(_: *@This(), f: *Frame) !void {
            f.closeWindow();
        }
    };
    var app: Quit = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Quit.build);
    try testing.expect(w.clock < 1000);
}

test "confirm_close: zui's close button asks the app the same way" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    w.offers_decorations = false; // GNOME
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try spyFaces(&ui);
    defer freeFaces(&ui);
    ui.confirm_close = true;
    var app: CloseAsker = .{};
    try ui.run(std.testing.io, &w, &app, CloseAsker.build);
    const close = nodeLabeled(&ui, "Close").?;
    const x = close.x + close.w / 2;
    const y = close.y + close.h / 2;
    w.advance(1000);
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
    try ui.run(std.testing.io, &w, &app, CloseAsker.build);
    try testing.expectEqual(1, app.asked);
    try testing.expectEqual(1000, w.clock); // still open at the end
    try testing.expectEqualSlices(platform_frame.Request, &.{.close}, w.requests());
}

test "animate: a frame is asked for while a value moves, none once it's there" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const key = Id.of(.none, @src(), 0);
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(0, try f.animate(key, 0, .linear(100)));
    try testing.expect(!f.redraw); // the first frame snaps
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(0, try f.animate(key, 10, .linear(100)));
    try testing.expect(f.redraw);
    ui.clock_ms = 50;
    f = try ui.begin(10, 10, 1);
    try testing.expectApproxEqAbs(5, try f.animate(key, 10, .linear(100)), 1e-4);
    try testing.expect(f.redraw);
    ui.clock_ms = 100;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(10, try f.animate(key, 10, .linear(100)));
    try testing.expect(!f.redraw);
}

test "animate under run: frames come while it moves, then the window idles" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        frames: usize = 0,
        last: f32 = -1,
        last_ms: i64 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            // Moves to 100 from the second frame on, over 200 ms.
            const v = try f.animate(f.id(@src(), 0), if (app.frames > 1) 100 else 0, .eased(200, .ease_in_out));
            if (v != app.last) app.last_ms = f.time_ms;
            app.last = v;
            if (app.frames == 1) f.redrawIn(10);
            // Something visible, so each frame is shown and paced.
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = v / 25, .h = 4 }, .color = .hex(0xffffff) } });
        }
    };
    var app: App = .{};
    w.advance(10_000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(100, app.last);
    // Frames paced by the window (16 ms) while it moved, ~13 of them;
    // then nothing until the window's time ran out (the closing frame).
    try testing.expect(app.frames > 10 and app.frames < 20);
    try testing.expect(app.last_ms >= 210 and app.last_ms <= 240);
}

test "animateFrom: the first frame starts at from and moves; later frames as animate" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const key = Id.of(.none, @src(), 0);
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(0, try f.animateFrom(key, 0, 1, .linear(100)));
    try testing.expect(f.redraw);
    ui.clock_ms = 50;
    f = try ui.begin(10, 10, 1);
    try testing.expectApproxEqAbs(0.5, try f.animateFrom(key, 0, 1, .linear(100)), 1e-4);
    ui.clock_ms = 100;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(1, try f.animateFrom(key, 0, 1, .linear(100)));
    try testing.expect(!f.redraw);
    // Not asked for a frame: dropped, so it starts over when asked again.
    f = try ui.begin(10, 10, 1);
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(0, try f.animateFrom(key, 0, 1, .linear(100)));
    // Reduced motion: there at once.
    ui.reduced_motion = true;
    f = try ui.begin(10, 10, 1);
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(1, try f.animateFrom(key, 0, 1, .linear(100)));
    try testing.expect(!f.redraw);
}

test "reduced motion, the app's choice: animate gives the target at once and asks no frame" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.reduced_motion = true;
    const key = Id.of(.none, @src(), 0);
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(0, try f.animate(key, 0, .linear(100)));
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(10, try f.animate(key, 10, .linear(100)));
    try testing.expect(!f.redraw);
    try testing.expect(f.reduceMotion());
}

test "reduced motion, the desktop's: a move under way snaps on the next frame" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const key = Id.of(.none, @src(), 0);
    var f = try ui.begin(10, 10, 1);
    _ = try f.animate(key, 0, .linear(100));
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(0, try f.animate(key, 10, .linear(100)));
    try testing.expect(f.redraw); // moving
    // The user turns animations off halfway (as `run` writes it from the
    // portal's SettingChanged).
    ui.clock_ms = 50;
    ui.system.animations = false;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(10, try f.animate(key, 10, .linear(100)));
    try testing.expect(!f.redraw);
    // And stays there when motion comes back: nothing left to play.
    ui.system.animations = null;
    ui.clock_ms = 60;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(10, try f.animate(key, 10, .linear(100)));
    try testing.expect(!f.redraw);
}

test "reduced motion: the app's false beats the desktop's true" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.system.reduced_motion = true;
    ui.reduced_motion = false;
    const key = Id.of(.none, @src(), 0);
    var f = try ui.begin(10, 10, 1);
    try testing.expect(!f.reduceMotion());
    _ = try f.animate(key, 0, .linear(100));
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(0, try f.animate(key, 10, .linear(100)));
    try testing.expect(f.redraw);
    ui.reduced_motion = null; // follow the desktop again
    f = try ui.begin(10, 10, 1);
    try testing.expect(f.reduceMotion());
}

/// Test app for several windows: the main one black with a white column
/// per click on the other's button; the other white.
const TwoWindows = struct {
    other: ?WindowId = null,
    frames: [2]u32 = .{ 0, 0 },
    clicks: [2]u32 = .{ 0, 0 },
    closes: [2]u32 = .{ 0, 0 },
    focused: ?WindowId = .main,
    /// Answer a close of the other window (with `confirm_close`).
    close_other: bool = false,

    fn build(app: *TwoWindows, f: *Frame) !void {
        const k: usize = if (f.window_id == .main) 0 else 1;
        app.frames[k] += 1;
        app.focused = f.focused_window;
        for (f.events) |e| if (e == .close) {
            app.closes[k] += 1;
        };
        if (f.close_requested and k == 1 and app.close_other) f.closeWindow();
        // The same widget in both windows: the same id, each window's own.
        const button = f.id(@src(), 0);
        const i = try f.interact(button, .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .{ .click = true });
        if (i.clicked) app.clicks[k] += 1;
        const shade = if (k == 0) Color.hex(0x000000) else Color.hex(0xffffff);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = shade } });
        if (k == 0) {
            const n: f32 = @floatFromInt(app.clicks[1]);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = n, .h = f.height }, .color = Color.hex(0xffffff) } });
        }
    }
};

fn clickAt(w: anytype, x: f32, y: f32) void {
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
}

test "#230: a second window: its own frames, buffer, title and input; a click there redraws the main one" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const other = try ui.openWindow(.{ .title = "Settings", .width = 6, .height = 3 });
    try testing.expect(other != .main);
    try testing.expect(ui.windows.isOpen(other));
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    const o = ui.platformWindow(Headless, other).?;
    try testing.expect(app.frames[0] > 0 and app.frames[1] > 0);
    try testing.expectEqualStrings("Settings", o.title());
    try testing.expectEqual(6, o.width);
    try testing.expectEqual(0xffffffff, o.bitmap().get(5, 2));
    try testing.expectEqual(0xff000000, w.bitmap().get(0, 0));

    clickAt(o, 1, 1);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    // The click went to the other window's button, not the main one's
    // (same id, each window's own state).
    try testing.expectEqual([2]u32{ 0, 1 }, app.clicks);
    // What it changed shows in the main window.
    try testing.expectEqual(0xffffffff, w.bitmap().get(0, 3));
    try testing.expectEqual(0xff000000, w.bitmap().get(1, 0));
    // Each window drew into its own buffer.
    try testing.expect(o.presented > 0 and w.presented > 0);
}

test "#807: a layer surface opens as asked, its strings copied; where none can be made it doesn't open" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    var name: [5]u8 = "panel".*;
    const panel = try ui.openWindow(.{ .title = "Panel", .layer = .{
        .anchor = .{ .top = true, .left = true, .right = true },
        .height = 3,
        .exclusive_zone = 3,
        .namespace = &name,
        .output = "DP-1",
        .keyboard = .exclusive,
    } });
    name = "xxxxx".*; // copied when asked
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    const o = ui.platformWindow(Headless, panel).?;
    const l = o.layer.?;
    try testing.expectEqualStrings("panel", l.namespace);
    try testing.expectEqualStrings("DP-1", l.output.?);
    try testing.expectEqual(3, l.exclusive_zone);
    try testing.expectEqual(8, o.width); // stretched across, as the first
    try testing.expectEqual(3, o.height);
    try testing.expect(app.frames[1] > 0);

    // Where layer shell isn't (GNOME): not opened; nor one asked wrongly.
    var g: Headless = try .open(testing.allocator, 8, 4, 1);
    defer g.close();
    g.layer_shell = false;
    var ui2 = Ui.init(testing.allocator);
    defer ui2.deinit();
    var app2: TwoWindows = .{};
    const none = try ui2.openWindow(.{ .layer = .{ .width = 4, .height = 4 } });
    const bad = try ui2.openWindow(.{ .layer = .{ .height = 4 } });
    g.advance(1000);
    try ui2.run(std.testing.io, &g, &app2, TwoWindows.build);
    try testing.expect(!ui2.windows.isOpen(none));
    try testing.expect(!ui2.windows.isOpen(bad));
}

test "#807: review: a long namespace is cut on a character, not emptied" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const pre: [63]u8 = @splat('a');
    const name = pre ++ "é" ++ "bcd";
    const id = try ui.openWindow(.{ .layer = .{ .width = 4, .height = 2, .namespace = name } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqualStrings(&pre, ui.platformWindow(Headless, id).?.layer.?.namespace);
    try testing.expect(!ui.platformWindow(Headless, id).?.activated); // no focus promised
}

test "#807: the compositor ending a layer surface closes that window alone" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const osd = try ui.openWindow(.{ .layer = .{ .layer = .overlay, .width = 4, .height = 2 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expect(ui.windows.isOpen(osd));
    ui.confirm_close = true; // ended by the compositor: closes all the same
    ui.platformWindow(Headless, osd).?.endLayer();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expect(!ui.windows.isOpen(osd));
    try testing.expect(ui.windows.isOpen(.main));
}

const LockApp = struct {
    ask: ?bool = null,
    state: LockState = .none,
    lock_frames: u32 = 0,
    lock_ids: [4]WindowId = undefined,
    lock_len: usize = 0,
    close_tried: bool = false,

    const LockState = platform_frame.LockState;

    fn build(app: *LockApp, f: *Frame) anyerror!void {
        if (f.isLockSurface()) {
            app.lock_frames += 1;
            if (app.close_tried) {
                f.closeWindow(); // refused: not the app's to close
                f.window_request = .close;
            }
            for (app.lock_ids[0..app.lock_len]) |x| if (x == f.window_id) return;
            app.lock_ids[app.lock_len] = f.window_id;
            app.lock_len += 1;
            return;
        }
        if (f.window_id != .main) return;
        app.state = f.lockState();
        if (app.ask) |want| {
            if (want) f.lockSession() else f.unlockSession();
            app.ask = null;
        }
        if (app.close_tried) f.closeWindowOf(app.lock_ids[0]);
    }
};

test "#808: a frame locks the session: a lock surface an output, built by the app; unlocked, they close; the app can't close one" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    w.lock_outputs = 2;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: LockApp = .{ .ask = true };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.locked, app.state);
    try testing.expectEqual(2, app.lock_len);
    try testing.expect(app.lock_frames >= 2);
    const first = ui.platformWindow(Headless, app.lock_ids[0]).?;
    try testing.expectEqual(8, first.width);
    // The app trying to close one: it stays.
    app.close_tried = true;
    const built = app.lock_frames;
    first.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 } }); // a frame of its own
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expect(app.lock_frames > built);
    try testing.expect(ui.windows.isOpen(app.lock_ids[0]));
    app.close_tried = false;
    app.ask = false;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.none, app.state);
    try testing.expect(!ui.windows.isOpen(app.lock_ids[0]));
    try testing.expect(!ui.windows.isOpen(app.lock_ids[1]));
    try testing.expect(ui.windows.isOpen(.main));
}

test "#808: where the session can't be locked, or the compositor ends the lock, the state is none and no surface stays" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    w.session_lock = false;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: LockApp = .{ .ask = true };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.none, app.state);
    try testing.expectEqual(0, app.lock_len);
    // Offered, locked, then ended by the compositor.
    w.session_lock = true;
    app.ask = true;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.locked, app.state);
    try testing.expectEqual(1, app.lock_len);
    ui.confirm_close = true; // an ended lock surface closes all the same
    w.finishLock();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.none, app.state);
    try testing.expect(!ui.windows.isOpen(app.lock_ids[0]));
    // Refused: none, no surface.
    w.lock_refuse = true;
    app.ask = true;
    app.lock_len = 0;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.none, app.state);
    try testing.expectEqual(0, app.lock_len);
}

test "#808: review of #938: a lock asked of a backend without session lock is dropped, not asked every turn" {
    const NoLock = struct { x: u8 = 0 };
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var w: NoLock = .{};
    for ([_]bool{ true, false }) |want| {
        ui.windows.lock_ask = want;
        try testing.expect(!try ui.syncLock(&w));
        try testing.expectEqual(null, ui.windows.lock_ask);
    }
}

test "#808: the compositor's locked coming in a turn of its own: the app's frames see it" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    w.lock_later = true;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: LockApp = .{ .ask = true };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.locking, app.state);
    w.answerLock();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.locked, app.state);
}

/// An app of layer or lock surfaces alone (#925): what each window's
/// frames heard, by its place among `ids`.
const Surfaces = struct {
    ids: [4]WindowId = undefined,
    len: usize = 0,
    main: u32 = 0,
    frames: [4]u32 = @splat(0),
    posts: [4]u32 = @splat(0),
    keys: [4]u32 = @splat(0),
    clicks: [4]u32 = @splat(0),
    main_open: ?bool = null,
    state: platform_frame.LockState = .none,
    unlock: bool = false,
    /// A Quit shared by every window: closes the main one.
    quit: bool = false,

    fn build(app: *Surfaces, f: *Frame) !void {
        if (f.window_id == .main) {
            app.main += 1;
            return;
        }
        const k = for (app.ids[0..app.len], 0..) |x, i| {
            if (x == f.window_id) break i;
        } else blk: {
            app.ids[app.len] = f.window_id;
            app.len += 1;
            break :blk app.len - 1;
        };
        app.frames[k] += 1;
        app.posts[k] += @intCast(f.posts.len);
        app.main_open = f.windowOpen(.main);
        for (f.events) |e| if (e == .key) {
            app.keys[k] += 1;
        };
        const i = try f.interact(f.id(@src(), 0), .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .{ .click = true });
        if (i.clicked) app.clicks[k] += 1;
        if (f.isLockSurface()) {
            app.state = f.lockState();
            if (app.unlock) f.unlockSession();
        }
        if (app.quit) f.closeWindowOf(.main);
    }

    fn at(app: *const Surfaces, id: WindowId) usize {
        for (app.ids[0..app.len], 0..) |x, i| if (x == id) return i;
        unreachable;
    }
};

test "#925: layer surfaces asked before run with no main window: the main one never built; they hear what's no window's; run returns as the last ends" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .connect(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: Surfaces = .{};
    const a = try ui.openWindow(.{ .layer = .{ .width = 6, .height = 2 } });
    const b = try ui.openWindow(.{ .layer = .{ .width = 4, .height = 4 } });
    try ui.post(.{ .kind = 1, .value = 1 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expectEqual(0, app.main);
    try testing.expectEqual(0, w.presented);
    try testing.expectEqual(false, app.main_open.?);
    try testing.expect(app.frames[app.at(a)] > 0 and app.frames[app.at(b)] > 0);
    try testing.expectEqual(1, app.posts[app.at(a)]); // the first open hears it
    try testing.expectEqual(0, app.posts[app.at(b)]);
    // A key and a click in one turn, on the first.
    const pa = ui.platformWindow(Headless, a).?;
    pa.inject(.{ .key = .{ .code = 30, .pressed = true } });
    clickAt(pa, 1, 1);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expectEqual(1, app.keys[app.at(a)]);
    try testing.expectEqual(1, app.clicks[app.at(a)]);
    try testing.expectEqual(0, app.main);
    // The first ended: the second hears; then it ends, and run returns.
    pa.endLayer();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expect(!ui.windows.isOpen(a));
    try ui.post(.{ .kind = 1, .value = 2 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expectEqual(1, app.posts[app.at(b)]);
    ui.platformWindow(Headless, b).?.endLayer();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expect(!ui.windows.isOpen(b));
    try testing.expect(!w.ended); // returned for that, not the time
    try testing.expectEqual(0, app.main);
}

test "#925: nothing asked before run with no main window: run returns after its first turn" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .connect(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: Surfaces = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expect(!w.ended);
    try testing.expectEqual(0, app.main);
    // A layer that can't be made: the same.
    w.layer_shell = false;
    _ = try ui.openWindow(.{ .layer = .{ .width = 6, .height = 2 } });
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expect(!w.ended);
    try testing.expectEqual(0, app.main + app.len);
}

test "#925: Ui.lockSession before run with no main window: a lock surface an output; unlocked, run returns; refused, at once" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .connect(testing.allocator, 8, 4, 1);
    defer w.close();
    w.lock_outputs = 2;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: Surfaces = .{};
    ui.lockSession();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expectEqual(2, app.len);
    try testing.expectEqual(.locked, app.state);
    try testing.expectEqual(0, app.main);
    app.unlock = true;
    clickAt(ui.platformWindow(Headless, app.ids[0]).?, 1, 1);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expectEqual(0, ui.windows.open.items.len);
    try testing.expectEqual(.none, ui.windows.lock_state);
    try testing.expect(!w.ended);

    // Refused: nothing open, run returns at once.
    var r: Headless = try .connect(testing.allocator, 8, 4, 1);
    defer r.close();
    r.lock_refuse = true;
    var ui2 = Ui.init(testing.allocator);
    defer ui2.deinit();
    var app2: Surfaces = .{};
    ui2.lockSession();
    r.advance(1000);
    try ui2.run(std.testing.io, &r, &app2, Surfaces.build);
    try testing.expect(!r.ended);
    try testing.expectEqual(0, app2.len + app2.main);
}

test "#925: closing the main window that isn't there, from a layer's or a lock surface's frame, ends nothing" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .connect(testing.allocator, 8, 4, 1);
    defer w.close();
    w.lock_outputs = 1;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: Surfaces = .{ .quit = true };
    const a = try ui.openWindow(.{ .layer = .{ .width = 6, .height = 2 } });
    ui.lockSession();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expect(w.ended); // ran its time out: the layer and the lock stay
    try testing.expect(ui.windows.isOpen(a));
    try testing.expectEqual(.locked, ui.windows.lock_state);
    try testing.expectEqual(0, app.main);
    // Unlocked and the layer ended: now run returns.
    app.unlock = true;
    ui.platformWindow(Headless, a).?.endLayer();
    clickAt(ui.platformWindow(Headless, app.ids[1]).?, 1, 1);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expectEqual(0, ui.windows.open.items.len);
    try testing.expectEqual(.none, ui.windows.lock_state);
    try testing.expect(!w.ended);
}

test "#925: a lock with no output yet keeps run going; locking, then an output: its surface built" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .connect(testing.allocator, 8, 4, 1);
    defer w.close();
    w.lock_outputs = 0;
    w.lock_later = true;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: Surfaces = .{};
    ui.lockSession();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expect(w.ended); // waited the time out
    try testing.expectEqual(.locking, ui.windows.lock_state);
    w.lock_outputs = 1;
    w.answerLock();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try testing.expectEqual(1, app.len);
    try testing.expectEqual(.locked, app.state);
    try testing.expectEqual(0, app.main);
}

/// The windows `accessibleViews` gives screen readers, by id, the main
/// one where `main_at` puts it (0) or left out.
fn expectAccessibleOrder(ui: *const Ui, want: []const WindowId) !void {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var others: [Bridge.max_windows]Bridge.View = undefined;
    const v = ui.accessibleViews(true, &others);
    var got: [Bridge.max_windows + 1]WindowId = undefined;
    var n: usize = 0;
    for (v.others, 0..) |o, i| {
        if (v.main_at == @as(u32, @intCast(i))) {
            got[n] = .main;
            n += 1;
        }
        got[n] = @fromBackingInt(o.window);
        n += 1;
    }
    if (v.main_at) |m| if (m >= v.others.len) {
        got[n] = .main;
        n += 1;
    };
    try testing.expectEqualSlices(WindowId, want, got[0..n]);
}

test "#926: locking and locked, screen readers see the lock surfaces first, the focused one first of all; unlocked, the app's order" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    w.lock_outputs = 2;
    w.lock_later = true;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const settings = try ui.openWindow(.{ .title = "Settings", .width = 6, .height = 3 });
    var app: LockApp = .{ .ask = true };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.locking, ui.windows.lock_state);
    try testing.expectEqual(2, app.lock_len);
    const a = app.lock_ids[0];
    const b = app.lock_ids[1];
    // Locking: the compositor may send the keyboard to them already.
    try expectAccessibleOrder(&ui, &.{ a, b, .main, settings });
    w.answerLock();
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.locked, ui.windows.lock_state);
    try expectAccessibleOrder(&ui, &.{ a, b, .main, settings });
    // The keyboard on the second: it first.
    ui.platformWindow(Headless, b).?.activated = true;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try expectAccessibleOrder(&ui, &.{ b, a, .main, settings });
    // Unlocked: the order is back.
    app.ask = false;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, LockApp.build);
    try testing.expectEqual(.none, ui.windows.lock_state);
    try expectAccessibleOrder(&ui, &.{ .main, settings });
}

test "#926: the main window gone, or never there (#925), isn't one screen readers see" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .connect(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: Surfaces = .{};
    const a = try ui.openWindow(.{ .layer = .{ .width = 6, .height = 2 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Surfaces.build);
    try expectAccessibleOrder(&ui, &.{a});
    // The main window retired (#563): the same.
    var m: Headless = try .open(testing.allocator, 8, 4, 1);
    defer m.close();
    var ui2 = Ui.init(testing.allocator);
    defer ui2.deinit();
    var two: TwoWindows = .{};
    const other = try ui2.openWindow(.{ .width = 6, .height = 3 });
    m.advance(1000);
    try ui2.run(std.testing.io, &m, &two, TwoWindows.build);
    try expectAccessibleOrder(&ui2, &.{ .main, other });
    m.inject(.close);
    m.advance(1000);
    try ui2.run(std.testing.io, &m, &two, TwoWindows.build);
    try testing.expect(m.retired);
    try expectAccessibleOrder(&ui2, &.{other});
}

test "#686: a window opened with a parent is its dialog, modal when asked" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const prefs = try ui.openWindow(.{ .title = "Preferences", .width = 6, .height = 3, .parent = .main, .modal = true });
    const free = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    const p = ui.platformWindow(Headless, prefs).?;
    try testing.expectEqual(&w, p.dialog_of.?);
    try testing.expect(p.modal);
    try testing.expectEqual(null, ui.platformWindow(Headless, free).?.dialog_of);
    // Another window's dialog.
    const sub = try ui.openWindow(.{ .width = 4, .height = 4, .parent = prefs });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    const s = ui.platformWindow(Headless, sub).?;
    try testing.expectEqual(p, s.dialog_of.?);
    try testing.expect(!s.modal);
}

test "review of #705: a modal dialog window keeps input from its parent until it closes; a non-modal one doesn't" {
    const Headless = @import("../platform/headless/Window.zig");
    for ([_]bool{ true, false }) |modal| {
        var w: Headless = try .open(testing.allocator, 8, 4, 1);
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var app: TwoWindows = .{};
        const dlg = try ui.openWindow(.{ .width = 4, .height = 4, .parent = .main, .modal = modal });
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, TwoWindows.build);
        // A click and a key on the parent while the dialog is open.
        clickAt(&w, 1, 1);
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, TwoWindows.build);
        try testing.expectEqual(@as(u32, if (modal) 0 else 1), app.clicks[0]);
        // The dialog itself still takes its own.
        clickAt(ui.platformWindow(Headless, dlg).?, 1, 1);
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, TwoWindows.build);
        try testing.expectEqual(1, app.clicks[1]);
        // Closed: the parent takes clicks again.
        ui.platformWindow(Headless, dlg).?.inject(.close);
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, TwoWindows.build);
        try testing.expect(!ui.windows.isOpen(dlg));
        clickAt(&w, 1, 1);
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, TwoWindows.build);
        try testing.expectEqual(@as(u32, if (modal) 1 else 2), app.clicks[0]);
    }
}

test "#459: a finger whose lift a modal dialog swallowed doesn't keep later taps from clicking" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    w.inject(.{ .touch = .{ .id = 0, .phase = .down, .x = 1, .y = 1 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    // A modal dialog opens; the finger lifts on its parent: dropped.
    const dlg = try ui.openWindow(.{ .width = 4, .height = 4, .parent = .main, .modal = true });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    w.inject(.{ .touch = .{ .id = 0, .phase = .up, .x = 1, .y = 1 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    ui.platformWindow(Headless, dlg).?.inject(.close);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    // Another finger's tap clicks.
    w.inject(.{ .touch = .{ .id = 5, .phase = .down, .x = 1, .y = 1 } });
    w.inject(.{ .touch = .{ .id = 5, .phase = .up, .x = 1, .y = 1 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual(1, app.clicks[0]);
}

test "a fling going on when a modal dialog opens over its window stops there" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 100, 100, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        scrolls: u32 = 0,
        leaves: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.window_id == .main) for (f.events) |e| switch (e) {
                .scroll => app.scrolls += 1,
                .pointer_leave => app.leaves += 1,
                else => {},
            };
        }
    };
    var app: App = .{};
    // A drag up 50 px in 50 ms, lifted moving: a fling.
    w.inject(.{ .touch = .{ .id = 1, .phase = .down, .x = 50, .y = 80, .time = 100 } });
    for (1..6) |k| w.inject(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 80 - 10 * @as(f32, @floatFromInt(k)), .time = 100 + 10 * @as(u32, @intCast(k)) } });
    w.inject(.{ .touch = .{ .id = 1, .phase = .up, .x = 50, .y = 30, .time = 150 } });
    w.advance(40);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(ui.touches.flinging());
    _ = try ui.openWindow(.{ .width = 4, .height = 4, .parent = .main, .modal = true });
    w.advance(20);
    try ui.run(std.testing.io, &w, &app, App.build);
    const at_open = app.scrolls;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(!ui.touches.flinging());
    try testing.expectEqual(at_open, app.scrolls);
    // The finger's pointer left, as a fling that ends leaves.
    try testing.expectEqual(1, app.leaves);
}

test "a press held as a modal dialog opens over its window lets go: its release can't come" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 1, .y = 1 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expect(ui.input.active != .none);
    _ = try ui.openWindow(.{ .width = 4, .height = 4, .parent = .main, .modal = true });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 1, .y = 1 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual(Id.none, ui.input.active);
    try testing.expectEqual(0, app.clicks[0]);
}

test "a fling stops when the mouse takes the pointer, or reduced motion comes on" {
    for ([_]bool{ false, true }) |by_motion| {
        const Headless = @import("../platform/headless/Window.zig");
        var w: Headless = try .open(testing.allocator, 100, 100, 1);
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        const App = struct {
            scrolls: u32 = 0,
            fn build(app: *@This(), f: *Frame) !void {
                for (f.events) |e| if (e == .scroll) {
                    app.scrolls += 1;
                };
            }
        };
        var app: App = .{};
        w.inject(.{ .touch = .{ .id = 1, .phase = .down, .x = 50, .y = 80, .time = 100 } });
        for (1..6) |k| w.inject(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 80 - 10 * @as(f32, @floatFromInt(k)), .time = 100 + 10 * @as(u32, @intCast(k)) } });
        w.inject(.{ .touch = .{ .id = 1, .phase = .up, .x = 50, .y = 30, .time = 150 } });
        w.advance(40);
        try ui.run(std.testing.io, &w, &app, App.build);
        try testing.expect(ui.touches.flinging());
        if (by_motion) w.inject(.{ .pointer_motion = .{ .x = 5, .y = 5 } }) else ui.reduced_motion = true;
        w.advance(20);
        try ui.run(std.testing.io, &w, &app, App.build);
        const then = app.scrolls;
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, App.build);
        try testing.expect(!ui.touches.flinging());
        try testing.expectEqual(then, app.scrolls);
    }
}

test "a finger held when the mouse or a pen takes the pointer is let go: its later moves scroll nothing, its lift leaves nothing" {
    for ([_]bool{ false, true }) |by_pen| {
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        ui.addEvent(.{ .touch = .{ .id = 1, .phase = .down, .x = 50, .y = 80, .time = 100 } });
        ui.addEvent(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 40, .time = 110 } });
        while (ui.pending.pop()) |_| {}
        if (by_pen) ui.addEvent(.{ .pen = .{ .tool = .pen, .phase = .motion, .x = 5, .y = 5 } }) else ui.addEvent(.{ .pointer_motion = .{ .x = 5, .y = 5 } });
        while (ui.pending.pop()) |_| {}
        ui.addEvent(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 10, .time = 120 } });
        ui.addEvent(.{ .touch = .{ .id = 1, .phase = .up, .x = 50, .y = 10, .time = 400 } });
        try testing.expectEqual(0, ui.pending.len);
    }
}

test "the mouse leaving while a finger has the pointer leaves the finger's: its drag still scrolls" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.addEvent(.{ .touch = .{ .id = 1, .phase = .down, .x = 50, .y = 80, .time = 100 } });
    ui.addEvent(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 40, .time = 110 } });
    while (ui.pending.pop()) |_| {}
    ui.addEvent(.pointer_leave); // a mouse unplugged mid-drag
    try testing.expectEqual(0, ui.pending.len);
    try testing.expect(ui.touches.active());
    ui.addEvent(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 10, .time = 120 } });
    var scrolled = false;
    while (ui.pending.pop()) |e| scrolled = scrolled or e == .scroll;
    try testing.expect(scrolled);
}

test "a fling steps only when a frame can take the step: none pile up in the queue to outlive a cancel" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 100, 100, 1);
    defer w.close();
    w.frame_ms = 300; // frames far apart: the fling's turns come between them
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        most: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            var n: usize = 0;
            for (f.events) |e| n += @intFromBool(e == .scroll);
            app.most = @max(app.most, n);
            // Something that changes: each frame is presented, and the
            // next waits for its callback.
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = @floatFromInt(f.serial % 50 + 1), .h = 1 }, .color = .hex(0xffffff) } });
        }
    };
    var app: App = .{};
    w.inject(.{ .touch = .{ .id = 1, .phase = .down, .x = 50, .y = 80, .time = 100 } });
    for (1..6) |k| w.inject(.{ .touch = .{ .id = 1, .phase = .motion, .x = 50, .y = 80 - 10 * @as(f32, @floatFromInt(k)), .time = 100 + 10 * @as(u32, @intCast(k)) } });
    w.inject(.{ .touch = .{ .id = 1, .phase = .up, .x = 50, .y = 30, .time = 150 } });
    w.advance(40);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(ui.touches.flinging());
    app.most = 0; // the drag's own scrolls came together
    w.advance(100); // a frame, then 100 ms when none can draw
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, app.most);
}

test "#230: closing the other window closes it alone; the main one runs on" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    const o = ui.platformWindow(Headless, other).?;
    o.inject(.close);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual([2]u32{ 2, 1 }, app.closes); // the other's last frame heard it; the main one, each run's end of time
    try testing.expectEqual(2000, w.clock); // the main window ran to the end of its time
    try testing.expect(!ui.windows.isOpen(other));
    try testing.expectEqual(null, ui.platformWindow(Headless, other));
    try testing.expectEqual(0, w.others.items.len); // the platform window too
}

test "#563: the main window closed while another is open: run goes on with the other; its close ends run" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.inject(.close); // the user closes the main window
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual(1, app.closes[0]);
    try testing.expect(ui.windows.isOpen(other));
    try testing.expect(w.retired); // its surface gone, the connection kept
    try testing.expect(app.frames[1] > 0);
    // The other still takes input; the main one isn't built again.
    const main_frames = app.frames[0];
    const o = ui.platformWindow(Headless, other).?;
    clickAt(o, 1, 1);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual(1, app.clicks[1]);
    try testing.expectEqual(main_frames, app.frames[0]);
    // The last window closed: run ends at once, its time not run out.
    o.inject(.close);
    w.advance(1000);
    const before = w.clock;
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expect(!ui.windows.isOpen(other));
    try testing.expect(w.clock < before + 1000);
}

test "review of #719: a window opened by the last one as it closes opens; run goes on with it" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        second: ?WindowId = null,
        third: ?WindowId = null,
        third_frames: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.window_id == .main) {
                // The only window: a replacement, then closed.
                if (app.second == null) app.second = try f.openWindow(.{ .width = 4, .height = 4 });
                f.closeWindow();
            } else if (f.window_id == app.second.?) {
                // The last open: the same again.
                if (app.third == null) app.third = try f.openWindow(.{ .width = 4, .height = 4 });
                f.closeWindow();
            } else app.third_frames += 1;
        }
    };
    var app: App = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(w.retired);
    try testing.expect(!ui.windows.isOpen(app.second.?));
    try testing.expect(ui.windows.isOpen(app.third.?));
    try testing.expect(app.third_frames > 0);
}

test "review of #719: a frame the main window asked for before it closed doesn't keep run turning" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fn build(_: *@This(), f: *Frame) !void {
            if (f.window_id != .main) return;
            f.redrawIn(500); // a frame asked for, still to come
            if (f.timers.len > 0) f.closeWindow(); // closed before it
        }
    };
    var app: App = .{};
    _ = try ui.sources.addTimer(100, false);
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build); // returns: its time ran out
    try testing.expect(w.retired);
    try testing.expect(w.clock >= 1000);
}

test "#563: once the main window closed, posts are heard by a window still open" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        heard: [2]u32 = .{ 0, 0 },
        fn build(app: *@This(), f: *Frame) !void {
            const k: usize = if (f.window_id == .main) 0 else 1;
            app.heard[k] += @intCast(f.posts.len);
        }
    };
    var app: App = .{};
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.inject(.close);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try ui.post(.{ .kind = 1, .value = 7 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual([2]u32{ 0, 1 }, app.heard);
}

test "#564: Frame.raiseWindow raises the window named, the main one or another" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        other: WindowId = .main,
        frames: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.window_id != .main) return;
            app.frames += 1;
            if (app.frames == 1) {
                f.raiseWindow(app.other);
                f.raiseWindow(app.other); // twice in a frame: once
            }
            if (app.frames == 2) f.raiseWindow(.main);
        }
    };
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    var app: App = .{ .other = other };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(app.frames >= 2);
    try testing.expectEqual(1, ui.platformWindow(Headless, other).?.raises);
    try testing.expectEqual(1, w.raises);
}

test "#1040: a launch token asked in a frame is heard in a later one, by its id; none where the platform makes none" {
    const Headless = @import("../platform/headless/Window.zig");
    inline for (.{ false, true }) |refuse| {
        var w: Headless = try .open(testing.allocator, 8, 4, 1);
        defer w.close();
        w.launch_refuse = refuse;
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        const App = struct {
            asked: ?u32 = null,
            heard: u32 = 0,
            token: [64]u8 = undefined,
            token_len: usize = 0,
            none: bool = false,
            env: []const u8 = "",
            fn build(app: *@This(), f: *Frame) !void {
                if (app.asked == null) app.asked = f.launchToken();
                for (f.launch_tokens) |t| {
                    try testing.expectEqual(app.asked.?, t.request);
                    app.heard += 1;
                    if (t.token) |tok| {
                        @memcpy(app.token[0..tok.len], tok.text());
                        app.token_len = tok.len;
                        app.env = tok.kind.env();
                    } else app.none = true;
                }
            }
        };
        var app: App = .{};
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, App.build);
        try testing.expectEqual(1, app.heard);
        if (refuse) {
            try testing.expect(app.none);
        } else {
            try testing.expectEqualStrings("headless-token-1", app.token[0..app.token_len]);
            try testing.expectEqualStrings("XDG_ACTIVATION_TOKEN", app.env);
        }
    }
}

test "#1040 review: a token asked from a timer's frame, the drawing the same, is heard before the window closes" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    _ = try ui.sources.addTimer(50, false);
    const App = struct {
        asked: ?u32 = null,
        heard: bool = false,
        fn build(app: *@This(), f: *Frame) !void {
            // Nothing else asks a frame: no redraw, no change drawn.
            if (f.timers.len > 0) app.asked = f.launchToken();
            for (f.launch_tokens) |t| if (t.request == app.asked) {
                app.heard = true;
            };
        }
    };
    var app: App = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(app.asked != null);
    try testing.expect(app.heard);
}

test "#1040 review: a launch token is refused while those asked, sent and waiting fill the answers' room" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    for (0..5) |k| _ = ui.windows.launch_answers.push(.{ .request = @intCast(k + 100), .token = null });
    ui.windows.launch_inflight = 2;
    ui.hold_events = true; // the answers stay waiting for this frame
    var f = try ui.begin(20, 10, 1);
    try testing.expect(f.launchToken() != null);
    try testing.expectEqual(null, f.launchToken());
    try f.end();
}

test "review of #719: a window raised in the frame that opens it is raised once it opens" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        other: ?WindowId = null,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.window_id != .main or app.other != null) return;
            app.other = try f.openWindow(.{ .width = 4, .height = 4 });
            f.raiseWindow(app.other.?);
            f.raiseWindow(app.other.?); // once
        }
    };
    var app: App = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, ui.platformWindow(Headless, app.other.?).?.raises);
}

test "review of #650: a closed window's rankings go with it" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        const Labels = struct {
            pub fn label(_: @This(), k: usize) ?[]const u8 {
                return (&[_][]const u8{ "open", "save" })[k];
            }
        };
        fn build(_: *@This(), f: *Frame) !void {
            if (f.window_id != .main) _ = try f.rank(f.id(@src(), 0), "o", 2, Labels{});
        }
    };
    var app: App = .{};
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(1, ui.ranks.count());
    ui.platformWindow(Headless, other).?.inject(.close);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(!ui.windows.isOpen(other));
    try testing.expectEqual(0, ui.ranks.count());
}

test "#230: confirm_close asks each window's frame; the other closes at its answer" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.confirm_close = true;
    var app: TwoWindows = .{};
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    ui.platformWindow(Headless, other).?.inject(.close);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual(1, app.closes[1]);
    try testing.expect(ui.windows.isOpen(other)); // refused: it stays
    app.close_other = true;
    ui.platformWindow(Headless, other).?.inject(.close);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expect(!ui.windows.isOpen(other));
    try testing.expectEqual(3000, w.clock); // the main window stayed
}

test "#230: a frame opens a window, another frame closes it; ids aren't reused" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const Opener = struct {
        opened: ?WindowId = null,
        close: bool = false,
        seen: u32 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (f.window_id != .main) {
                app.seen += 1;
                return;
            }
            if (app.opened == null) {
                app.opened = try f.openWindow(.{ .title = "About", .width = 2, .height = 2 });
                try testing.expect(f.windowOpen(app.opened.?));
            }
            if (app.close) f.closeWindowOf(app.opened.?);
        }
    };
    var app: Opener = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Opener.build);
    try testing.expect(app.seen > 0);
    try testing.expect(ui.platformWindow(Headless, app.opened.?) != null);
    app.close = true;
    w.inject(.pointer_leave); // a frame of the main window
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Opener.build);
    try testing.expect(!ui.windows.isOpen(app.opened.?));
    try testing.expectEqual(0, w.others.items.len);
    const next = try ui.openWindow(.{});
    try testing.expect(next != app.opened.?);
}

test "#230: frames know which window has the focus" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual(WindowId.main, app.focused.?);
    w.activated = false;
    ui.platformWindow(Headless, other).?.activated = true;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual(other, app.focused.?);
}

test "#230: at most Windows.max other windows; a window asked for and closed never opens" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var ids: [Windows.max]WindowId = undefined;
    for (&ids) |*id| id.* = try ui.openWindow(.{ .title = "x" });
    try testing.expectError(error.TooManyWindows, ui.openWindow(.{}));
    ui.windows.close(ids[0]);
    try testing.expect(!ui.windows.isOpen(ids[0]));
    _ = try ui.openWindow(.{});
}

fn openOutOfMemory(gpa: std.mem.Allocator) !void {
    var ui = Ui.init(gpa);
    defer ui.deinit();
    _ = try ui.openWindow(.{ .title = "Settings" });
    _ = try ui.openWindow(.{ .title = "About" });
}

test "#230: asking for windows out of memory leaves nothing behind" {
    try testing.checkAllAllocationFailures(testing.allocator, openOutOfMemory, .{});
}

test "#230: the Ui may be freed after the window it ran on, its other windows with it" {
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit(); // runs last: the other window outlived its first
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var app: TwoWindows = .{};
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
}

test "#230: a window getting the focus back sends its text area again: input methods follow the focus" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const Caret = struct {
        fn build(_: *@This(), f: *Frame) !void {
            f.text_area = .{ .x = 1, .y = 1, .w = 1, .h = 2 };
        }
    };
    var app: Caret = .{};
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Caret.build);
    const o = ui.platformWindow(Headless, other).?;
    try testing.expectEqual(1, o.text_areas_set);
    o.activated = false;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Caret.build);
    o.activated = true;
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, Caret.build);
    try testing.expectEqual(2, o.text_areas_set); // the same area, sent again
    try testing.expectEqual(1, w.text_areas_set); // the main one kept its focus
}

test "#230: input to both windows in one turn: each frame hears its own window's, the shared state both" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    clickAt(&w, 1, 1);
    w.inject(.{ .key = .{ .sym = .a, .code = 30, .pressed = true } });
    clickAt(ui.platformWindow(Headless, other).?, 1, 1);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual([2]u32{ 1, 1 }, app.clicks);
    // The main window drew the other's click too (after its own turn).
    try testing.expectEqual(0xffffffff, w.bitmap().get(0, 3));
}

fn openQueuedOutOfMemory(gpa: std.mem.Allocator) !void {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(gpa, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(gpa);
    defer ui.deinit();
    _ = try ui.openWindow(.{ .title = "Settings", .limits = .{ .min_width = 2 } });
    _ = try ui.openWindow(.{ .title = "About" });
    try ui.openQueued(&w);
    try testing.expectEqual(2, ui.windows.open.items.len);
}

test "#230: opening the windows asked for, out of memory anywhere, leaves nothing behind" {
    try testing.checkAllAllocationFailures(testing.allocator, openQueuedOutOfMemory, .{});
}

/// A `Local` of a fixture zone: `Europe_Paris` from the tz tests.
fn testParis() !time.local.Local {
    return .{ .zone = try time.Zone.parseTzif(testing.allocator, "Europe/Paris", @embedFile("../time/testdata/zoneinfo/Europe_Paris")) };
}

/// Nanoseconds since 1970 of `date` at `hour`:`minute` UTC.
fn testUtcNs(date: time.PlainDate, hour: i64, minute: i64) i96 {
    return (@as(i96, date.epochDays()) * 86_400 + hour * 3600 + minute * 60) * std.time.ns_per_s;
}

test "#572: Frame.today follows the headless window's wall clock in the local zone, UTC until one is loaded" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    // 9 December 2026, 22:30 UTC: 23:30 in Paris.
    w.wall_ns = testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 22, 30);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.local_zone = try testParis();
    const App = struct {
        days: [8]time.PlainDate = undefined,
        n: usize = 0,
        zone_id: []const u8 = "",
        fn build(app: *@This(), f: *Frame) !void {
            if (app.n < app.days.len) {
                app.days[app.n] = f.today();
                app.n += 1;
            }
            app.zone_id = f.zone().id();
            // A frame every 20 minutes.
            f.redrawIn(20 * 60 * 1000);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{};
    w.advance(45 * 60 * 1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("Europe/Paris", app.zone_id);
    try testing.expect(app.n >= 3);
    try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 12, .day = 9 }, app.days[0]);
    try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 12, .day = 10 }, app.days[app.n - 1]);

    // No zone: UTC, still the 9th at 23:15 UTC.
    var ui2 = Ui.init(testing.allocator);
    defer ui2.deinit();
    var w2: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w2.close();
    w2.wall_ns = w.wall_ns;
    var app2: App = .{};
    w2.advance(45 * 60 * 1000);
    try ui2.run(std.testing.io, &w2, &app2, App.build);
    try testing.expectEqualStrings("UTC", app2.zone_id);
    try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 12, .day = 9 }, app2.days[app2.n - 1]);
}

test "#572: Frame.nextLocalMidnight: the next day's first instant, after the gap where midnight is skipped" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.local_zone = try testParis();
    // 28 March 2026 in Paris (clocks go forward on the 29th at 02:00):
    // midnight is 23:00 UTC, an hour ahead.
    ui.wall = .{ .ns = testUtcNs(.{ .year = 2026, .month = 3, .day = 28 }, 12, 0) };
    var f = try ui.begin(4, 4, 1);
    try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 3, .day = 28 }, f.today());
    try testing.expectEqual(testUtcNs(.{ .year = 2026, .month = 3, .day = 28 }, 23, 0), f.nextLocalMidnight().ns);
    try f.end();
    // A zone whose clocks skip midnight (DST from 00:00, as Brazil's
    // did): the 4th of October 2026 starts at 01:00 local, 03:00 UTC.
    ui.local_zone.?.deinit(testing.allocator);
    ui.local_zone = .{ .zone = try time.Zone.parsePosix("<-03>3<-02>,M10.1.0/0,M2.3.0/0") };
    ui.wall = .{ .ns = testUtcNs(.{ .year = 2026, .month = 10, .day = 3 }, 15, 0) };
    f = try ui.begin(4, 4, 1);
    try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 10, .day = 3 }, f.today());
    try testing.expectEqual(testUtcNs(.{ .year = 2026, .month = 10, .day = 4 }, 3, 0), f.nextLocalMidnight().ns);
    try f.end();
    // Clocks go forward at 23:30 on Sunday 4 October 2026, to 00:30 on
    // the 5th: the 5th starts at 00:30 local (02:30 UTC), Temporal's
    // start of day, not 00:00 moved forward by the gap (01:00).
    ui.local_zone.?.deinit(testing.allocator);
    ui.local_zone = .{ .zone = try time.Zone.parsePosix("<-03>3<-02>,M10.1.0/23:30,M2.3.0/0") };
    ui.wall = .{ .ns = testUtcNs(.{ .year = 2026, .month = 10, .day = 4 }, 15, 0) };
    f = try ui.begin(4, 4, 1);
    try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 10, .day = 4 }, f.today());
    try testing.expectEqual(testUtcNs(.{ .year = 2026, .month = 10, .day = 5 }, 2, 30), f.nextLocalMidnight().ns);
    try f.end();
    // At the end of the range: the last instant.
    ui.wall = time.Instant.max;
    f = try ui.begin(4, 4, 1);
    try testing.expectEqual(time.Instant.max, f.nextLocalMidnight());
    try f.end();
}

test "review of #589: nextLocalMidnight is tomorrow's midnight even when tomorrow's noon is skipped" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    // Clocks jump a whole day forward at 10:00 on Sunday 4 October
    // 2026: its midnight is there, its noon isn't.
    ui.local_zone = .{ .zone = try time.Zone.parsePosix("AAA0BBB-24,M10.1.0/10,M11.1.0/10") };
    ui.wall = .{ .ns = testUtcNs(.{ .year = 2026, .month = 10, .day = 3 }, 12, 0) };
    var f = try ui.begin(4, 4, 1);
    try testing.expectEqual(testUtcNs(.{ .year = 2026, .month = 10, .day = 4 }, 0, 0), f.nextLocalMidnight().ns);
    try f.end();
}

test "#572: run reads the local zone from the window's environment when the app hasn't" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    // The tz tests' fixtures as the zoneinfo tree.
    try env.put("TZDIR", "src/ui/time/testdata/zoneinfo");
    try env.put("TZ", "Europe_Paris");
    w.zone_env = &env;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        zone_id: []const u8 = "",
        fn build(app: *@This(), f: *Frame) !void {
            app.zone_id = f.zone().id();
        }
    };
    var app: App = .{};
    w.advance(10);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("Europe_Paris", app.zone_id);
    // Read once: the app's own (`loadLocalZone`) is kept.
    try env.put("TZ", "EST5EDT,M3.2.0,M11.1.0");
    try ui.loadLocalZone(&env);
    try env.put("TZ", "UTC0");
    w.advance(10);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqualStrings("EST5EDT,M3.2.0,M11.1.0", app.zone_id);
}

test "#440: a frame's direction: the app's, else its locale's, else left to right" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(10, 10, 1);
    try testing.expectEqual(.ltr, f.direction);
    ui.locale = locales.parse("ar_EG.UTF-8");
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(.rtl, f.direction);
    ui.direction = .ltr;
    f = try ui.begin(10, 10, 1);
    try testing.expectEqual(.ltr, f.direction);
    try f.end();
}

test "#440: run reads the locale from the window's environment when the app hasn't" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("LANG", "he_IL.UTF-8");
    w.zone_env = &env;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        dir: locales.Direction = .ltr,
        fn build(app: *@This(), f: *Frame) !void {
            app.dir = f.direction;
        }
    };
    var app: App = .{};
    w.advance(10);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(.rtl, app.dir);
    // The app's own is kept.
    ui.locale = locales.parse("en_US");
    w.advance(10);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(.ltr, app.dir);
}

test "#572: loadLocalZone reads TZ for the frames' zone, again when called again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TZ", "EST5EDT,M3.2.0,M11.1.0");
    try ui.loadLocalZone(&env);
    // The environment's text may go: the zone keeps its own.
    try env.put("TZ", "<+0530>-5:30");
    var f = try ui.begin(4, 4, 1);
    try testing.expectEqualStrings("EST5EDT,M3.2.0,M11.1.0", f.zone().id());
    try f.end();
    try ui.loadLocalZone(&env);
    f = try ui.begin(4, 4, 1);
    try testing.expectEqualStrings("<+0530>-5:30", f.zone().id());
    try testing.expectEqual(19800, f.zone().offsetAt(.{ .ns = 0 }));
    try f.end();
}

test "#594: Frame.redrawAt: a frame when the wall clock reaches the time, by the frame clock or the wall set past it" {
    const Headless = @import("../platform/headless/Window.zig");
    const App = struct {
        w: *Headless,
        days: [8]time.PlainDate = undefined,
        clocks: [8]i64 = undefined,
        n: usize = 0,
        /// Where the wall is set in the first frame; null: left alone.
        set_to: ?i96 = null,
        fn build(app: *@This(), f: *Frame) !void {
            if (app.n < app.days.len) {
                app.days[app.n] = f.today();
                app.clocks[app.n] = f.time_ms;
                app.n += 1;
            }
            // Only the next midnight: no frame clock asked.
            f.redrawAt(f.nextLocalMidnight());
            if (app.n == 1) if (app.set_to) |at| app.w.setWall(at);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    // 23:59 UTC: a frame at midnight, a minute of frame clock on.
    {
        var w: Headless = try .open(testing.allocator, 4, 4, 1);
        defer w.close();
        w.wall_ns = testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 23, 59);
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var app: App = .{ .w = &w };
        w.advance(10 * 60 * 1000);
        try ui.run(std.testing.io, &w, &app, App.build);
        try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 12, .day = 9 }, app.days[0]);
        try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 12, .day = 10 }, app.days[1]);
        try testing.expectEqual(60 * 1000, app.clocks[1]);
        // The next one asked for is a day on: only the close's frame.
        try testing.expectEqual(3, app.n);
    }
    // A suspend: the wall set an hour on with no awake time passing.
    {
        var w: Headless = try .open(testing.allocator, 4, 4, 1);
        defer w.close();
        w.wall_ns = testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 23, 59);
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var app: App = .{ .w = &w, .set_to = testUtcNs(.{ .year = 2026, .month = 12, .day = 10 }, 0, 59) };
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, App.build);
        try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 12, .day = 10 }, app.days[1]);
        try testing.expect(app.clocks[1] < 1000);
    }
}

test "#594: the wall clock set while a frame waits on it: the next frame is built and hears it (zone_changed)" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    w.wall_ns = testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 12, 0);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        w: *Headless,
        changed: [8]bool = undefined,
        n: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (app.n < app.changed.len) {
                app.changed[app.n] = f.zone_changed;
                app.n += 1;
            }
            f.redrawAt(f.nextLocalMidnight());
            if (app.n == 1) f.redrawIn(100);
            // Set back an hour (the user fixing the time) once the timer
            // is armed: set before, a timerfd hears nothing.
            if (app.n == 2) app.w.setWall(testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 11, 0));
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{ .w = &w };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(4, app.n); // the first, a later one, the clock set, the close
    try testing.expectEqualSlices(bool, &.{ false, false, true, false }, app.changed[0..4]);
}

test "review of #589: a zone loaded by the app while frames wait on the wall clock: every window hears it" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    w.wall_ns = testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 12, 0);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        ui: *Ui,
        changed: [8]bool = undefined,
        n: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (app.n < app.changed.len) {
                app.changed[app.n] = f.zone_changed;
                app.n += 1;
            }
            f.redrawAt(f.nextLocalMidnight());
            if (app.n == 1) f.redrawIn(100);
            if (app.n == 2) {
                var env: std.process.Environ.Map = .init(testing.allocator);
                defer env.deinit();
                try env.put("TZ", "EST5");
                try app.ui.loadLocalZone(&env);
            }
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{ .ui = &ui };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(4, app.n); // the first, a later one, the zone loaded, the close
    try testing.expectEqualSlices(bool, &.{ false, false, true, false }, app.changed[0..4]);
}

test "review of #589: with no wall-clock timer, a frame asked at a time of day comes by the frame clock" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    w.wall_ns = testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 12, 0);
    w.wall_timer_fails = true;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        times: [8]i64 = undefined,
        n: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            if (app.n < app.times.len) {
                app.times[app.n] = f.time_ms;
                app.n += 1;
            }
            if (app.n == 1) f.redrawAt(.{ .ns = f.now().ns + 200 * std.time.ns_per_ms });
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
        }
    };
    var app: App = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expectEqual(3, app.n); // the first, the one asked for, the close
    try testing.expectEqual(app.times[0] + 200, app.times[1]);
}

/// A zoneinfo tree in a temporary directory, `localtime` a link to
/// `zoneinfo/Europe/Paris`; `opts` points at it.
const TestZones = struct {
    tmp: testing.TmpDir,
    local_buf: [512]u8 = undefined,

    fn init() !TestZones {
        var z: TestZones = .{ .tmp = testing.tmpDir(.{}) };
        errdefer z.tmp.cleanup();
        try z.tmp.dir.createDirPath(testing.io, "zoneinfo/Europe");
        try z.tmp.dir.createDirPath(testing.io, "zoneinfo/America");
        try z.tmp.dir.writeFile(testing.io, .{ .sub_path = "zoneinfo/Europe/Paris", .data = @embedFile("../time/testdata/zoneinfo/Europe_Paris") });
        try z.tmp.dir.writeFile(testing.io, .{ .sub_path = "zoneinfo/America/New_York", .data = @embedFile("../time/testdata/zoneinfo/America_New_York") });
        try z.tmp.dir.symLink(testing.io, "zoneinfo/Europe/Paris", "localtime", .{});
        return z;
    }

    fn opts(z: *TestZones) time.local.Options {
        return .{ .localtime = std.fmt.bufPrintSentinel(&z.local_buf, ".zig-cache/tmp/{s}/localtime", .{z.tmp.sub_path}, 0) catch unreachable };
    }

    /// `localtime` now links to New York, as timedated sets it.
    fn moveToNewYork(z: *TestZones) !void {
        try z.tmp.dir.deleteFile(testing.io, "localtime");
        try z.tmp.dir.symLink(testing.io, "zoneinfo/America/New_York", "localtime", .{});
    }

    fn deinit(z: *TestZones) void {
        z.tmp.cleanup();
    }
};

/// What frames saw of the zone: its name, today, whether it changed.
const ZoneApp = struct {
    zones: *TestZones,
    /// Sends timedated's signal, after the link moved, in the first frame.
    bus: ?*Connection = null,
    /// Who the signal is from.
    sender: []const u8 = ":1.7",
    /// Copies: the zone (and its name) goes when it's read again.
    ids: [8][]const u8 = undefined,
    id_bufs: [8][64]u8 = undefined,
    days: [8]time.PlainDate = undefined,
    changed: [8]bool = undefined,
    clocks: [8]i64 = undefined,
    n: usize = 0,
    const Connection = @import("../platform/dbus/Connection.zig");

    fn build(app: *ZoneApp, f: *Frame) !void {
        if (app.n < app.ids.len) {
            const id = f.zone().id();
            app.ids[app.n] = app.id_bufs[app.n][0..id.len];
            @memcpy(app.id_bufs[app.n][0..id.len], id);
            app.days[app.n] = f.today();
            app.changed[app.n] = f.zone_changed;
            app.clocks[app.n] = f.time_ms;
            app.n += 1;
        }
        if (app.n == 1) {
            try app.zones.moveToNewYork();
            if (app.bus) |b| try timedatedSays(b, app.sender);
        }
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
    }

    /// `sender` says timedate1's Timezone changed.
    fn timedatedSays(bus: *Connection, sender: []const u8) !void {
        const wire = @import("../platform/dbus/wire.zig");
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.string("org.freedesktop.timedate1");
        const a = try w.beginArray('{');
        try w.structure();
        try w.string("Timezone");
        try w.variant("s");
        try w.string("America/New_York");
        try w.endArray(a);
        const inv = try w.beginArray('s');
        try w.endArray(inv);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try wire.encode(testing.allocator, &out, .{
            .header = .{ .kind = .signal, .serial = 7, .fields = .{ .path = "/org/freedesktop/timedate1", .interface = "org.freedesktop.DBus.Properties", .member = "PropertiesChanged", .sender = sender, .signature = "sa{sv}as" } },
            .body = body.items,
        });
        try @import("../platform/dbus/test_bus.zig").writeAll(bus.fd, out.items);
    }
};

test "#594: timedated says the zone changed: it is read again, and the next frame's zone and today follow it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Headless = @import("../platform/headless/Window.zig");
    var zones: TestZones = try .init();
    defer zones.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.zone_options = zones.opts();
    var none: std.process.Environ.Map = .init(testing.allocator);
    defer none.deinit();
    try ui.loadLocalZone(&none); // TZ unset: /etc/localtime, followed
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    ui.timedate = try Timedate.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    // timedated is :1.7 (its GetNameOwner answer, taken as heard).
    @memcpy(ui.timedate.?.owner_buf[0..4], ":1.7");
    ui.timedate.?.owner_len = 4;
    var bus: ZoneApp.Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    // 9 December, 23:30 UTC: the 10th in Paris, the 9th in New York.
    w.wall_ns = testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 23, 30);
    var app: ZoneApp = .{ .zones = &zones, .bus = &bus };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, ZoneApp.build);
    try testing.expectEqual(3, app.n); // the first, the zone changed, the close
    try testing.expectEqualStrings("Europe/Paris", app.ids[0]);
    try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 12, .day = 10 }, app.days[0]);
    try testing.expectEqualStrings("America/New_York", app.ids[1]);
    try testing.expectEqual(time.PlainDate{ .year = 2026, .month = 12, .day = 9 }, app.days[1]);
    try testing.expectEqualSlices(bool, &.{ false, true, false }, app.changed[0..3]);
}

test "#594: a PropertiesChanged from another sender reads nothing again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Headless = @import("../platform/headless/Window.zig");
    var zones: TestZones = try .init();
    defer zones.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.zone_options = zones.opts();
    var none: std.process.Environ.Map = .init(testing.allocator);
    defer none.deinit();
    try ui.loadLocalZone(&none);
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    ui.timedate = try Timedate.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    @memcpy(ui.timedate.?.owner_buf[0..4], ":1.7");
    ui.timedate.?.owner_len = 4;
    var bus: ZoneApp.Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var app: ZoneApp = .{ .zones = &zones, .bus = &bus, .sender = ":1.66" };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, ZoneApp.build);
    for (app.ids[0..app.n]) |id| try testing.expectEqualStrings("Europe/Paris", id);
    for (app.changed[0..app.n]) |c| try testing.expect(!c);
}

test "#594: no system bus: /etc/localtime checked every few minutes, a change read again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var zones: TestZones = try .init();
    defer zones.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.zone_options = zones.opts();
    var none: std.process.Environ.Map = .init(testing.allocator);
    defer none.deinit();
    try ui.loadLocalZone(&none);
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    w.wall_ns = testUtcNs(.{ .year = 2026, .month = 12, .day = 9 }, 23, 30);
    var app: ZoneApp = .{ .zones = &zones };
    w.advance(10 * 60 * 1000);
    try ui.run(std.testing.io, &w, &app, ZoneApp.build);
    try testing.expectEqual(3, app.n); // the first, the check that found it, the close
    try testing.expectEqualStrings("America/New_York", app.ids[1]);
    try testing.expectEqual(zone_recheck_ms, app.clocks[1]);
    try testing.expect(app.changed[1]);
}

test "#594 review: timedate's messages are read even once the zone isn't followed (TZ set), and change nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Headless = @import("../platform/headless/Window.zig");
    var zones: TestZones = try .init();
    defer zones.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.zone_options = zones.opts();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try ui.loadLocalZone(&env);
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    ui.timedate = try Timedate.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    @memcpy(ui.timedate.?.owner_buf[0..4], ":1.7");
    ui.timedate.?.owner_len = 4;
    var bus: ZoneApp.Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    // The app picks a zone of its own: no longer followed.
    try env.put("TZ", "UTC0");
    try ui.loadLocalZone(&env);
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var app: ZoneApp = .{ .zones = &zones, .bus = &bus };
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, ZoneApp.build);
    for (app.ids[0..app.n]) |id| try testing.expectEqualStrings("UTC0", id);
    // Read: a frame loop polling it wouldn't wake again and again.
    var p = [_]linux.pollfd{.{ .fd = sp[0], .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(0, linux.poll(&p, 1, 0));
}

test "#594 review: a bus without timedated: /etc/localtime still checked every few minutes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Headless = @import("../platform/headless/Window.zig");
    var zones: TestZones = try .init();
    defer zones.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.zone_options = zones.opts();
    var none: std.process.Environ.Map = .init(testing.allocator);
    defer none.deinit();
    try ui.loadLocalZone(&none);
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
    ui.timedate = try Timedate.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
    var bus: ZoneApp.Connection = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') };
    defer bus.deinit();
    var w: Headless = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    var app: ZoneApp = .{ .zones = &zones }; // the link moved by hand: no signal
    w.advance(10 * 60 * 1000);
    try ui.run(std.testing.io, &w, &app, ZoneApp.build);
    try testing.expectEqual(3, app.n);
    try testing.expectEqualStrings("America/New_York", app.ids[1]);
    try testing.expectEqual(zone_recheck_ms, app.clocks[1]);
}

test "#594 review: redrawAt past the range is the range's end; the soonest wins" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(4, 4, 1);
    f.redrawAt(.{ .ns = std.math.maxInt(i96) });
    try testing.expectEqual(time.Instant.max, f.redraw_at.?);
    f.redrawAt(.{ .ns = 5 });
    f.redrawAt(.{ .ns = 7 });
    try testing.expectEqual(time.Instant{ .ns = 5 }, f.redraw_at.?);
    try f.end();
}

test "a download from a frame: later frames see its progress, then hear it with the file in place" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/f", .{tmp.sub_path});
    const App = struct {
        server: *TestServer,
        ui: *Ui,
        path: []const u8,
        conn: ?*TestServer.Conn = null,
        frames: usize = 0,
        id: u32 = 0,
        seen: ?Net.Progress = null,
        heard: usize = 0,
        size: u64 = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.downloaded) |got| {
                app.heard += 1;
                app.size = (try got.result).size;
            }
            if (app.frames == 1) {
                var buf: [64]u8 = undefined;
                app.id = try f.download(app.server.url(&buf, "/f"), app.path, .{});
                app.conn = try app.server.accept();
                _ = try app.conn.?.readRequest();
                try app.conn.?.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
                try waitFor(app.ui, .moved);
                return;
            }
            if (app.seen == null) if (f.progressOf(app.id)) |p| {
                app.seen = p;
                try app.conn.?.send("456789");
                TestServer.done(app.conn.?);
                app.conn = null;
                try waitFor(app.ui, .answered);
            };
        }
        fn waitFor(u: *Ui, what: enum { moved, answered }) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            for (0..5000) |_| {
                const ready = switch (what) {
                    .moved => for (try u.net.progress(arena.allocator())) |p| {
                        if (p.received == 4) break true;
                    } else false,
                    .answered => u.net.answered(),
                };
                if (ready) return;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            return error.TestTimedOut;
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .server = &server, .ui = &ui, .path = path };
    defer if (app.conn) |c| TestServer.done(c);
    try ui.run(testing.io, &win, &app, App.build);
    try testing.expectEqual(4, app.seen.?.received);
    try testing.expectEqual(10, app.seen.?.total.?);
    try testing.expectEqual(1, app.heard); // once, though its frame is built again
    try testing.expectEqual(10, app.size);
    const got = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("0123456789", got);
}

test "#913: a fetch from a frame: later frames see its progress beside a download's, then hear it once (headless)" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/f", .{tmp.sub_path});
    const App = struct {
        server: *TestServer,
        ui: *Ui,
        path: []const u8,
        conns: [2]?*TestServer.Conn = .{ null, null },
        frames: usize = 0,
        fetch_id: u32 = 0,
        download_id: u32 = 0,
        seen: ?Net.Progress = null,
        transfers: usize = 0,
        downloading: usize = 0,
        download_listed: bool = false,
        heard: usize = 0,
        body: [16]u8 = undefined,
        body_len: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            for (f.fetched) |got| {
                app.heard += 1;
                const r = try got.result;
                @memcpy(app.body[0..r.body.len], r.body);
                app.body_len = r.body.len;
            }
            if (app.frames == 1) {
                var buf: [64]u8 = undefined;
                app.fetch_id = try f.fetch(.{ .url = app.server.url(&buf, "/a") });
                app.conns[0] = try app.server.accept();
                _ = try app.conns[0].?.readRequest();
                try app.conns[0].?.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
                app.download_id = try f.download(app.server.url(&buf, "/f"), app.path, .{});
                app.conns[1] = try app.server.accept();
                _ = try app.conns[1].?.readRequest();
                try app.conns[1].?.send("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n01");
                try waitFor(app.ui, .moved);
                return;
            }
            if (app.seen == null) if (f.progressOf(app.fetch_id)) |p| {
                app.seen = p;
                app.transfers = f.transfers.len;
                app.downloading = f.downloading.len;
                app.download_listed = f.downloading[0].id == app.download_id and f.progressOf(app.download_id) != null;
                try app.conns[0].?.send("456789");
                try app.conns[1].?.send("23");
                for (&app.conns) |*c| {
                    TestServer.done(c.*.?);
                    c.* = null;
                }
                try waitFor(app.ui, .answered);
            };
        }
        fn waitFor(u: *Ui, what: enum { moved, answered }) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            for (0..5000) |_| {
                const ready = switch (what) {
                    .moved => moved: {
                        const got = try u.net.progress(arena.allocator());
                        if (got.len != 2) break :moved false;
                        break :moved got[0].received == 4 and got[1].received == 2;
                    },
                    .answered => !u.net.busy(),
                };
                if (ready) return;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            return error.TestTimedOut;
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(1000);
    var app: App = .{ .server = &server, .ui = &ui, .path = path };
    defer for (app.conns) |c| if (c) |conn| TestServer.done(conn);
    try ui.run(testing.io, &win, &app, App.build);
    try testing.expectEqual(4, app.seen.?.received);
    try testing.expectEqual(10, app.seen.?.total.?);
    try testing.expect(!app.seen.?.download);
    try testing.expectEqual(2, app.transfers);
    try testing.expectEqual(1, app.downloading);
    try testing.expect(app.download_listed);
    try testing.expectEqual(1, app.heard); // once, though its frame is built again
    try testing.expectEqualStrings("0123456789", app.body[0..app.body_len]);
}

test "#913: a frame out of memory listing what's in flight loses none of the answers it would have heard" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    var ui = Ui.init(testing.allocator);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    defer ui.deinit(); // the arena's allocator outlives it
    ui.net.io = testing.io;
    var buf: [64]u8 = undefined;
    _ = try ui.net.fetch(.{ .url = server.url(&buf, "/a") }, 0);
    {
        const c = try server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    }
    // In flight, never answered: listed, past what the arena's first
    // block holds, so listing them asks it for more.
    for (0..16) |_| _ = try ui.net.fetch(.{ .url = server.url(&buf, "/b") }, 0);
    for (0..5000) |_| {
        if (ui.net.answered()) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    var i: usize = 0;
    while (true) : (i += 1) {
        failing = .init(testing.allocator, .{ .fail_index = i });
        ui.arena.deinit();
        ui.arena = .init(failing.allocator());
        if (ui.begin(8, 4, 1)) |frame| {
            var f = frame;
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(1, f.fetched.len);
            try testing.expectEqual(16, f.transfers.len);
            try f.end();
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(ui.net.answered()); // still there for the next frame
        }
    }
}

test "#519: a device sign-in from a frame: frames see its user code, then hear its token once (headless)" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    const Serve = struct {
        fn run(s: *TestServer) void {
            const bodies = [_][]const u8{
                "{\"device_code\":\"dc\",\"user_code\":\"WDJB-MJHT\",\"verification_uri\":\"https://example.org/device\",\"expires_in\":900,\"interval\":1}",
                "{\"access_token\":\"t\"}",
            };
            for (bodies) |b| {
                const c = s.accept() catch return;
                defer TestServer.done(c);
                _ = c.readRequest() catch return;
                var buf: [512]u8 = undefined;
                c.send(std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ b.len, b }) catch return) catch return;
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Serve.run, .{&server});
    defer {
        // A server thread still waiting (the test failed) is let go by
        // connections that send nothing.
        for (0..2) |_| {
            const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(server.port()) };
            if (address.connect(testing.io, .{ .mode = .stream })) |c| c.close(testing.io) else |_| {}
        }
        thread.join();
    }
    const App = struct {
        server: *TestServer,
        frames: usize = 0,
        id: u32 = 0,
        code_seen: bool = false,
        heard: usize = 0,
        token: [32]u8 = undefined,
        ui: *Ui,
        fn build(app: *@This(), f: *Frame) !void {
            app.frames += 1;
            defer {
                // The headless clock runs ahead of the server's real time:
                // a request sent is answered before the frame ends (a timer
                // builds a frame every 250 ms, a poll's turn among them).
                var tries: usize = 0;
                while (app.ui.net.busy() and tries < 5000) : (tries += 1) testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            if (app.frames == 1) {
                var a: [64]u8 = undefined;
                var t: [64]u8 = undefined;
                app.id = try f.signIn(.{ .url = app.server.url(&a, "/device"), .client_id = "c", .flow = .{ .device = .{ .token_url = app.server.url(&t, "/token") } } });
                return;
            }
            if (f.signInOf(app.id)) |p| if (p.device) |d| {
                app.code_seen = std.mem.eql(u8, d.user_code, "WDJB-MJHT");
            };
            for (f.signed_in) |s| {
                app.heard += 1;
                const body = (try s.result).token;
                @memcpy(app.token[0..body.len], body);
            }
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(3000);
    _ = try ui.sources.addTimer(250, true);
    var app: App = .{ .server = &server, .ui = &ui };
    try ui.run(testing.io, &win, &app, App.build);
    try testing.expect(app.code_seen);
    try testing.expectEqual(1, app.heard);
    try testing.expectEqualStrings("{\"access_token\":\"t\"}", app.token[0..20]);
}

test "#519: a sign-in's scheme redirect and its browser open are taken out of the frame; the rest stay the app's" {
    if (builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t: TestDesktop = try .init(&ui);
    defer t.bus.deinit();
    ui.sign_in.io = testing.io;
    ui.net.io = testing.io;
    const schemes: []const []const u8 = &.{"com.example.App"};
    const id = try ui.sign_in.start(&ui.net, schemes, .{ .url = "https://example.org/a", .client_id = "c", .flow = .{ .scheme = "com.example.App:/cb" } }, 0);
    ui.sign_in.setOpen(id, 41);
    var state_buf: [64]u8 = undefined;
    const url = ui.sign_in.urlOf(id);
    const at = std.mem.indexOf(u8, url, "&state=").? + "&state=".len;
    const state = state_buf[0..43];
    @memcpy(state, url[at..][0..43]);
    var uri_buf: [128]u8 = undefined;
    const redirect = try std.fmt.bufPrint(&uri_buf, "com.example.app:/cb?code=xyz&state={s}", .{state});
    const d = &ui.desktop.?;
    try d.opened.append(testing.allocator, .{ .id = 41, .result = .opened });
    try d.opened.append(testing.allocator, .{ .id = 42, .result = .opened });
    try d.activations.append(testing.allocator, .{ .kind = .open, .files = &.{ "/tmp/a", "com.example.app:/other" } });
    try d.activations.append(testing.allocator, .{ .kind = .open, .files = &.{redirect} });
    var f = try ui.begin(8, 4, 1);
    try testing.expectEqual(1, f.opened.len);
    try testing.expectEqual(42, f.opened[0].id);
    try testing.expectEqual(1, f.activations.len);
    try testing.expectEqual(2, f.activations[0].files.len);
    try testing.expectEqual(1, f.signed_in.len);
    try testing.expectEqualStrings("xyz", (try f.signed_in[0].result).code.code);
    try f.end();
}

test "#519: a code flow without a portal to open the browser is refused at once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.sign_in.io = testing.io;
    ui.net.io = testing.io;
    var f = try ui.begin(8, 4, 1);
    try testing.expectError(error.NoPortal, f.signIn(.{ .url = "https://example.org/a", .client_id = "c" }));
    try testing.expectEqual(0, f.signing_in.len);
    try testing.expect(!ui.sign_in.busy());
    try f.end();
}

/// A widget 40 × 20 logical px at the corner; its clicks and the frames'
/// scales kept (#639).
const ZoomApp = struct {
    ui: *Ui,
    clicks: u32 = 0,
    scales: [8]f32 = @splat(0),
    zooms: [8]f32 = @splat(0),
    n: usize = 0,
    /// Asks frames until the third, which sets this zoom and asks none.
    set_to: ?f32 = null,
    fn build(app: *ZoomApp, f: *Frame) !void {
        if (app.n < app.scales.len) {
            app.scales[app.n] = f.scale;
            app.zooms[app.n] = f.zoom;
            app.n += 1;
        }
        if (app.set_to) |z| {
            if (app.n < 3) f.redrawIn(10);
            if (app.n == 3) app.ui.zoom = z;
        }
        const r: DrawList.Rect = .{ .x = 0, .y = 0, .w = 40 * f.scale, .h = 20 * f.scale };
        if ((try f.interact(f.id(@src(), 0), r, .{ .click = true })).clicked) app.clicks += 1;
        try f.draw(.{ .rect = .{ .bounds = r, .color = Color.hex(0xffffff) } });
    }
};

test "#639: Ui.zoom builds the frame at the window's scale times the zoom; clicks land where it drew" {
    const Headless = @import("../platform/headless/Window.zig");
    for ([_]f32{ 1.25, 2 }) |zoom| {
        var w: Headless = try .open(testing.allocator, 200, 100, 1);
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        ui.zoom = zoom;
        var app: ZoomApp = .{ .ui = &ui };
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, ZoomApp.build);
        try testing.expectEqual(zoom, app.scales[0]);
        try testing.expectEqual(zoom, app.zooms[0]);
        // Past 40 × 20 window pixels: only the zoomed widget is there.
        clickAt(&w, 45, 22);
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, ZoomApp.build);
        try testing.expectEqual(1, app.clicks);
        // Screen readers get logical pixels of the window, not the zoom's.
        if (builtin.os.tag == .linux) try testing.expectEqual(1, ui.accessibleView(true).scale);
    }
}

test "#639: a zoom set in a frame builds the next one at it, with nothing else asking, clamped to 0.5–3" {
    const Headless = @import("../platform/headless/Window.zig");
    for ([_][2]f32{ .{ 1.5, 3 }, .{ 10, 6 }, .{ 0.1, 1 }, .{ std.math.nan(f32), 2 } }) |c| {
        var w: Headless = try .open(testing.allocator, 200, 100, 2);
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var app: ZoomApp = .{ .ui = &ui, .set_to = c[0] };
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, ZoomApp.build);
        try testing.expectEqual(2, app.scales[0]);
        // The frame the zoom asked for, then the last one, on close; not
        // a number is 1, no change, so the last one only.
        try testing.expectEqual(@as(usize, if (c[1] == 2) 4 else 5), app.n);
        try testing.expectEqual(c[1], app.scales[3]);
    }
}

/// Records the other window's frames' scales.
const ZoomTwo = struct {
    main_scale: f32 = 0,
    other_scale: f32 = 0,
    /// The main window's third frame sets the zoom to 2.
    ui: ?*Ui = null,
    main_frames: usize = 0,
    fn build(app: *ZoomTwo, f: *Frame) !void {
        if (f.window_id == .main) app.main_scale = f.scale else app.other_scale = f.scale;
        if (f.window_id == .main) if (app.ui) |ui| {
            app.main_frames += 1;
            if (app.main_frames < 3) f.redrawIn(10);
            if (app.main_frames == 3) ui.zoom = 2;
        };
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
    }
};

test "#639: another window follows the main one's zoom unless WindowOptions.zoom gives its own" {
    const Headless = @import("../platform/headless/Window.zig");
    for ([_]?f32{ null, 1 }) |own| {
        var w: Headless = try .open(testing.allocator, 8, 4, 1);
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        ui.zoom = 2;
        var app: ZoomTwo = .{};
        _ = try ui.openWindow(.{ .width = 4, .height = 4, .zoom = own });
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, ZoomTwo.build);
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, ZoomTwo.build);
        try testing.expectEqual(2, app.main_scale);
        try testing.expectEqual(own orelse 2, app.other_scale);
    }
}

test "#639: a zoom the main window's frame sets builds the window following it again" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: ZoomTwo = .{ .ui = &ui };
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, ZoomTwo.build);
    try testing.expectEqual(2, app.other_scale);
}

test "#639 golden: a label, a button and a checkbox at zoom 1.5, drawn sharp at that size; text runs shaped anew" {
    const t_ui = @import("../widgets/test_ui.zig");
    const widgets = @import("../widgets/widgets.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var widths: [2]f32 = undefined;
    for ([_]f32{ 1, 1.5 }, 0..) |zoom, k| {
        t.ui.zoom = zoom;
        var f = try t.frame(240 * zoom, 110 * zoom, 1);
        try testing.expectEqual(zoom, f.scale);
        const s = f.scale;
        widths[k] = (try f.textRun(f.faces, "Open", f.theme.text_sizes.body * s, null)).width;
        try widgets.label(&f, .{ .x = 8 * s, .y = 8 * s, .w = 224 * s, .h = 24 * s }, "Zoomed, not stretched", .{});
        _ = try widgets.button(&f, @src(), .{ .x = 8 * s, .y = 40 * s, .w = 100 * s, .h = 32 * s }, "Open", .{});
        var on = true;
        _ = try widgets.checkbox(&f, @src(), .{ .x = 8 * s, .y = 78 * s, .w = 224 * s, .h = 24 * s }, "Wrap lines", &on, .{});
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        if (k == 1) try golden.expectMatches(b, "zoom_1_5");
    }
    try testing.expectApproxEqAbs(widths[0] * 1.5, widths[1], 1);
}

/// Each window's frames zoom by Ctrl+Plus through `Frame.setZoom`.
const ZoomKeys = struct {
    main_scale: f32 = 0,
    other_scale: f32 = 0,
    fn build(app: *ZoomKeys, f: *Frame) !void {
        for (f.events) |e| if (e == .key and e.key.pressed and e.key.sym == .equal) f.setZoom(f.zoom + 0.5);
        if (f.window_id == .main) app.main_scale = f.scale else app.other_scale = f.scale;
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
    }
};

test "#639: Frame.setZoom zooms the window its frame is for: the main one's every window following it, another's that one alone" {
    const Headless = @import("../platform/headless/Window.zig");
    for ([_]bool{ true, false }) |in_main| {
        var w: Headless = try .open(testing.allocator, 8, 4, 1);
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        var app: ZoomKeys = .{};
        const other = try ui.openWindow(.{ .width = 4, .height = 4 });
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, ZoomKeys.build);
        const target = if (in_main) &w else ui.platformWindow(Headless, other).?;
        target.inject(.{ .key = .{ .sym = .equal, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, ZoomKeys.build);
        try testing.expectEqual(@as(f32, if (in_main) 1.5 else 1), app.main_scale);
        try testing.expectEqual(1.5, app.other_scale);
        try testing.expectEqual(@as(f32, if (in_main) 1.5 else 1), ui.zoom);
    }
}

/// Keeps the frame's content top.
const ZoomBar = struct {
    top: f32 = -1,
    fn build(app: *ZoomBar, f: *Frame) !void {
        app.top = f.client.y;
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = Color.hex(0xffffff) } });
    }
};

test "#639: zui's own title bar keeps the window's scale: the zoom is the app's content" {
    const Headless = @import("../platform/headless/Window.zig");
    var tops: [2]f32 = undefined;
    for ([_]f32{ 1, 2 }, 0..) |zoom, k| {
        var w: Headless = try .open(testing.allocator, 400, 300, 1);
        defer w.close();
        w.offers_decorations = false;
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        ui.zoom = zoom;
        var app: ZoomBar = .{};
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, ZoomBar.build);
        tops[k] = app.top;
    }
    try testing.expect(tops[0] > 0);
    try testing.expectEqual(tops[0], tops[1]);
}

/// A text field under an Edit menu built before it: `op` sent by F5 (a
/// menu item chosen), the menu's enabled items kept.
const EditApp = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    history: @import("../widgets/edit.zig").TextHistory,
    op: ?EditOp = null,
    caps: [6]bool = @splat(false),
    /// The app's own Cut (Ctrl+X), fired.
    cuts: u32 = 0,
    fn build(app: *EditApp, f: *Frame) !void {
        for (std.enums.values(EditOp), 0..) |op, k| app.caps[k] = f.canEdit(op);
        for (f.events) |e| if (e == .key and e.key.pressed and e.key.sym == .f5) f.edit(app.op.?);
        const action = @import("action.zig");
        const acts = [_]action.Action{.{ .name = "cut", .label = "Cut", .shortcut = .ctrl(.x) }};
        defer for (action.dispatch(f, &acts) catch &.{}) |_| {
            app.cuts += 1;
        };
        _ = try @import("../widgets/text_input.zig").textInput(f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, app.gpa, &app.text, .{ .history = &app.history });
    }
    fn can(app: *const EditApp, op: EditOp) bool {
        return app.caps[@backingInt(op)];
    }
};

test "#665: an Edit menu acts on the focused text field: select all, cut, paste, undo, as its keys do" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 300, 100, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: EditApp = .{ .gpa = testing.allocator, .history = .init(testing.allocator) };
    defer app.text.deinit(testing.allocator);
    defer app.history.deinit();
    // Nothing focused: the menu's items are the app's.
    try ui.run(std.testing.io, &w, &app, EditApp.build);
    try testing.expect(!app.can(.paste));
    clickAt(&w, 10, 10);
    w.inject(.{ .text = .init("hello") });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, EditApp.build);
    try testing.expectEqualStrings("hello", app.text.items);
    try testing.expect(app.can(.paste) and app.can(.select_all) and app.can(.undo));
    try testing.expect(!app.can(.cut) and !app.can(.copy)); // no selection
    for ([_]struct { EditOp, []const u8 }{ .{ .select_all, "hello" }, .{ .cut, "" }, .{ .paste, "hello" }, .{ .paste, "hellohello" }, .{ .undo, "hello" }, .{ .redo, "hellohello" } }) |c| {
        app.op = c[0];
        w.inject(.{ .key = .{ .sym = .f5, .code = 0, .pressed = true } });
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, EditApp.build);
        try testing.expectEqualStrings(c[1], app.text.items);
        // What the next frame's `canEdit` says.
        if (c[0] == .select_all) try testing.expect(ui.edit_caps.contains(.cut) and ui.edit_caps.contains(.copy));
    }
    try testing.expectEqualStrings("hello", w.clipboardAs("text/plain;charset=utf-8").?);
}

/// A menu bar's Edit menu over a text field (or a text area), its items
/// enabled by `canEdit`.
const EditMenuApp = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    area: bool = false,
    fn build(app: *EditMenuApp, f: *Frame) !void {
        const menu = @import("../widgets/menu.zig");
        const ops = [_]EditOp{ .cut, .copy, .paste, .select_all };
        var items: [ops.len]menu.Item = undefined;
        for (ops, &items) |op, *it| it.* = .{ .label = @tagName(op), .disabled = !f.canEdit(op) };
        const menus = [_]menu.Menu{.{ .label = "Edit", .items = &items }};
        if (try menu.menuBar(f, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 30 }, &menus, .{ .label = "Menu" })) |c| f.edit(ops[c.item]);
        const r: DrawList.Rect = .{ .x = 0, .y = 40, .w = 300, .h = 30 };
        if (app.area) {
            _ = try @import("../widgets/text_area.zig").textArea(f, @src(), r, app.gpa, &app.text, .{});
        } else {
            _ = try @import("../widgets/text_input.zig").textInput(f, @src(), r, app.gpa, &app.text, .{});
        }
    }
};

fn nodeNamed(ui: *const Ui, label: []const u8) ?Semantics.Node {
    for (ui.semantics) |n| if (std.mem.eql(u8, n.label, label)) return n;
    return null;
}

fn clickNode(ui: *const Ui, w: anytype, label: []const u8) !void {
    const b = (nodeNamed(ui, label) orelse return error.NoNode).bounds;
    clickAt(w, b.x + b.w / 2, b.y + b.h / 2);
}

test "#665: the Edit menu of a menu bar cuts and pastes in the field the keys go back to, a text field's or a text area's" {
    const Headless = @import("../platform/headless/Window.zig");
    for ([_]bool{ false, true }) |area| {
        var w: Headless = try .open(testing.allocator, 300, 300, 1);
        defer w.close();
        var ui = Ui.init(testing.allocator);
        defer ui.deinit();
        // A text area lays out text: it needs a font.
        var sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
        var faces = [_]Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
        ui.faces = &faces;
        var app: EditMenuApp = .{ .gpa = testing.allocator, .area = area };
        defer app.text.deinit(testing.allocator);
        try ui.run(std.testing.io, &w, &app, EditMenuApp.build);
        clickAt(&w, 10, 50);
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, EditMenuApp.build);
        w.inject(.{ .text = .init("hello") });
        w.advance(1000);
        try ui.run(std.testing.io, &w, &app, EditMenuApp.build);
        for ([_]struct { []const u8, []const u8 }{ .{ "select_all", "hello" }, .{ "cut", "" }, .{ "paste", "hello" }, .{ "paste", "hellohello" } }) |c| {
            try clickNode(&ui, &w, "Edit");
            w.advance(1000);
            try ui.run(std.testing.io, &w, &app, EditMenuApp.build);
            // The field's items enabled with the menu open.
            const item = nodeNamed(&ui, c[0]) orelse return error.NoItem;
            try testing.expect(!item.state.disabled);
            try clickNode(&ui, &w, c[0]);
            w.advance(1000);
            try ui.run(std.testing.io, &w, &app, EditMenuApp.build);
            try testing.expectEqualStrings(c[1], app.text.items);
        }
    }
}

test "#665: nothing is sent where the keys don't go to a field: a password's cut and copy, nothing focused" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 300, 100, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: EditApp = .{ .gpa = testing.allocator, .history = .init(testing.allocator) };
    defer app.text.deinit(testing.allocator);
    defer app.history.deinit();
    // Nothing focused: the app's Cut asking the field sends nothing, so
    // its own Ctrl+X doesn't fire again.
    app.op = .cut;
    try ui.run(std.testing.io, &w, &app, EditApp.build);
    w.inject(.{ .key = .{ .sym = .f5, .code = 0, .pressed = true } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, EditApp.build);
    try testing.expectEqual(0, app.cuts);
    try testing.expect(ui.edit_caps.eql(.empty));
    // Focus on a menu or its bar keeps what the field took.
    const field: EditCaps = .initMany(&.{ .paste, .undo });
    for ([_]Semantics.Role{ .menubar, .menu, .menuitem }) |role| {
        const m: Semantics.Node = .{ .label = "", .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .parent = null, .depth = 0, .id = @fromBackingInt(1), .role = role, .value = "", .state = .{} };
        try testing.expect(editCaps(&.{m}, m.id, field).eql(field));
    }
    // A password field: no cut or copy, even selected.
    const n: Semantics.Node = .{ .label = "", .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .parent = null, .depth = 0, .id = @fromBackingInt(1), .role = .password_input, .value = "••", .caret = .{ .at = 2, .anchor = 0 }, .state = .{} };
    const caps = editCaps(&.{n}, n.id, .empty);
    try testing.expect(!caps.contains(.cut) and !caps.contains(.copy) and caps.contains(.paste) and caps.contains(.select_all));
    // A read-only text area: copy and select all only.
    const ro: Semantics.Node = .{ .label = "", .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .parent = null, .depth = 0, .id = @fromBackingInt(1), .role = .document, .value = "ab", .caret = .{ .at = 2, .anchor = 0 }, .state = .{ .read_only = true } };
    try testing.expect(editCaps(&.{ro}, ro.id, .empty).eql(.initMany(&.{ .copy, .select_all })));
}

test "review of #762: a large text's edits made in a frame built again after input reach the frame shown" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        /// Built again without the key, the frame shown held the edit.
        carried: bool = false,
        /// The app tells an edit once, in the frame its key came in.
        fn build(app: *@This(), f: *Frame) !void {
            const typed = for (f.events) |e| {
                if (e == .key and e.key.pressed) break true;
            } else false;
            var text: [1]u8 = .{'x'};
            const one = [_]Semantics.TextEdit{.{ .at = 0, .inserted = &text }};
            try f.describe(.{ .id = f.id(@src(), 0), .role = .document, .label = "Notes", .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 4 }, .window = .{ .total = 1, .edits = if (typed) &one else &.{} } });
            text[0] = '?'; // the app's buffer, reused: the tree has its own
            const n = f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
            if (!typed and n.window.?.edits.len == 1 and std.mem.eql(u8, n.window.?.edits[0].inserted, "x")) app.carried = true;
        }
    };
    var app: App = .{};
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    w.inject(.{ .key = .{ .sym = .a, .code = 30, .pressed = true } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, App.build);
    try testing.expect(app.carried);
    try testing.expectEqual(0, ui.edit_carry.items.len);
}

test "#747: the app's text source goes to screen readers with every window's view" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    _ = try ui.openWindow(.{ .width = 6, .height = 3 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    const Src = struct {
        fn read(_: *anyopaque, _: u32, _: Semantics.Id, _: u32, _: u32, _: []u8) ?[]const u8 {
            return null;
        }
    };
    var ctx: u8 = 0;
    ui.text_source = .{ .ctx = &ctx, .read = Src.read };
    var others: [Bridge.max_windows]Bridge.View = undefined;
    const v = ui.accessibleViews(true, &others);
    try testing.expectEqual(@as(*anyopaque, &ctx), v.source.?.ctx);
    try testing.expectEqual(1, v.others.len);
    try testing.expectEqual(@as(*anyopaque, &ctx), v.others[0].source.?.ctx);
}

test "#888: an app that sets no fonts draws its text in zui's bundled sans" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var w: @import("../platform/headless/Window.zig") = try .open(testing.allocator, 200, 100, 1);
    defer w.close();
    const App = struct {
        glyphs: usize = 0,
        fn build(app: *@This(), f: *Frame) !void {
            try @import("../widgets/widgets.zig").label(f, .{ .x = 0, .y = 0, .w = 200, .h = 40 }, "Hello", .{});
            app.glyphs = 0;
            for (f.list.commands.items) |c| if (c == .glyph) {
                app.glyphs += 1;
            };
        }
    };
    var app: App = .{};
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqual(5, app.glyphs);
}

test "#888: fonts the app set are used, and the bundled sans never parsed" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var mono = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").mono);
    var faces = [_]Face{.{ .font = &mono, .id = try ui.glyphs.addFont(mono) }};
    ui.faces = &faces;
    var w: @import("../platform/headless/Window.zig") = try .open(testing.allocator, 200, 100, 1);
    defer w.close();
    const App = struct {
        fn build(_: *@This(), _: *Frame) !void {}
    };
    var app: App = .{};
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(ui.default_sans == null);
    try testing.expectEqual(&faces[0], &ui.faces[0]);
}

test "#920 review: an image node is marked taking the focus only where its widget has a region that does" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    const shown = f.id(@src(), 0);
    const viewer = f.id(@src(), 0);
    const r: DrawList.Rect = .{ .x = 0, .y = 0, .w = 40, .h = 40 };
    try f.describe(.{ .id = shown, .role = .image, .label = "Logo", .bounds = r });
    _ = try f.interact(viewer, .{ .x = 50, .y = 0, .w = 40, .h = 40 }, .{ .focus = true });
    try f.describe(.{ .id = viewer, .role = .image, .label = "Photo", .bounds = .{ .x = 50, .y = 0, .w = 40, .h = 40 } });
    try f.end();
    const nodes = f.semantics.nodes.items;
    try testing.expect(!nodes[nodes.len - 2].state.takes_focus);
    try testing.expect(nodes[nodes.len - 1].state.takes_focus);
}

test "#920 review: an image under a modal's trap doesn't take the focus; one above it does" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    const under = f.id(@src(), 0);
    const trap = f.id(@src(), 0);
    const over = f.id(@src(), 0);
    _ = try f.interact(under, .{ .x = 0, .y = 0, .w = 40, .h = 40 }, .{ .focus = true });
    try f.describe(.{ .id = under, .role = .image, .label = "Behind", .bounds = .{ .x = 0, .y = 0, .w = 40, .h = 40 } });
    _ = try f.interact(trap, .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .{ .trap = true, .block = true });
    _ = try f.interact(over, .{ .x = 50, .y = 0, .w = 40, .h = 40 }, .{ .focus = true });
    try f.describe(.{ .id = over, .role = .image, .label = "In the dialog", .bounds = .{ .x = 50, .y = 0, .w = 40, .h = 40 } });
    try f.end();
    const nodes = f.semantics.nodes.items;
    try testing.expect(!nodes[nodes.len - 2].state.takes_focus);
    try testing.expect(nodes[nodes.len - 1].state.takes_focus);
}

/// Test-only (#943 review): a debug server with no socket, its notes kept
/// in `buf`. Linux only (the server's sockets): skipped elsewhere.
fn testDebugServer(buf: []u8) !DebugServer {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    return .{ .gpa = testing.allocator, .listener = -1, .path = try testing.allocator.dupeSentinel(u8, "", 0), .epoll = -1, .event_ring = .init(buf) };
}

/// Test-only: the texts of `s`'s notes of kind `scope`, in order, holding
/// `has`, as one line each in `out`.
fn testNotes(s: *DebugServer, scope: []const u8, has: []const u8, out: *std.ArrayList(u8)) !usize {
    var buf: [16 << 10]u8 = undefined;
    var rd = s.event_ring.read(.{}, &buf);
    var n: usize = 0;
    while (rd.record()) |r| if ((scope.len == 0 or std.mem.eql(u8, r.scope, scope)) and std.mem.indexOf(u8, r.text, has) != null) {
        try out.appendSlice(testing.allocator, r.text);
        try out.append(testing.allocator, '\n');
        n += 1;
    };
    return n;
}

const LateNode = struct {
    describe: bool = false,
    fn build(app: *LateNode, f: *Frame) !void {
        const id = f.id(@src(), 0);
        const r: DrawList.Rect = .{ .x = 0, .y = 0, .w = 4, .h = 4 };
        _ = try f.interact(id, r, .{ .focus = true });
        if (f.input.?.focused != id) f.focus(id);
        if (app.describe) try f.describe(.{ .id = id, .role = .button, .label = "Late", .bounds = r });
    }
};

test "#943 review: a focus noted before its widget had a node is noted again once it has one" {
    const Headless = @import("../platform/headless/Window.zig");
    var buf: [16 << 10]u8 = undefined;
    var server = try testDebugServer(&buf);
    defer server.deinit();
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.debug = &server;
    var app: LateNode = .{};
    w.advance(100);
    try ui.run(testing.io, &w, &app, LateNode.build);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectEqual(1, try testNotes(&server, "focus", "\"role\":null", &out));
    app.describe = true;
    w.inject(.pointer_leave);
    w.advance(100);
    try ui.run(testing.io, &w, &app, LateNode.build);
    try testing.expectEqual(1, try testNotes(&server, "focus", "\"label\":\"Late\"", &out));
    // Told once: later frames add nothing.
    w.inject(.pointer_leave);
    w.advance(100);
    try ui.run(testing.io, &w, &app, LateNode.build);
    try testing.expectEqual(2, try testNotes(&server, "focus", "", &out));
}

test "#943 review: the keyboard moving between windows is noted: the one losing it first" {
    const Headless = @import("../platform/headless/Window.zig");
    var buf: [16 << 10]u8 = undefined;
    var server = try testDebugServer(&buf);
    defer server.deinit();
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.debug = &server;
    var app: TwoWindows = .{};
    const other = try ui.openWindow(.{ .width = 4, .height = 4 });
    w.advance(1000);
    try ui.run(testing.io, &w, &app, TwoWindows.build);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectEqual(0, try testNotes(&server, "window", "\"active\"", &out));
    w.activated = false;
    ui.platformWindow(Headless, other).?.activated = true;
    w.advance(1000);
    try ui.run(testing.io, &w, &app, TwoWindows.build);
    try testing.expectEqual(2, try testNotes(&server, "window", "\"active\"", &out));
    const lost = std.mem.indexOf(u8, out.items, "\"window\":0,\"open\":true,\"active\":false") orelse return error.NoLeave;
    const got = std.mem.indexOf(u8, out.items, "\"window\":1,\"open\":true,\"active\":true") orelse return error.NoEnter;
    try testing.expect(lost < got);
}

const SecretField = struct {
    text: std.ArrayList(u8) = .empty,
    disabled: bool = false,
    fn build(app: *SecretField, f: *Frame) !void {
        const text_input = @import("../widgets/text_input.zig");
        const r = try text_input.textInput(f, @src(), .{ .x = 0, .y = 0, .w = 60, .h = 20 }, testing.allocator, &app.text, .{ .password = true, .disabled = app.disabled });
        if (!app.disabled and f.input.?.focused != r.id) f.focus(r.id);
    }
};

test "#943 review: keys and presses to a password field are never noted, even the frame it is disabled" {
    const Headless = @import("../platform/headless/Window.zig");
    var buf: [16 << 10]u8 = undefined;
    var server = try testDebugServer(&buf);
    defer server.deinit();
    var w: Headless = try .open(testing.allocator, 80, 30, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.debug = &server;
    var app: SecretField = .{};
    defer app.text.deinit(testing.allocator);
    w.advance(100);
    try ui.run(testing.io, &w, &app, SecretField.build);
    app.disabled = true;
    w.inject(.{ .key = .{ .sym = .backspace, .code = 14, .pressed = true } });
    w.inject(.{ .pointer_motion = .{ .x = 5, .y = 5 } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 5, .y = 5 } });
    w.advance(100);
    try ui.run(testing.io, &w, &app, SecretField.build);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectEqual(0, try testNotes(&server, "key", "backspace", &out));
    // A press on it neither, nor a motion over it (#1139: motions go to
    // the widget under the pointer).
    try testing.expectEqual(0, try testNotes(&server, "pointer", "\"pressed\":true", &out));
    try testing.expectEqual(0, try testNotes(&server, "pointer", "pointer_motion", &out));
}

const FailingBuild = struct {
    fn build(_: *FailingBuild, f: *Frame) !void {
        if (f.debug) |d| d.note(.{ .action = .{ .window = 0, .name = "boom" } });
        return error.Boom;
    }
};

test "#943 review: a frame whose build fails still lets go of the notes it held" {
    const Headless = @import("../platform/headless/Window.zig");
    var buf: [16 << 10]u8 = undefined;
    var server = try testDebugServer(&buf);
    defer server.deinit();
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.debug = &server;
    var app: FailingBuild = .{};
    w.advance(100);
    try testing.expectError(error.Boom, ui.run(testing.io, &w, &app, FailingBuild.build));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectEqual(1, try testNotes(&server, "action", "boom", &out));
    try testing.expect(!server.held);
}

test "review of #331: values screen readers set for two widgets before a frame each reach their widget; a later one replaces" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const a: Id = @fromBackingInt(@intCast(41));
    const b: Id = @fromBackingInt(@intCast(42));
    ui.applyRequest(@import("../platform/win32/uia.zig").Request{ .value = .{ .id = a, .to = 10 } });
    ui.applyRequest(@import("../platform/win32/uia.zig").Request{ .value = .{ .id = b, .to = 20 } });
    ui.applyRequest(@import("../platform/win32/uia.zig").Request{ .value = .{ .id = a, .to = 30 } });
    try testing.expectEqual(@as(?f64, 30), ui.value_requests.get(a));
    try testing.expectEqual(@as(?f64, 20), ui.value_requests.get(b));
    var many: ValueRequests = .{};
    for (0..ValueRequests.max + 3) |i| many.put(.{ .id = @fromBackingInt(@intCast(100 + i)), .value = 1 });
    try testing.expectEqual(@as(u8, ValueRequests.max), many.len);
}

test "#1158: a path's gradient stops and dashes built on a stack gone before the render still draw: the frame keeps copies" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Card = struct {
        // Stops and dashes on this function's stack, gone once it returns.
        fn draw(f: *Frame) !void {
            const stops = [_]vpath.Stop{ .{ .offset = 0, .color = .hex(0xff0000) }, .{ .offset = 1, .color = .hex(0x0000ff) } };
            const dashes = [_]f32{ 4, 2 };
            const square = [_]vpath.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 10, .y = 0 } }, .{ .line = .{ .x = 10, .y = 10 } }, .close };
            try f.draw(.{ .path = .{
                .segments = try f.arena.dupe(vpath.Segment, &square),
                .paint = .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 10, .y = 0 }, .gradient = .{ .stops = &stops } } },
                .stroke = .{ .width = 1, .dashes = &dashes },
            } });
        }
    };
    var f = try t.frame(20, 20, 1);
    try Card.draw(&f);
    // Something else on the stack where the stops were.
    var junk: [64]u8 = @splat(0xAA);
    std.mem.doNotOptimizeAway(&junk);
    const p = f.list.commands.items[f.list.commands.items.len - 1].path;
    try testing.expectEqual(Color.hex(0xff0000), p.paint.linear.gradient.stops[0].color);
    try testing.expectEqualSlices(f32, &.{ 4, 2 }, p.stroke.?.dashes);
    try f.end();
}

test "#1141: Debug checks: a path's segments on the stack, and one widget's id built twice, each warned of once" {
    if (builtin.mode != .debug) return;
    const t_ui = @import("../widgets/test_ui.zig");
    const widgets = @import("../widgets/widgets.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Drawn = struct {
        fn onStack(f: *Frame) !void {
            // `var`: a constant array would live in the binary, not here.
            var square = [_]vpath.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 4, .y = 4 } }, .close };
            _ = &square;
            try f.draw(.{ .path = .{ .segments = &square, .paint = .{ .solid = .hex(0) } } });
        }
        fn copied(f: *Frame) !void {
            const square = [_]vpath.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 4, .y = 4 } }, .close };
            try f.draw(.{ .path = .{ .segments = try f.arena.dupe(vpath.Segment, &square), .paint = .{ .solid = .hex(0) } } });
        }
        fn twice(f: *Frame) !void {
            for (0..2) |i| _ = try widgets.button(f, @src(), .{ .x = 0, .y = @floatFromInt(i * 30), .w = 80, .h = 24 }, "Same", .{});
        }
    };
    var f = try t.frame(100, 100, 1);
    try Drawn.copied(&f);
    try f.end();
    try testing.expectEqual(0, t.ui.dev_warnings);
    for (0..2) |_| {
        f = try t.frame(100, 100, 1);
        try Drawn.onStack(&f);
        f.list.commands.items.len -= 1; // not rendered: its segments are gone
        try f.end();
    }
    try testing.expectEqual(1, t.ui.dev_warnings); // once
    f = try t.frame(100, 100, 1);
    try Drawn.twice(&f);
    try f.end();
    try testing.expectEqual(2, t.ui.dev_warnings);
}

test "#1137: a splash window opens fixed, undecorated, marked a splash; it goes once another window shows a frame" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 8, 4, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: TwoWindows = .{};
    const splash = try ui.openWindow(.{ .title = "Loading", .width = 6, .height = 3, .splash = true });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    // The main window showed its first frame on that turn: the splash is
    // closed on the next.
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoWindows.build);
    try testing.expect(!ui.windows.isOpen(splash));
}

test "#1138 review: a global shortcut binds its primary modifier; one without Ctrl, Alt or Super on a typing key is left out" {
    const f1 = (@import("action.zig").Shortcut{ .key = .s, .primary = true }).effective();
    try testing.expect(f1.ctrl or f1.super);
    try testing.expect(typesText(.s) and typesText(.space) and !typesText(.f5));
}
