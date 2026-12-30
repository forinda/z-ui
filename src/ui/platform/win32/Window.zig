// SPDX-License-Identifier: MIT

//! A Win32 window (#70, #71): the platform seam `Ui.run` drives on
//! Windows, `zui.Window` there. One top-level window of the class
//! `zui.window`, its pixels zui's software renderer draws into a buffer
//! of its own put on the window by GDI (`SetDIBitsToDevice`, a top-down
//! 32-bit DIB: premultiplied ARGB8888 is BGRA in memory, what a DIB
//! holds; alpha unread). Messages are read in `wait`
//! (`MsgWaitForMultipleObjectsEx`, woken by the loop's waker's event,
//! `wake_event`) and turned into zui's events by the window procedure:
//! sizes, close, focus, the pointer (enter by the first move, leave by
//! `TrackMouseEvent`, buttons captured while held), the wheel, keys
//! (`input.zig`) and the text `WM_CHAR` types.
//!
//! DPI: the process asks for per-monitor awareness (v2) before the window
//! is made; its scale is `GetDpiForWindow` over 96, and `WM_DPICHANGED`
//! takes the size Windows suggests and says the new scale. Sizes the app
//! gives (`openFromEnv`, `setSize`) are logical; frames are in pixels.
//!
//! The window shows (`ShowWindow`) with its first frame, so it never
//! opens blank. Frames are paced a refresh of the window's monitor
//! apart (#1066: `EnumDisplaySettingsW`, read again as it moves to
//! another), each putting only its damage. Windows draws the
//! window's frame (title bar, borders): server-side decorations.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/winmsg/windows
//! https://learn.microsoft.com/en-us/windows/win32/hidpi/high-dpi-desktop-application-development-on-windows
//! #72: the clipboard (`clipboard.zig`), the cursor zui asks for
//! (`WM_SETCURSOR`, the nearest system cursor) and input methods through
//! IMM32: off while nothing takes text, on with a caret, the
//! composition read from `WM_IME_COMPOSITION` as preedits and text (its
//! own composition window hidden), the candidates beside the caret.
// ponytail: GDI isn't synced to the refresh (DwmFlush or the DXGI swap
// chain's waitable object later). IMM32, not TSF: no reconversion or
// surrounding text; the input method's composition attributes (the
// clause being converted) unread. Popups (#1056) have no mouse hook: a
// press on the desktop that takes no focus leaves a menu open; a
// layered window's whole bitmap goes at each present.

const services = @import("services.zig");
const Window = @This();
const std = @import("std");
const builtin = @import("builtin");
const w32 = @import("api.zig");
const input = @import("input.zig");
const system = @import("system.zig");
const pacing = @import("present.zig");
const Sources = @import("../../core/Sources.zig");
const System = @import("../portal/settings.zig").System;
const event = @import("../event.zig");
const keys = @import("../key.zig");
const Cursor = @import("../cursor.zig").Cursor;
const formats = @import("../formats.zig");
const clipboard = @import("clipboard.zig");
const decor = @import("decor.zig");
const popup = @import("popup.zig");
const ole = @import("ole.zig");
const uia_provider = @import("uia_provider.zig");
const uia = @import("uia.zig");
const semantics = @import("../../core/semantics.zig");
const Bitmap = @import("../../render/Bitmap.zig");
const WindowFrame = @import("../frame.zig");
const DrawRect = @import("../../render/DrawList.zig").Rect;

const Event = event.Event;
const log = std.log.scoped(.win32);

/// A call that failed: no memory, or Windows refused (`WindowFailed`).
pub const Error = error{ OutOfMemory, WindowFailed };
/// What `open` and `openFromEnv` fail with.
pub const OpenError = Error;

/// A part of a frame, in pixels.
pub const Area = struct { x: i32, y: i32, width: i32, height: i32 };

/// A frame to draw into: the window's pixels, its size and scale.
pub const Buffer = struct {
    pixels: []u32,
    width: i32,
    height: i32,
    scale: f32,
    stride: usize,
    /// Always 0: one buffer.
    buffer: u1 = 0,
};

/// Logical size a window opens at.
pub const default_width = 800;
/// The height in logical pixels a window opens at unless the app sets it.
pub const default_height = 600;
/// Frames' pace.
pub const frame_ms = pacing.default_frame_ms;

gpa: std.mem.Allocator,
hwnd: w32.HWND,
/// What the window procedure turned messages into, for `nextEvent`.
events: event.Queue = .{},
/// The size and scale frames are drawn at, in pixels.
reported_size: Event.Size = .{ .width = 0, .height = 0, .scale = 1 },
/// The window is gone (destroyed by the system); nothing more comes.
gone: bool = false,
/// It has the keyboard.
activated: bool = false,
/// The loop's waker's event (`Ui.run` sets it): set from another
/// thread, it ends a `wait`.
wake_event: ?w32.HANDLE = null,
/// #1067: `debugEnv`'s.
debug_env: ?std.process.Environ.Map = null,
/// Other events that end a `wait` (`Ui.run` sets them): the debug
/// server's (#467).
watch_events: [1]?w32.HANDLE = .{null},
/// The app's own handles `wait` waits on too (`Sources.armedHandles`:
/// its children, their pipes, its watched handles; #1064), set by
/// `Ui.run` each turn.
app_handles: [Sources.max_handles]w32.HANDLE = undefined,
app_handles_len: usize = 0,
/// The app's handle that ended the last wait: an auto-reset event's
/// signal is taken by the wait, so `Ui.run` hands it to
/// `Sources.signalled` (review of #1064).
app_signalled: ?w32.HANDLE = null,
/// Its pixels, `reported_size`'s.
pixels: []u32 = &.{},
pixel_width: i32 = 0,
pixel_height: i32 = 0,
/// Shown yet (`ShowWindow` with the first frame).
shown: bool = false,
/// Something to put back whole: nothing shown yet, or resized.
fresh: bool = true,
/// When the next frame may be drawn (`GetTickCount64`): `frame_ms` after
/// the last one presented or asked for; `wait` ends then.
next_frame_ms: u64 = 0,
/// The time between frames: a refresh of the monitor the window is on
/// (#1066), `frame_ms` until it's known.
frame_time: u32 = frame_ms,
/// The monitor `frame_time` was read for.
monitor: ?w32.HMONITOR = null,
pointer_in: bool = false,
/// Buttons held, for capture.
held: u8 = 0,
utf16: input.Utf16 = .{},
cursor: Cursor = .default,
/// Who draws the title bar and borders (#228): Windows (`server`, the
/// default) or the app (`client`: no system caption or frame, zui's
/// title bar and resize borders asking Windows to move and size).
decorations: WindowFrame.Decorations = .server,
/// Maximized (from `WM_SIZE`), fullscreen (asked); never tiled: Snap
/// isn't said (`ponytail:`).
state: WindowFrame.State = .{},
/// What the window can do: all of it.
capabilities: WindowFrame.Capabilities = .{},
/// The app's maximize button in the window, its last frame's
/// (`setMaximizeButton`): Windows' for Snap Layouts.
max_button: ?decor.Rect = null,
/// Where the window was and its style before it went fullscreen.
before_fullscreen: ?struct { place: w32.WINDOWPLACEMENT, style: isize } = null,
/// Popups on windows of their own (#1056), oldest first.
popups: [popup.max_popups]Native = undefined,
popups_len: usize = 0,
/// Bumped when a popup is placed, moved or closed by Windows (a grab
/// ended): `Ui.run` builds a frame to hear it (`popupPlaces`).
popup_changes: u32 = 0,
/// More popups asked than `popup.max_popups` was logged.
popups_warned: bool = false,
/// The popup window the pointer is on, null the window itself.
pointer_on: ?w32.HWND = null,
/// The first window of the app, for another (`openWindow`, #1055):
/// whose `wait` runs the loop for all of them; null for the first.
first: ?*Window = null,
/// Made by `openWindow` on the heap: freed by its `close`, whatever
/// became of the first (review of #1055).
owned: bool = false,
/// The first's: the others open, so its `wait` is paced by their frames
/// and ends on their events.
others: std.ArrayList(*Window) = .empty,
/// The first window closed while others stay (`retire`): hidden, it
/// draws and hears nothing.
retired: bool = false,
/// The parent a modal dialog disabled (`setDialog`), enabled again as
/// it closes or stops being modal.
disabled_parent: ?w32.HWND = null,
/// The window's input method context is associated: something takes
/// text (`setTextInput`). Off from the start (#72).
ime_on: bool = true,
/// Bumped by each settings message (`WM_SETTINGCHANGE`, `WM_THEMECHANGED`,
/// `WM_DWMCOLORIZATIONCOLORCHANGED`): `Ui.run` reads `systemSettings`
/// again when it moves (#1059).
system_changes: u32 = 0,
/// #1057: the window's drop target (null: OLE refused it).
drop_target: ?*ole.Target = null,
/// #331: its UI Automation provider, made when a client first asks (`WM_GETOBJECT`).
automation: ?*uia_provider.Provider = null,
/// What the app said it takes from the drag over the window (`acceptDrag`).
accepted: ?ole.Kind = null,
/// Review of #1057: the app answered (`acceptDrag`) since the drag came in, and what it offered.
drag_decided: bool = false,
drag_offers: ole.Offers = .{},
/// The last point a drag over the window was told at: a motion only when it moves.
drag_at: ?Event.Point = null,
/// Drops read, waiting for the app (`dropData`, `takeDrop`).
drops: [event.max_drops]event.Dropped = undefined,
/// Which drop each of `drops` is of (one drop read as several kinds has several).
drop_of: [event.max_drops]u32 = undefined,
drops_len: usize = 0,
drops_made: u32 = 0,
/// The app's drag out, started by the next message turn (`DoDragDrop` is modal: after the frame).
drag_out: ?struct { data: *ole.Data, ok: u32 } = null,

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("zui.window");
const popup_class = std.unicode.utf8ToUtf16LeStringLiteral("zui.popup");

/// A popup on a window of its own (#1056): layered, owned by the
/// window, never activated; its pixels a DIB section `presentPopup`
/// puts on it by `UpdateLayeredWindow`.
const Native = struct {
    ask: WindowFrame.Popup,
    /// Null once it's done (a grab Windows ended).
    hwnd: ?w32.HWND = null,
    placed: popup.Placed,
    dc: ?w32.HDC = null,
    dib: ?w32.HGDIOBJ = null,
    old: ?w32.HGDIOBJ = null,
    bits: []u32 = &.{},
    width: i32 = 0,
    height: i32 = 0,
    done: bool = false,
    reported: bool = false,
    shown: bool = false,

    fn freePixels(n: *Native) void {
        if (n.dc) |dc| {
            if (n.old) |o| _ = w32.SelectObject(dc, o);
            _ = w32.DeleteDC(dc);
        }
        if (n.dib) |d| _ = w32.DeleteObject(d);
        n.dc = null;
        n.dib = null;
        n.old = null;
        n.bits = &.{};
        n.width = 0;
        n.height = 0;
    }

    fn destroy(n: *Native) void {
        n.freePixels();
        if (n.hwnd) |h| _ = w32.DestroyWindow(h);
        n.hwnd = null;
        n.shown = false;
    }
};
const style = w32.WS_OVERLAPPEDWINDOW;

/// Opens a window `title`d, `default_width` × `default_height` logical
/// pixels, not shown until its first frame. `env` and `diag` are
/// Wayland's signature's, unread here.
pub fn openFromEnv(gpa: std.mem.Allocator, env: anytype, title: []const u8, diag: anytype) OpenError!Window {
    _ = diag;
    var w = try open(gpa, title, default_width, default_height);
    errdefer w.close();
    // #1067: what the debug server reads (`ZUI_DEBUG`, where its socket goes), for `Ui.run`.
    w.debug_env = .init(gpa);
    for ([_][]const u8{ "ZUI_DEBUG", "LOCALAPPDATA" }) |k| if (env.get(k)) |v| try w.debug_env.?.put(k, v);
    return w;
}

/// #1067: `openFromEnv`'s `ZUI_DEBUG` and `LOCALAPPDATA`, copied; null when opened by `open`.
pub fn debugEnv(w: *const Window) ?*const std.process.Environ.Map {
    return if (w.debug_env) |*m| m else null;
}

/// Opens a window of `width` × `height` logical pixels.
pub fn open(gpa: std.mem.Allocator, title: []const u8, width: i32, height: i32) OpenError!Window {
    // Before the first window: every one after it is per-monitor aware.
    // Refused (an app manifest that says otherwise, or an older Windows):
    // the scale is what Windows gives.
    _ = w32.SetProcessDpiAwarenessContext(w32.per_monitor_v2);
    const instance = w32.GetModuleHandleW(null);
    const class: w32.WNDCLASSEXW = .{
        .style = w32.CS_OWNDC,
        .lpfnWndProc = &windowProc,
        .hInstance = instance,
        .hCursor = w32.LoadCursorW(null, w32.IDC_ARROW),
        .lpszClassName = class_name,
    };
    if (w32.RegisterClassExW(&class) == 0 and w32.GetLastError() != w32.ERROR_CLASS_ALREADY_EXISTS) {
        log.err("RegisterClassExW failed ({d})", .{w32.GetLastError()});
        return error.WindowFailed;
    }
    const pclass: w32.WNDCLASSEXW = .{ .lpfnWndProc = &popupProc, .hInstance = instance, .hCursor = w32.LoadCursorW(null, w32.IDC_ARROW), .lpszClassName = popup_class };
    _ = w32.RegisterClassExW(&pclass); // once; there already for another window
    const wide = try wideTitle(gpa, title);
    defer gpa.free(wide);
    const hwnd = w32.CreateWindowExW(0, class_name, wide, style, w32.CW_USEDEFAULT, w32.CW_USEDEFAULT, width, height, null, null, instance, null) orelse {
        log.err("CreateWindowExW failed ({d})", .{w32.GetLastError()});
        return error.WindowFailed;
    };
    var w: Window = .{ .gpa = gpa, .hwnd = hwnd };
    w.bind();
    w.readRate(true);
    w.darkTitleBar(system.fromValues(readValues()).color_scheme == .dark);
    w.resizeOuter(width, height);
    w.readSize();
    w.imeOff(); // nothing takes text until a frame says so (#72)
    w.drop_target = ole.register(gpa, hwnd, &dropHook);
    return w;
}

/// The desktop's settings as Windows has them now (#1059); the title bar
/// follows its color scheme.
pub fn systemSettings(w: *Window) ?System {
    const s = system.fromValues(readValues());
    w.darkTitleBar(s.color_scheme == .dark);
    return s;
}

/// What `system.fromValues` reads, each from where Windows keeps it; a
/// value missing or of another type (`RRF_RT_REG_DWORD`) null.
fn readValues() system.Values {
    var v: system.Values = .{};
    v.apps_use_light_theme = regDword(std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"), std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme"));
    v.accent_color = regDword(std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\DWM"), std.unicode.utf8ToUtf16LeStringLiteral("AccentColor"));
    var color: u32 = 0;
    var blend: w32.BOOL = 0;
    if (w32.DwmGetColorizationColor(&color, &blend) == 0) v.colorization = color;
    var hc: w32.HIGHCONTRASTW = .{};
    if (w32.SystemParametersInfoW(w32.SPI_GETHIGHCONTRAST, @sizeOf(w32.HIGHCONTRASTW), &hc, 0) != 0) v.high_contrast = hc.dwFlags & w32.HCF_HIGHCONTRASTON != 0;
    var anim: w32.BOOL = 0;
    if (w32.SystemParametersInfoW(w32.SPI_GETCLIENTAREAANIMATION, 0, &anim, 0) != 0) v.client_animation = anim != 0;
    v.caret_blink_ms = w32.GetCaretBlinkTime();
    v.double_click_ms = w32.GetDoubleClickTime();
    return v;
}

fn regDword(key: [*:0]const u16, name: [*:0]const u16) ?u32 {
    var data: u32 = 0;
    var len: u32 = @sizeOf(u32);
    if (w32.RegGetValueW(w32.HKEY_CURRENT_USER, key, name, w32.RRF_RT_REG_DWORD, null, &data, &len) != 0 or len != @sizeOf(u32)) return null;
    return data;
}

/// The title bar dark or light; refused (before Windows 10 20H1) left as
/// it is.
fn darkTitleBar(w: *Window, dark: bool) void {
    const on: w32.BOOL = @intFromBool(dark);
    _ = w32.DwmSetWindowAttribute(w.hwnd, w32.DWMWA_USE_IMMERSIVE_DARK_MODE, &on, @sizeOf(w32.BOOL));
}

const wm_getobject = 0x003D;

/// #331: the frame just shown's semantic tree, what UI Automation's elements answer from (nothing until a
/// client asked for the window's provider).
pub fn setSemantics(w: *Window, nodes: []const semantics.Node, title: []const u8) void {
    if (w.automation) |p| {
        // Review of #331: a background window's focused widget isn't the keyboard's focus.
        p.active = w.activated;
        p.update(nodes, title);
    }
}

/// #331: a client asked for the window's provider and it has no tree yet: a frame wanted.
pub fn accessWantsFrame(w: *const Window) bool {
    return if (w.automation) |p| !p.fed else false;
}

/// #331: what screen readers asked through UI Automation since the last call (clicks, focus, values).
pub fn takeAccessRequests(w: *Window) []const uia.Request {
    return if (w.automation) |p| p.takeRequests() else &.{};
}

/// Destroys the window and frees its pixels; another window
/// (`openWindow`) is freed too. The first's leaves the others open,
/// each closed by its own `close`.
pub fn close(w: *Window) void {
    w.bind();
    w.closePopups();
    if (w.drop_target) |t| ole.revoke(t);
    w.drop_target = null;
    if (w.automation) |p| p.close();
    w.automation = null;
    while (w.drops_len > 0) w.takeDrop();
    if (w.drag_out) |o| o.data.release();
    w.drag_out = null;
    w.enableParent(); // before it goes, so the parent takes the activation
    if (!w.gone) _ = w32.DestroyWindow(w.hwnd);
    w.gone = true;
    w.gpa.free(w.pixels);
    w.pixels = &.{};
    for (w.others.items) |o| o.first = null;
    w.others.deinit(w.gpa);
    if (w.first) |f| {
        if (std.mem.indexOfScalar(*Window, f.others.items, w)) |i| _ = f.others.orderedRemove(i);
    }
    if (w.debug_env) |*m| m.deinit();
    w.debug_env = null;
    if (w.owned) w.gpa.destroy(w);
}

/// Opens another top-level window (#1055) on the same thread and
/// message loop: messages reach it by its HWND, the first window's
/// `wait` waits for them all. Freed by its `close`.
pub fn openWindow(w: *Window, title: []const u8, width: i32, height: i32) Error!*Window {
    const root = w.first orelse w;
    try root.others.ensureUnusedCapacity(root.gpa, 1);
    const o = try root.gpa.create(Window);
    errdefer root.gpa.destroy(o);
    o.* = try open(root.gpa, title, width, height);
    o.first = root;
    o.owned = true;
    o.bind(); // at its lasting place
    root.others.appendAssumeCapacity(o);
    return o;
}

/// The first window closed while others stay open (#563): hidden (not
/// destroyed: its dialogs would go with it), drawing and hearing
/// nothing; its `wait` still runs the loop, `close` still ends it.
pub fn retire(w: *Window) void {
    w.retired = true;
    if (w.automation) |p| p.close(); // hidden: no screen reader's
    w.automation = null;
    w.closePopups();
    _ = w32.ShowWindow(w.hwnd, w32.SW_HIDE);
    w.events = .{};
}

/// Makes the window a dialog of `parent` (null: none): owned by it
/// (`GWLP_HWNDPARENT`: above it, minimized with it, off the task bar);
/// `modal` disables the parent while the dialog is open, so a click on
/// it brings the dialog forward.
pub fn setDialog(w: *Window, parent: ?*Window, modal: bool) Error!void {
    w.enableParent();
    const owner: isize = if (parent) |p| @bitCast(@intFromPtr(p.hwnd)) else 0;
    _ = w32.SetWindowLongPtrW(w.hwnd, w32.GWLP_HWNDPARENT, owner);
    if (parent) |p| if (modal) {
        // A parent another app's code disabled stays as it is; one ours
        // disabled is counted, so it comes back with the last of its
        // modal dialogs (review of #1055).
        if (w32.IsWindowEnabled(p.hwnd) == 0 and w.modalsOver(p.hwnd) == 0) return;
        _ = w32.EnableWindow(p.hwnd, 0);
        w.disabled_parent = p.hwnd;
    };
}

/// How many of the app's windows other than `w` hold `parent` disabled.
fn modalsOver(w: *const Window, parent: w32.HWND) usize {
    const root = w.first orelse w;
    var n: usize = @intFromBool(root != w and root.disabled_parent == parent);
    for (root.others.items) |o| n += @intFromBool(o != w and o.disabled_parent == parent);
    return n;
}

fn enableParent(w: *Window) void {
    const p = w.disabled_parent orelse return;
    w.disabled_parent = null;
    if (w.modalsOver(p) == 0) _ = w32.EnableWindow(p, 1);
}

/// The window procedure finds this window through its user data: set it
/// to where the window is now, before any call that may send messages
/// (the `Window` is a value the app moves).
fn bind(w: *Window) void {
    _ = w32.SetWindowLongPtrW(w.hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(w)));
    for (w.popups[0..w.popups_len]) |*n| if (n.hwnd) |h| {
        _ = w32.SetWindowLongPtrW(h, w32.GWLP_USERDATA, @bitCast(@intFromPtr(w)));
    };
}

fn wideTitle(gpa: std.mem.Allocator, title: []const u8) error{OutOfMemory}![:0]u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(gpa, title) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => gpa.dupeSentinel(u16, std.unicode.utf8ToUtf16LeStringLiteral("\u{fffd}"), 0),
    };
}

/// The window's title.
pub fn setTitle(w: *Window, title: []const u8) Error!void {
    w.bind();
    const wide = try wideTitle(w.gpa, title);
    defer w.gpa.free(wide);
    _ = w32.SetWindowTextW(w.hwnd, wide);
}

/// Its client area's logical size.
pub fn setSize(w: *Window, width: i32, height: i32) Error!void {
    w.bind();
    w.resizeOuter(width, height);
    w.readSize();
}

fn dpi(w: *const Window) u32 {
    const d = w32.GetDpiForWindow(w.hwnd);
    return if (d == 0) 96 else d;
}

/// The outer size for a logical client size at the window's DPI.
fn resizeOuter(w: *Window, width: i32, height: i32) void {
    const d = w.dpi();
    var r: w32.RECT = .{ .right = scaled(width, d), .bottom = scaled(height, d) };
    _ = w32.AdjustWindowRectExForDpi(&r, style, 0, 0, d);
    _ = w32.SetWindowPos(w.hwnd, null, 0, 0, r.right - r.left, r.bottom - r.top, w32.SWP_NOMOVE | w32.SWP_NOZORDER | w32.SWP_NOACTIVATE);
}

fn scaled(logical: i32, d: u32) i32 {
    return @intCast(@divTrunc(@as(i64, @max(logical, 1)) * d + 48, 96));
}

/// Reads the client area's size and DPI; a change queues a `resize`.
fn readSize(w: *Window) void {
    var r: w32.RECT = .{};
    if (w32.GetClientRect(w.hwnd, &r) == 0) return;
    const size: Event.Size = .{ .width = @max(r.right - r.left, 1), .height = @max(r.bottom - r.top, 1), .scale = @as(f32, @floatFromInt(w.dpi())) / 96 };
    if (std.meta.eql(size, w.reported_size)) return;
    w.reported_size = size;
    w.fresh = true;
    w.events.push(.{ .resize = size });
}

/// The next event heard (`wait` fills the queue), oldest first; null: none.
pub fn nextEvent(w: *Window) ?Event {
    return w.events.pop();
}

/// Puts an event in the queue as if the window had heard it.
pub fn inject(w: *Window, e: Event) void {
    w.events.push(e);
}

/// Whether a frame may be drawn now: its time has come.
pub fn canDraw(w: *const Window) bool {
    if (w.retired) return false;
    return !w.gone and w32.GetTickCount64() >= w.next_frame_ms;
}

/// A frame is wanted though nothing was presented (nothing changed): the
/// next one still `frame_ms` away, so an unchanged frame isn't built
/// again at once.
pub fn requestFrame(w: *Window) Error!void {
    const now = w32.GetTickCount64();
    if (w.next_frame_ms <= now) w.next_frame_ms = now + w.frame_time;
}

/// The whole frame must be drawn: nothing shown yet, or resized.
pub fn needsCommit(w: *const Window) bool {
    return w.fresh;
}

/// The frame to draw into, at `reported_size`.
pub fn frame(w: *Window) Error!Buffer {
    const pw = w.reported_size.width;
    const ph = w.reported_size.height;
    if (pw != w.pixel_width or ph != w.pixel_height) {
        const n = @as(usize, @intCast(pw)) * @as(usize, @intCast(ph));
        const fresh = try w.gpa.alloc(u32, n);
        @memset(fresh, 0);
        w.gpa.free(w.pixels);
        w.pixels = fresh;
        w.pixel_width = pw;
        w.pixel_height = ph;
        w.fresh = true;
    }
    return .{ .pixels = w.pixels, .width = pw, .height = ph, .scale = w.reported_size.scale, .stride = @intCast(pw) };
}

/// Puts the frame on the window, only its `damage` (#1066: one
/// `SetDIBitsToDevice` an area) unless it must all go (`needsCommit`,
/// no damage said), and shows the window the first time.
pub fn present(w: *Window, f: Buffer, damage: ?[]const Area) Error!void {
    w.bind();
    if (!w.shown) {
        w.shown = true;
        _ = w32.ShowWindow(w.hwnd, w32.SW_SHOW);
    }
    if (w32.GetDC(w.hwnd)) |dc| {
        if (w.fresh or damage == null) {
            w.blit(dc, f);
        } else for (damage.?) |a| {
            if (pacing.clip(.{ .x = a.x, .y = a.y, .width = a.width, .height = a.height }, f.width, f.height)) |r| blitArea(dc, f, r);
        }
        _ = w32.ReleaseDC(w.hwnd, dc);
    }
    w.fresh = false;
    w.next_frame_ms = w32.GetTickCount64() + w.frame_time;
}

fn blit(w: *const Window, dc: w32.HDC, f: Buffer) void {
    _ = w;
    if (f.pixels.len == 0) return;
    const info: w32.BITMAPINFO = .{ .bmiHeader = .{ .biWidth = f.width, .biHeight = -f.height } }; // top-down
    _ = w32.SetDIBitsToDevice(dc, 0, 0, @intCast(f.width), @intCast(f.height), 0, 0, 0, @intCast(f.height), f.pixels.ptr, &info, w32.DIB_RGB_COLORS);
}

/// One area of the frame onto the window: its rows as a top-down DIB of
/// their own (the frame's width, the area's rows), so the source rect is
/// all of it whatever way Windows counts its rows.
fn blitArea(dc: w32.HDC, f: Buffer, r: pacing.Rect) void {
    const stride: usize = @intCast(f.stride);
    const first = @as(usize, @intCast(r.y)) * stride;
    const info: w32.BITMAPINFO = .{ .bmiHeader = .{ .biWidth = @intCast(stride), .biHeight = -r.height } };
    _ = w32.SetDIBitsToDevice(dc, r.x, r.y, @intCast(r.width), @intCast(r.height), r.x, 0, 0, @intCast(r.height), f.pixels[first..].ptr, &info, w32.DIB_RGB_COLORS);
}

/// The frame time for the monitor the window is on (`EnumDisplaySettingsW`'s
/// refresh rate), read again when it's on another (`force`: anyway, a
/// mode changed); one that can't be read `frame_ms`.
fn readRate(w: *Window, force: bool) void {
    const m = w32.MonitorFromWindow(w.hwnd, w32.MONITOR_DEFAULTTONEAREST);
    if (!force and m == w.monitor) return;
    w.monitor = m;
    w.frame_time = frame_ms;
    var info: w32.MONITORINFOEXW = .{};
    if (m == null or w32.GetMonitorInfoW(m.?, &info) == 0) return;
    info.szDevice[info.szDevice.len - 1] = 0;
    var mode: w32.DEVMODEW = .{};
    if (w32.EnumDisplaySettingsW(@ptrCast(&info.szDevice), w32.ENUM_CURRENT_SETTINGS, &mode) == 0) return;
    w.frame_time = pacing.frameMs(mode.dmDisplayFrequency);
}

/// The pointer's shape over the window (#72): the nearest system
/// cursor (`input.cursorId`), shown at once when the pointer is in the
/// client area and at each `WM_SETCURSOR` there.
pub fn setCursor(w: *Window, c: Cursor) Error!void {
    if (c == w.cursor) return;
    w.cursor = c;
    if (w.pointer_in) _ = w32.SetCursor(w32.LoadCursorW(null, input.cursorId(c)));
}

/// Who draws the window's frame (#228): `.client` takes the system's
/// caption and borders off (`WM_NCCALCSIZE`: the client area is the
/// whole window, inside the screen when maximized) and keeps DWM's
/// shadow and rounded corners (one pixel of its frame under the top
/// row); `.server` puts them back.
pub fn setDecorations(w: *Window, d: WindowFrame.Decorations) Error!void {
    if (d == w.decorations) return;
    w.bind(); // SetWindowPos sends WM_NCCALCSIZE at once
    w.decorations = d;
    const m: w32.MARGINS = if (d == .client) .{ .cyTopHeight = 1 } else .{};
    _ = w32.DwmExtendFrameIntoClientArea(w.hwnd, &m);
    _ = w32.SetWindowPos(w.hwnd, null, 0, 0, 0, 0, w32.SWP_FRAMECHANGED | w32.SWP_NOMOVE | w32.SWP_NOSIZE | w32.SWP_NOZORDER | w32.SWP_NOACTIVATE | w32.SWP_NOOWNERZORDER);
}

/// Where the last frame drew the app's maximize button (pixels), null
/// none: `WM_NCHITTEST` says `HTMAXBUTTON` there, so Windows 11 shows
/// Snap Layouts on it, and its hover and clicks still come to zui.
pub fn setMaximizeButton(w: *Window, r: ?DrawRect) void {
    w.max_button = if (r) |b| .{
        .x = @intFromFloat(@floor(std.math.clamp(b.x, -1e6, 1e6))),
        .y = @intFromFloat(@floor(std.math.clamp(b.y, -1e6, 1e6))),
        .w = @intFromFloat(@ceil(std.math.clamp(b.w, 0, 1e6))),
        .h = @intFromFloat(@ceil(std.math.clamp(b.h, 0, 1e6))),
    } else null;
}

/// Does what the app's title bar or borders ask (#228): a move or a
/// resize is Windows' own loop (`WM_NCLBUTTONDOWN` with the caption's
/// or the edges' hit-test code, so Snap, Win+arrows and the keyboard
/// work as for any window), the pointer leaving zui while it runs;
/// minimize, maximize and restore by `ShowWindow`; fullscreen the
/// monitor's whole rect with no frame; the window menu Windows' own at
/// the point; close a `close` for the app.
// ponytail: the move and size loops, and the window menu, are modal:
// the frame loop waits while they run (Windows repaints the last frame).
pub fn request(w: *Window, r: WindowFrame.Request) Error!void {
    w.bind(); // each sends messages at once
    switch (r) {
        .move => w.systemLoop(decor.ht.caption),
        .resize => |e| if (decor.hitOfEdges(e)) |h| w.systemLoop(h),
        .minimize => _ = w32.ShowWindow(w.hwnd, w32.SW_MINIMIZE),
        .maximize => if (!w.state.fullscreen) {
            _ = w32.ShowWindow(w.hwnd, w32.SW_MAXIMIZE);
        },
        .unmaximize => _ = w32.ShowWindow(w.hwnd, w32.SW_RESTORE),
        .fullscreen => w.enterFullscreen(),
        .unfullscreen => w.leaveFullscreen(),
        .window_menu => |p| w.windowMenu(p),
        .close => w.events.push(.close),
    }
}

fn systemLoop(w: *Window, hit: u32) void {
    var p: w32.POINT = .{};
    if (w32.GetCursorPos(&p) == 0) return;
    w.held = 0;
    _ = w32.ReleaseCapture();
    if (w.pointer_in) {
        w.pointer_in = false;
        w.events.push(.pointer_leave); // Windows has it until the release
    }
    const lo16: u16 = @bitCast(@as(i16, @truncate(p.x)));
    const hi16: u16 = @bitCast(@as(i16, @truncate(p.y)));
    _ = w32.PostMessageW(w.hwnd, w32.WM_NCLBUTTONDOWN, hit, @intCast(@as(u32, hi16) << 16 | lo16));
}

fn enterFullscreen(w: *Window) void {
    if (w.before_fullscreen != null) return;
    var place: w32.WINDOWPLACEMENT = .{};
    if (w32.GetWindowPlacement(w.hwnd, &place) == 0) return;
    var info: w32.MONITORINFOEXW = .{};
    const mon = w32.MonitorFromWindow(w.hwnd, w32.MONITOR_DEFAULTTONEAREST) orelse return;
    if (w32.GetMonitorInfoW(mon, &info) == 0) return;
    const was = w32.GetWindowLongPtrW(w.hwnd, w32.GWL_STYLE);
    w.before_fullscreen = .{ .place = place, .style = was };
    w.state.fullscreen = true;
    _ = w32.SetWindowLongPtrW(w.hwnd, w32.GWL_STYLE, was & ~@as(isize, w32.WS_OVERLAPPEDWINDOW));
    const m = info.rcMonitor;
    _ = w32.SetWindowPos(w.hwnd, null, m.left, m.top, m.right - m.left, m.bottom - m.top, w32.SWP_FRAMECHANGED | w32.SWP_NOOWNERZORDER | w32.SWP_NOZORDER);
}

fn leaveFullscreen(w: *Window) void {
    const b = w.before_fullscreen orelse return;
    w.before_fullscreen = null;
    w.state.fullscreen = false;
    _ = w32.SetWindowLongPtrW(w.hwnd, w32.GWL_STYLE, b.style);
    _ = w32.SetWindowPlacement(w.hwnd, &b.place);
    _ = w32.SetWindowPos(w.hwnd, null, 0, 0, 0, 0, w32.SWP_FRAMECHANGED | w32.SWP_NOMOVE | w32.SWP_NOSIZE | w32.SWP_NOZORDER | w32.SWP_NOOWNERZORDER);
}

fn windowMenu(w: *Window, at: Event.Point) void {
    const menu = w32.GetSystemMenu(w.hwnd, 0) orelse return;
    const on = decor.menuStates(w.state, w.capabilities);
    for ([_]struct { u32, bool }{
        .{ w32.SC_RESTORE, on.restore },   .{ w32.SC_MOVE, on.move },         .{ w32.SC_SIZE, on.size },
        .{ w32.SC_MINIMIZE, on.minimize }, .{ w32.SC_MAXIMIZE, on.maximize },
    }) |item| _ = w32.EnableMenuItem(menu, item[0], w32.MF_BYCOMMAND | @as(u32, if (item[1]) 0 else w32.MF_GRAYED));
    _ = w32.SetMenuDefaultItem(menu, w32.SC_CLOSE, 0);
    var p: w32.POINT = .{ .x = @intFromFloat(std.math.clamp(at.x, -1e6, 1e6)), .y = @intFromFloat(std.math.clamp(at.y, -1e6, 1e6)) };
    _ = w32.ClientToScreen(w.hwnd, &p);
    const cmd = w32.TrackPopupMenu(menu, w32.TPM_RETURNCMD | w32.TPM_RIGHTBUTTON, p.x, p.y, 0, w.hwnd, null);
    // Restore from fullscreen puts back the frame and place it had
    // (review of #228), not Windows' restore of a maximized window.
    if (cmd == w32.SC_RESTORE and w.before_fullscreen != null) {
        w.leaveFullscreen();
    } else if (cmd != 0) _ = w32.PostMessageW(w.hwnd, w32.WM_SYSCOMMAND, @intCast(cmd), 0);
}

/// A non-client message's screen point in the window's pixels.
fn clientPoint(w: *const Window, lparam: w32.LPARAM) w32.POINT {
    const l: usize = @bitCast(lparam);
    var p: w32.POINT = .{ .x = @as(i16, @bitCast(w32.lo(l))), .y = @as(i16, @bitCast(w32.hi(l))) };
    _ = w32.ScreenToClient(w.hwnd, &p);
    return p;
}

/// The app draws the frame and the window isn't fullscreen.
fn ownFrame(w: *const Window) bool {
    return w.decorations == .client and !w.state.fullscreen;
}

/// Whether popups go on windows of their own (#1056): once the window
/// shows, while it isn't minimized or retired.
pub fn canPopup(w: *const Window) bool {
    return w.shown and !w.retired and !w.gone and w32.IsIconic(w.hwnd) == 0;
}

/// Pixels to draw a popup into: its window's, at the window's scale,
/// `x`, `y` its top left in the window's pixels (`showPopups`).
pub const PopupFrame = struct { frame: Buffer, x: i32, y: i32, fresh: bool };

/// Makes the popups `asks` says on windows of their own and drops the
/// rest: one asked again where it was moved if its place changed; a
/// grabbing one Windows ended stays closed while asked. At most
/// `popup.max_popups`.
pub fn syncPopups(w: *Window, asks: []const WindowFrame.Popup) Error!void {
    w.bind();
    if (!w.canPopup()) return w.closePopups();
    var i = w.popups_len;
    while (i > 0) {
        i -= 1;
        const keep = for (asks) |a| {
            if (a.key == w.popups[i].ask.key) break true;
        } else false;
        if (!keep) w.dropPopup(i);
    }
    for (asks) |a| {
        if (w.popupIndex(a.key)) |k| {
            const n = &w.popups[k];
            const moved = !samePlace(n.ask, a);
            n.ask = a;
            if (moved and !n.done) w.placePopup(n);
            continue;
        }
        if (w.popups_len == popup.max_popups) {
            if (!w.popups_warned) log.warn("more than {d} popups asked: the rest left out", .{popup.max_popups});
            w.popups_warned = true;
            continue;
        }
        w.makePopup(a);
    }
}

/// Where the popups are, in the window's pixels (`done`: Windows ended
/// it).
pub fn popupPlaces(w: *Window, gpa: std.mem.Allocator) error{OutOfMemory}![]WindowFrame.Place {
    const out = try gpa.alloc(WindowFrame.Place, w.popups_len);
    const o = w.clientOrigin();
    for (out, w.popups[0..w.popups_len]) |*pl, *n| {
        n.reported = true;
        pl.* = .{ .key = n.ask.key, .done = n.done };
        if (n.done) continue;
        const b = n.placed.box;
        pl.box = .{ .x = @floatFromInt(b.x - o[0]), .y = @floatFromInt(b.y - o[1]), .w = @floatFromInt(b.w), .h = @floatFromInt(b.h) };
    }
    return out;
}

/// The pixels to draw popup `key` into (its window, margin and all); null
/// until a frame was told where it is (`popupPlaces`), and once done.
pub fn popupFrame(w: *Window, key: u64) Error!?PopupFrame {
    const n = &w.popups[w.popupIndex(key) orelse return null];
    if (n.done or n.hwnd == null or !n.reported) return null;
    const at = n.placed.window();
    var fresh = false;
    if (n.width != at.w or n.height != at.h) {
        n.freePixels();
        const info: w32.BITMAPINFO = .{ .bmiHeader = .{ .biWidth = at.w, .biHeight = -at.h } }; // top-down
        var bits: ?*anyopaque = null;
        const dib = w32.CreateDIBSection(null, &info, w32.DIB_RGB_COLORS, &bits, null, 0) orelse return error.OutOfMemory;
        const dc = w32.CreateCompatibleDC(null) orelse {
            _ = w32.DeleteObject(dib);
            return error.OutOfMemory;
        };
        n.dib = dib;
        n.dc = dc;
        n.old = w32.SelectObject(dc, dib);
        const px: [*]u32 = @ptrCast(@alignCast(bits.?));
        n.bits = px[0 .. @as(usize, @intCast(at.w)) * @as(usize, @intCast(at.h))];
        n.width = at.w;
        n.height = at.h;
        fresh = true;
    }
    const o = w.clientOrigin();
    return .{
        .frame = .{ .pixels = n.bits, .width = at.w, .height = at.h, .scale = w.reported_size.scale, .stride = @intCast(at.w) },
        .x = at.x - o[0],
        .y = at.y - o[1],
        .fresh = fresh,
    };
}

/// Puts popup `key`'s pixels on its window (all of them: a layered
/// window takes its whole bitmap), shown the first time without
/// activating it.
pub fn presentPopup(w: *Window, key: u64, f: Buffer, damage: ?[]const Area) Error!void {
    _ = f; // its own pixels, `popupFrame`'s
    _ = damage;
    const n = &w.popups[w.popupIndex(key) orelse return];
    const hwnd = n.hwnd orelse return;
    const dc = n.dc orelse return;
    const at = n.placed.window();
    const blend: w32.BLENDFUNCTION = .{};
    if (w32.UpdateLayeredWindow(hwnd, null, &.{ .x = at.x, .y = at.y }, &.{ .cx = at.w, .cy = at.h }, dc, &.{}, 0, &blend, w32.ULW_ALPHA) == 0) {
        log.info("a popup's pixels not put on it ({d})", .{w32.GetLastError()});
    }
    if (!n.shown) {
        _ = w32.ShowWindow(hwnd, w32.SW_SHOWNOACTIVATE);
        n.shown = true;
    }
}

fn popupIndex(w: *const Window, key: u64) ?usize {
    for (w.popups[0..w.popups_len], 0..) |n, i| if (n.ask.key == key) return i;
    return null;
}

fn samePlace(a: WindowFrame.Popup, b: WindowFrame.Popup) bool {
    return a.parent == b.parent and std.meta.eql(a.anchor, b.anchor) and a.width == b.width and a.height == b.height and
        a.side == b.side and a.gap == b.gap and a.end == b.end and a.margin == b.margin;
}

/// The window's client area's top left on the screen.
fn clientOrigin(w: *const Window) [2]i32 {
    var p: w32.POINT = .{};
    _ = w32.ClientToScreen(w.hwnd, &p);
    return .{ p.x, p.y };
}

/// Where `ask` goes on the screen: on the work area of the monitor its
/// anchor is on.
fn screenPlace(w: *const Window, ask: WindowFrame.Popup) popup.Placed {
    const o = w.clientOrigin();
    // The anchor's middle, as `popup.place` documents (review of #1056).
    const at = popup.onScreen(o, ask.anchor.x + ask.anchor.w / 2, ask.anchor.y + ask.anchor.h / 2);
    const r: w32.RECT = .{ .left = @intFromFloat(at[0]), .top = @intFromFloat(at[1]), .right = @as(i32, @intFromFloat(at[0])) + 1, .bottom = @as(i32, @intFromFloat(at[1])) + 1 };
    var info: w32.MONITORINFOEXW = .{};
    var work: popup.Box = .{ .x = 0, .y = 0, .w = popup.max_side, .h = popup.max_side };
    if (w32.MonitorFromRect(&r, w32.MONITOR_DEFAULTTONEAREST)) |m| if (w32.GetMonitorInfoW(m, &info) != 0) {
        const a = info.rcWork;
        work = .{ .x = a.left, .y = a.top, .w = a.right - a.left, .h = a.bottom - a.top };
    };
    return popup.place(ask, o, work);
}

fn makePopup(w: *Window, ask: WindowFrame.Popup) void {
    const placed = w.screenPlace(ask);
    const at = placed.window();
    const hwnd = w32.CreateWindowExW(w32.WS_EX_LAYERED | w32.WS_EX_TOOLWINDOW | w32.WS_EX_NOACTIVATE, popup_class, std.unicode.utf8ToUtf16LeStringLiteral(""), w32.WS_POPUP, at.x, at.y, at.w, at.h, w.hwnd, null, w32.GetModuleHandleW(null), null) orelse {
        log.info("a popup's window not made ({d}): drawn in the window", .{w32.GetLastError()});
        return;
    };
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWLP_USERDATA, @bitCast(@intFromPtr(w)));
    w.popups[w.popups_len] = .{ .ask = ask, .hwnd = hwnd, .placed = placed };
    w.popups_len += 1;
    w.popup_changes +%= 1;
}

/// Places a popup again (its ask or the window moved).
fn placePopup(w: *Window, n: *Native) void {
    n.placed = w.screenPlace(n.ask);
    const at = n.placed.window();
    if (n.hwnd) |h| _ = w32.SetWindowPos(h, null, at.x, at.y, at.w, at.h, w32.SWP_NOZORDER | w32.SWP_NOACTIVATE | w32.SWP_NOOWNERZORDER);
    n.reported = false;
    w.popup_changes +%= 1;
}

fn dropPopup(w: *Window, i: usize) void {
    const n = &w.popups[i];
    if (n.hwnd != null and n.hwnd == w.pointer_on) w.pointerGone();
    n.destroy();
    std.mem.copyForwards(Native, w.popups[i .. w.popups_len - 1], w.popups[i + 1 .. w.popups_len]);
    w.popups_len -= 1;
}

fn closePopups(w: *Window) void {
    while (w.popups_len > 0) w.dropPopup(w.popups_len - 1);
}

/// Windows ended the grabbing popups (the app lost the keyboard, its
/// frame was pressed): closed, `done` until no longer asked.
fn endGrabs(w: *Window) void {
    for (w.popups[0..w.popups_len]) |*n| if (n.ask.grab and !n.done) {
        if (n.hwnd != null and n.hwnd == w.pointer_on) w.pointerGone();
        n.destroy();
        n.done = true;
        w.popup_changes +%= 1;
    };
}

/// Every popup placed again: the window moved.
fn followWindow(w: *Window) void {
    for (w.popups[0..w.popups_len]) |*n| if (!n.done) w.placePopup(n);
}

/// The pointer left the popup it was on, which goes.
fn pointerGone(w: *Window) void {
    w.pointer_on = null;
    if (w.pointer_in) {
        w.pointer_in = false;
        w.events.push(.pointer_leave);
    }
}

/// A popup window's messages: its pointer the window's at its place
/// there; never activated.
fn popupProc(hwnd: w32.HWND, msg: u32, wparam: w32.WPARAM, lparam: w32.LPARAM) callconv(.winapi) w32.LRESULT {
    const at: usize = @bitCast(w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA));
    if (at == 0) return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const w: *Window = @ptrFromInt(at);
    return w.popupMessage(hwnd, msg, lparam) orelse w32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn popupMessage(w: *Window, hwnd: w32.HWND, msg: u32, lparam: w32.LPARAM) ?w32.LRESULT {
    const n = for (w.popups[0..w.popups_len]) |*n| {
        if (n.hwnd == hwnd) break n;
    } else return null;
    // The popup window's point in the window's pixels.
    const o = w.clientOrigin();
    const win = n.placed.window();
    const p = input.pointOf(lparam);
    const x = p.x + @as(f32, @floatFromInt(win.x - o[0]));
    const y = p.y + @as(f32, @floatFromInt(win.y - o[1]));
    switch (msg) {
        w32.WM_MOUSEACTIVATE => return w32.MA_NOACTIVATE,
        w32.WM_MOUSEMOVE => {
            if (w.pointer_on != hwnd or !w.pointer_in) {
                w.pointer_on = hwnd;
                w.pointer_in = true;
                var t: w32.TRACKMOUSEEVENT = .{ .dwFlags = w32.TME_LEAVE, .hwndTrack = hwnd };
                _ = w32.TrackMouseEvent(&t);
                w.events.push(.{ .pointer_enter = .{ .x = x, .y = y } });
            } else w.events.push(.{ .pointer_motion = .{ .x = x, .y = y } });
            return 0;
        },
        w32.WM_MOUSELEAVE => {
            if (w.pointer_on == hwnd and w.held == 0) w.pointerGone();
            return 0;
        },
        w32.WM_LBUTTONDOWN, w32.WM_LBUTTONUP => return w.buttonAt(.left, msg == w32.WM_LBUTTONDOWN, x, y, hwnd),
        w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP => return w.buttonAt(.right, msg == w32.WM_RBUTTONDOWN, x, y, hwnd),
        w32.WM_MBUTTONDOWN, w32.WM_MBUTTONUP => return w.buttonAt(.middle, msg == w32.WM_MBUTTONDOWN, x, y, hwnd),
        w32.WM_SETCURSOR => {
            if (w32.lo(@bitCast(lparam)) != w32.HTCLIENT) return null;
            _ = w32.SetCursor(w32.LoadCursorW(null, input.cursorId(w.cursor)));
            return 1;
        },
        w32.WM_CAPTURECHANGED => {
            w.held = 0; // as the window's: the next press captures again (review of #1056)
            return 0;
        },
        else => return null,
    }
}

/// Puts `text` on the clipboard (#72). True: other apps see it.
pub fn setClipboard(w: *Window, text: []const u8) clipboard.Error!bool {
    return w.setClipboardData(&.{.{ .mime = formats.text, .data = text }});
}

/// The clipboard's text, in a new allocation; null when it has none.
pub fn readClipboard(w: *Window, gpa: std.mem.Allocator) clipboard.Error!?[]u8 {
    return if (try w.readClipboardData(gpa, &.{formats.text})) |d| d.data else null;
}

/// Puts the same thing on the clipboard in several formats
/// (`clipboard.set`); Windows owns it from then on, past the app's exit.
pub fn setClipboardData(w: *Window, items: []const formats.Item) clipboard.Error!bool {
    try clipboard.set(w.gpa, w.hwnd, items);
    return true;
}

/// The clipboard's data in the first of `wanted` (best first) it has,
/// in a new allocation (`clipboard.read`).
pub fn readClipboardData(w: *Window, gpa: std.mem.Allocator, wanted: []const []const u8) clipboard.Error!?formats.Data {
    return clipboard.read(gpa, w.hwnd, wanted);
}

/// Says where the app's caret is (pixels in the window), for input
/// methods, or null when nothing takes text (#72): the input method is
/// turned off then (the window's context let go: keys type as they
/// are, shortcuts reach the app), on again with a caret, its candidates
/// kept off the caret's line. Its own composition window stays hidden
/// (`WM_IME_SETCONTEXT`): zui draws the preedit in the field.
pub fn setTextInput(w: *Window, area: ?Event.Area) Error!void {
    w.bind();
    const a = area orelse return w.imeOff();
    if (!w.ime_on) {
        _ = w32.ImmAssociateContextEx(w.hwnd, null, w32.IACE_DEFAULT);
        w.ime_on = true;
    }
    const himc = w32.ImmGetContext(w.hwnd) orelse return; // no input method on this desktop
    defer _ = w32.ImmReleaseContext(w.hwnd, himc);
    const x: i32 = @intFromFloat(@round(std.math.clamp(a.x, -1e6, 1e6)));
    const y: i32 = @intFromFloat(@round(std.math.clamp(a.y, -1e6, 1e6)));
    const h: i32 = @intFromFloat(@round(std.math.clamp(a.h, 0, 1e6)));
    const wd: i32 = @intFromFloat(@round(std.math.clamp(a.w, 0, 1e6)));
    _ = w32.ImmSetCompositionWindow(himc, &.{ .dwStyle = w32.CFS_POINT, .ptCurrentPos = .{ .x = x, .y = y } });
    _ = w32.ImmSetCandidateWindow(himc, &.{
        .dwStyle = w32.CFS_EXCLUDE,
        .ptCurrentPos = .{ .x = x, .y = y + h },
        .rcArea = .{ .left = x, .top = y, .right = x + @max(wd, 1), .bottom = y + h },
    });
}

fn imeOff(w: *Window) void {
    if (!w.ime_on) return;
    _ = w32.ImmAssociateContext(w.hwnd, null);
    w.ime_on = false;
}

/// `WM_IME_SETCONTEXT`'s flags without the input method's own
/// composition window.
fn withoutComposition(lparam: w32.LPARAM) w32.LPARAM {
    return @bitCast(@as(usize, @bitCast(lparam)) & ~w32.ISC_SHOWUICOMPOSITIONWINDOW);
}

/// The most UTF-16 units of a composition read (its text and result).
const max_composition = 4096;

/// An input method's composition string `index` (`GCS_COMPSTR`,
/// `GCS_RESULTSTR`) into `buf`, cut at its length.
fn composition(himc: w32.HIMC, index: u32, buf: *[max_composition]u16) []const u16 {
    const n = w32.ImmGetCompositionStringW(himc, index, buf, @sizeOf(@TypeOf(buf.*)));
    if (n <= 0) return buf[0..0];
    return buf[0..@min(@as(usize, @intCast(n)) / 2, buf.len)];
}

/// `WM_IME_COMPOSITION`: text composed as `text` events, the text
/// being composed as a `preedit` (empty once there's none).
fn imeComposition(w: *Window, lparam: w32.LPARAM) void {
    const himc = w32.ImmGetContext(w.hwnd) orelse return;
    defer _ = w32.ImmReleaseContext(w.hwnd, himc);
    const flags: usize = @bitCast(lparam);
    var buf: [max_composition]u16 = undefined;
    if (flags & w32.GCS_RESULTSTR != 0) {
        // As few text events as it fits, not one a character: a long
        // commit fits the queue (review of #72).
        var text: [max_composition * 3]u8 = undefined;
        w.events.pushText(input.resultText(composition(himc, w32.GCS_RESULTSTR, &buf), &text));
    }
    if (flags & w32.GCS_COMPSTR != 0) {
        const units = composition(himc, w32.GCS_COMPSTR, &buf);
        const caret = if (flags & w32.GCS_CURSORPOS != 0) w32.ImmGetCompositionStringW(himc, w32.GCS_CURSORPOS, null, 0) else -1;
        w.events.push(.{ .preedit = input.preeditOf(units, if (caret >= 0) @intCast(caret) else null) });
    } else if (flags & w32.GCS_RESULTSTR != 0) w.events.push(.{ .preedit = .init("", null) });
}

/// Waits for messages, the waker, or `timeout_ms` (null: as long as
/// it takes; cut to the next frame's time when one is wanted), then
/// handles the messages waiting. True when something came.
pub fn wait(w: *Window, timeout_ms: ?i32) Error!bool {
    w.bind();
    if (w.anyEvents()) return true;
    var ms: u32 = if (timeout_ms) |t| @intCast(@max(t, 0)) else w32.INFINITE;
    // Up to the next frame's time of any window, whatever was asked: a
    // loop still dirty after a present draws again then (#70 review).
    const now = w32.GetTickCount64();
    if (!w.retired and w.next_frame_ms > now) ms = @min(ms, @as(u32, @intCast(@min(w.next_frame_ms - now, w.frame_time))));
    for (w.others.items) |o| if (o.next_frame_ms > now) {
        ms = @min(ms, @as(u32, @intCast(@min(o.next_frame_ms - now, o.frame_time))));
    };
    var handles: [2 + Sources.max_handles]w32.HANDLE = undefined;
    var n: u32 = 0;
    for ([_]?w32.HANDLE{ w.wake_event, w.watch_events[0] }) |h| if (h) |x| {
        handles[n] = x;
        n += 1;
    };
    const app_from = n;
    for (w.app_handles[0..w.app_handles_len]) |h| {
        handles[n] = h;
        n += 1;
    }
    const r = w32.MsgWaitForMultipleObjectsEx(n, if (n > 0) &handles else null, ms, w32.QS_ALLINPUT, w32.MWMO_INPUTAVAILABLE);
    if (r >= w32.WAIT_OBJECT_0 + app_from and r < w32.WAIT_OBJECT_0 + n) w.app_signalled = handles[r - w32.WAIT_OBJECT_0];
    w.pump();
    return w.anyEvents() or r < w32.WAIT_OBJECT_0 + n;
}

/// Any of the app's windows has events waiting.
fn anyEvents(w: *const Window) bool {
    if (w.events.len > 0 or w.accessAsked()) return true;
    for (w.others.items) |o| if (o.events.len > 0 or o.accessAsked()) return true;
    return false;
}

/// Review of #331: a client's request taken after the turn took the others (one calling back in while events were
/// raised): the next turn comes without waiting for other input.
fn accessAsked(w: *const Window) bool {
    return if (w.automation) |p| p.requests.items.len > 0 else false;
}

/// Handles every message waiting, without blocking.
fn pump(_: *Window) void {
    var msg: w32.MSG = .{};
    while (w32.PeekMessageW(&msg, null, 0, 0, w32.PM_REMOVE) != 0) {
        // #1062: a hotkey bound with no window comes to the thread's queue.
        if (msg.message == services.WM_HOTKEY and msg.hwnd == null) {
            services.hear(msg.wParam);
            continue;
        }
        _ = w32.TranslateMessage(&msg);
        _ = w32.DispatchMessageW(&msg);
    }
}

fn windowProc(hwnd: w32.HWND, msg: u32, wparam: w32.WPARAM, lparam: w32.LPARAM) callconv(.winapi) w32.LRESULT {
    const at: usize = @bitCast(w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA));
    if (at == 0) return w32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const w: *Window = @ptrFromInt(at);
    return w.handle(msg, wparam, lparam) orelse w32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

/// What a message does; null: Windows' default.
fn handle(w: *Window, msg: u32, wparam: w32.WPARAM, lparam: w32.LPARAM) ?w32.LRESULT {
    if (w.retired and msg != w32.WM_DESTROY) return null; // hidden: hears nothing (#1055)
    switch (msg) {
        w32.WM_CLOSE => {
            w.events.push(.close); // the app decides (`Ui.confirm_close`)
            return 0;
        },
        w32.WM_DESTROY => {
            w.gone = true;
            return 0;
        },
        wm_getobject => {
            // #331: UI Automation's provider; other object ids (MSAA's) are Windows' own.
            const object: i32 = @truncate(lparam);
            if (object != uia_provider.root_object_id or w.retired) return null;
            if (w.automation == null) w.automation = uia_provider.Provider.create(w.gpa, w.hwnd);
            const p = w.automation orelse return null;
            return p.answer(wparam, lparam);
        },
        w32.WM_SIZE => {
            if (wparam == w32.SIZE_MAXIMIZED) w.state.maximized = true;
            if (wparam == w32.SIZE_RESTORED) w.state.maximized = false;
            w.readSize();
            return 0;
        },
        w32.WM_DPICHANGED => {
            // The size Windows suggests at the new DPI, then the scale.
            const r: *const w32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            _ = w32.SetWindowPos(w.hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, w32.SWP_NOZORDER | w32.SWP_NOACTIVATE);
            w.readSize();
            w.readRate(false);
            return 0;
        },
        w32.WM_MOVE => {
            w.followWindow(); // popups move with it (#1056)
            w.readRate(false); // on another monitor: its rate (#1066)
            return 0;
        },
        w32.WM_DISPLAYCHANGE => {
            w.readRate(true);
            return null;
        },
        w32.WM_ERASEBKGND => return 1, // the frame covers it
        w32.WM_PAINT => {
            var ps: w32.PAINTSTRUCT = .{};
            if (w32.BeginPaint(w.hwnd, &ps)) |dc| {
                if (w.pixels.len > 0 and !w.fresh) w.blit(dc, .{ .pixels = w.pixels, .width = w.pixel_width, .height = w.pixel_height, .scale = w.reported_size.scale, .stride = @intCast(w.pixel_width) });
                _ = w32.EndPaint(w.hwnd, &ps);
            }
            return 0; // a frame still to come (`fresh`) is the loop's to draw
        },
        w32.WM_SETFOCUS => {
            w.activated = true;
            w.events.push(.keyboard_enter);
            return 0;
        },
        w32.WM_KILLFOCUS => {
            w.endGrabs(); // another app (or window) took the keyboard: menus close (#1056)
            w.activated = false;
            w.events.push(.keyboard_leave);
            return 0;
        },
        w32.WM_MOUSEMOVE => {
            const p = input.pointOf(lparam);
            if (w.pointer_on != null) {
                w.pointer_on = null; // back from a popup
                w.pointer_in = false;
            }
            if (!w.pointer_in) {
                w.pointer_in = true;
                var t: w32.TRACKMOUSEEVENT = .{ .dwFlags = w32.TME_LEAVE, .hwndTrack = w.hwnd };
                _ = w32.TrackMouseEvent(&t);
                w.events.push(.{ .pointer_enter = .{ .x = p.x, .y = p.y } });
            } else w.events.push(.{ .pointer_motion = .{ .x = p.x, .y = p.y } });
            return 0;
        },
        w32.WM_MOUSELEAVE => {
            if (w.pointer_on != null) return 0; // onto a popup: its enter said so
            w.pointer_in = false;
            w.events.push(.pointer_leave);
            return 0;
        },
        w32.WM_LBUTTONDOWN, w32.WM_LBUTTONUP => return w.button(.left, msg == w32.WM_LBUTTONDOWN, lparam),
        w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP => return w.button(.right, msg == w32.WM_RBUTTONDOWN, lparam),
        w32.WM_MBUTTONDOWN, w32.WM_MBUTTONUP => return w.button(.middle, msg == w32.WM_MBUTTONDOWN, lparam),
        w32.WM_XBUTTONDOWN, w32.WM_XBUTTONUP => {
            _ = w.button(if (w32.hi(wparam) == 1) .back else .forward, msg == w32.WM_XBUTTONDOWN, lparam);
            return 1; // XBUTTON messages answer TRUE
        },
        w32.WM_MOUSEWHEEL, w32.WM_MOUSEHWHEEL => {
            const horizontal = msg == w32.WM_MOUSEHWHEEL;
            const s = input.scrollOf(@bitCast(w32.hi(wparam)), horizontal, w.reported_size.scale);
            w.events.push(.{ .scroll = .{
                .x = if (horizontal) s.px else 0,
                .y = if (horizontal) 0 else s.px,
                .steps_x = if (horizontal) s.steps else 0,
                .steps_y = if (horizontal) 0 else s.steps,
                .source = if (horizontal) .wheel_tilt else .wheel,
                .mods = mods(),
            } });
            return 0;
        },
        w32.WM_KEYDOWN, w32.WM_KEYUP, w32.WM_SYSKEYDOWN, w32.WM_SYSKEYUP => {
            const down = msg == w32.WM_KEYDOWN or msg == w32.WM_SYSKEYDOWN;
            const s = input.strokeOf(lparam);
            if (wparam == w32.VK_PACKET) return null; // a character sent as a key: its WM_CHAR follows
            // Alt+F4 stays Windows': it closes the window (WM_CLOSE).
            if (msg == w32.WM_SYSKEYDOWN and wparam == w32.VK_F4) return null;
            // Alt+Space opens the window menu, Windows' (#228).
            if ((msg == w32.WM_SYSKEYDOWN or msg == w32.WM_SYSKEYUP) and wparam == ' ') return null;
            w.events.push(.{ .key = .{ .sym = input.keyOf(@intCast(wparam), s), .code = s.code, .mods = mods(), .pressed = down, .repeat = down and s.repeat } });
            // Not Windows' default for Alt keys: F10 or Alt alone would
            // put the window's menu in keyboard mode, Alt+letter beep.
            return 0;
        },
        w32.WM_CHAR => {
            var out: [2]u21 = undefined;
            for (w.utf16.feed(@truncate(wparam), &out)) |cp| {
                if (!input.isText(cp)) continue;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch continue;
                w.events.pushText(buf[0..n]);
            }
            return 0;
        },
        w32.WM_SYSCHAR => return if (wparam == ' ') null else 0, // Alt+letter: a shortcut, its key came already; Alt+Space the window menu
        w32.WM_SETTINGCHANGE, w32.WM_THEMECHANGED, w32.WM_DWMCOLORIZATIONCOLORCHANGED => {
            w.system_changes +%= 1;
            return null; // Windows' default too
        },
        w32.WM_NCCALCSIZE => {
            if (!w.ownFrame() or wparam == 0) return null;
            // The whole window is the client area; maximized, Windows
            // puts its frame past the screen's edges: kept inside.
            if (w32.IsZoomed(w.hwnd) != 0) {
                const params: *w32.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lparam)));
                const d = w.dpi();
                const pad = w32.GetSystemMetricsForDpi(w32.SM_CXPADDEDBORDER, d);
                const fx = w32.GetSystemMetricsForDpi(w32.SM_CXFRAME, d) + pad;
                const fy = w32.GetSystemMetricsForDpi(w32.SM_CYFRAME, d) + pad;
                const r = &params.rgrc[0];
                r.left += fx;
                r.right -= fx;
                r.top += fy;
                r.bottom -= fy;
            }
            return 0;
        },
        w32.WM_NCHITTEST => {
            if (!w.ownFrame()) return null;
            const p = w.clientPoint(lparam);
            return decor.hitTest(p.x, p.y, w.max_button);
        },
        w32.WM_NCMOUSEMOVE => {
            // Only the button zui draws: a frame of Windows' own keeps
            // its caption buttons (review of #228).
            if (!w.ownFrame() or wparam != decor.ht.maxbutton) return null;
            const p = w.clientPoint(lparam);
            const at: Event.Point = .{ .x = @floatFromInt(p.x), .y = @floatFromInt(p.y) };
            if (!w.pointer_in) {
                w.pointer_in = true;
                var t: w32.TRACKMOUSEEVENT = .{ .dwFlags = w32.TME_LEAVE | w32.TME_NONCLIENT, .hwndTrack = w.hwnd };
                _ = w32.TrackMouseEvent(&t);
                w.events.push(.{ .pointer_enter = at });
            } else w.events.push(.{ .pointer_motion = at });
            return 0;
        },
        w32.WM_NCMOUSELEAVE => {
            if (!w.ownFrame()) return null;
            if (w.pointer_in and w.held == 0) {
                w.pointer_in = false;
                w.events.push(.pointer_leave);
            }
            return 0;
        },
        w32.WM_NCLBUTTONDOWN, w32.WM_NCLBUTTONDBLCLK, w32.WM_NCLBUTTONUP => {
            if (msg == w32.WM_NCLBUTTONDOWN) w.endGrabs(); // the frame pressed: outside the menus (#1056)
            if (!w.ownFrame() or wparam != decor.ht.maxbutton) return null; // a move or size loop, or Windows' own caption: Windows'
            const p = w.clientPoint(lparam);
            w.events.push(.{ .pointer_button = .{ .button = .left, .pressed = msg != w32.WM_NCLBUTTONUP, .x = @floatFromInt(p.x), .y = @floatFromInt(p.y), .mods = mods() } });
            return 0;
        },
        w32.WM_SETCURSOR => {
            if (w32.lo(@bitCast(lparam)) != w32.HTCLIENT) return null; // borders, the caption: Windows'
            _ = w32.SetCursor(w32.LoadCursorW(null, input.cursorId(w.cursor)));
            return 1;
        },
        w32.WM_IME_SETCONTEXT => return w32.DefWindowProcW(w.hwnd, msg, wparam, withoutComposition(lparam)),
        w32.WM_IME_STARTCOMPOSITION => return 0, // no composition window of the input method's
        w32.WM_IME_COMPOSITION => {
            w.imeComposition(lparam);
            return 0; // handled: no WM_IME_CHAR, no WM_CHAR for the result
        },
        w32.WM_IME_ENDCOMPOSITION => {
            w.events.push(.{ .preedit = .init("", null) });
            return 0;
        },
        // #1057 review: the window's own procedure starts the drag out `startDrag` posted.
        drag_message => {
            w.runDrag();
            return 0;
        },
        w32.WM_CAPTURECHANGED => {
            // Another window took the pointer while buttons were held:
            // their releases go there, so the next press captures again.
            w.held = 0;
            return 0;
        },
        else => return null,
    }
}

/// #1060: another launch handed over: the window comes to the front (that launch let it,
/// `AllowSetForegroundWindow`), restored if minimized. Tokens are Linux's: unread.
pub fn activateLaunch(w: *Window, token: []const u8, startup_id: []const u8) Error!void {
    _ = token;
    _ = startup_id;
    if (w32.IsIconic(w.hwnd) != 0) _ = w32.ShowWindow(w.hwnd, w32.SW_RESTORE);
    _ = w32.SetForegroundWindow(w.hwnd);
}

/// #1057: the message that starts a drag out, posted by `startDrag` so it runs after the frame.
const drag_message = w32.WM_APP + 1;

/// What a drag over the window does (`ole.Target`'s hook): events for the app, the effect from what it takes.
fn dropHook(hwnd: w32.HWND, note: ole.Note) u32 {
    const at: usize = @bitCast(w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA));
    if (at == 0) return ole.effect_none;
    const w: *Window = @ptrFromInt(at);
    if (w.retired or w.gone) return ole.effect_none;
    return w.dropNote(note);
}

fn dropNote(w: *Window, note: ole.Note) u32 {
    switch (note) {
        .enter => |e| {
            w.accepted = null;
            w.drag_decided = false;
            w.drag_offers = e.offers;
            w.drag_at = .{ .x = e.x, .y = e.y };
            w.events.push(.{ .drag_enter = .{ .x = e.x, .y = e.y, .uris = e.offers.uris, .text = e.offers.text, .png = e.offers.png, .own = e.own } });
            return if (e.own) ole.effect_copy | ole.effect_move else w.dropEffect();
        },
        .over => |o| {
            const p: Event.Point = .{ .x = o.x, .y = o.y };
            if (w.drag_at == null or w.drag_at.?.x != p.x or w.drag_at.?.y != p.y) w.events.push(.{ .drag_motion = p });
            w.drag_at = p;
            return if (ole.outgoing) ole.effect_copy | ole.effect_move else w.dropEffect();
        },
        .leave => {
            w.drag_at = null;
            w.events.push(.drag_leave);
            return ole.effect_none;
        },
        .drop => |d| {
            w.drag_at = null;
            // The app's own: no data (its windows have it, as on Wayland and X11).
            if (d.own) {
                w.events.push(.{ .drop = .{ .x = d.x, .y = d.y } });
                return ole.effect_copy | ole.effect_move;
            }
            // Review: dropped before any frame heard the drag (enter and drop in one turn): read as every kind it
            // offers, which `Ui` keeps for whichever target takes one (OLE's data is only there during `Drop`).
            var kinds: [3]ole.Kind = undefined;
            var n: usize = 0;
            if (w.drag_decided) {
                if (w.accepted) |k| {
                    kinds[0] = k;
                    n = 1;
                }
            } else {
                for ([_]struct { bool, ole.Kind }{ .{ w.drag_offers.uris, .uris }, .{ w.drag_offers.png, .png }, .{ w.drag_offers.text, .text } }) |o| if (o[0]) {
                    kinds[n] = o[1];
                    n += 1;
                };
            }
            var kept: usize = 0;
            w.drops_made +%= 1;
            for (kinds[0..n]) |kind| {
                const data = ole.read(w.gpa, d.data, kind) catch null orelse continue;
                if (w.drops_len == w.drops.len) w.takeDrop(); // ponytail: the oldest goes, as headless
                w.drops[w.drops_len] = .{ .kind = switch (kind) {
                    .uris => "text/uri-list",
                    .text => "text/plain",
                    .png => "image/png",
                }, .data = data };
                w.drop_of[w.drops_len] = w.drops_made;
                w.drops_len += 1;
                kept += 1;
            }
            if (kept == 0) {
                w.events.push(.drag_leave);
                return ole.effect_none;
            }
            w.events.push(.{ .drop = .{ .x = d.x, .y = d.y } });
            return ole.effect_copy;
        },
    }
}

fn dropEffect(w: *const Window) u32 {
    return if (w.accepted != null) ole.effect_copy else ole.effect_none;
}

/// The kind the app takes from the drag over the window (null: none): what a drop is read as, and the effect
/// shown. A kind zui doesn't read from other apps is none.
pub fn acceptDrag(w: *Window, kind: ?[]const u8) Error!void {
    w.drag_decided = true;
    const k = event.dropKind(kind orelse "");
    w.accepted = if (std.mem.eql(u8, k, "text/uri-list")) .uris else if (std.mem.eql(u8, k, "text/plain")) .text else if (std.mem.eql(u8, k, "image/png")) .png else null;
}

/// The oldest drop the app hasn't taken.
pub fn dropData(w: *const Window) ?event.Dropped {
    if (w.drops_len == 0) return null;
    return w.drops[0];
}

/// Forgets the oldest drop's oldest kind: the app has it.
pub fn takeDrop(w: *Window) void {
    if (w.drops_len == 0) return;
    w.gpa.free(w.drops[0].data);
    std.mem.copyForwards(event.Dropped, w.drops[0 .. w.drops_len - 1], w.drops[1..w.drops_len]);
    std.mem.copyForwards(u32, w.drop_of[0 .. w.drops_len - 1], w.drop_of[1..w.drops_len]);
    w.drops_len -= 1;
}

/// How many of the waiting entries are the oldest drop's (#1057 review: one read as every kind it offered).
pub fn dropKinds(w: *const Window) usize {
    var n: usize = 0;
    while (n < w.drops_len and w.drop_of[n] == w.drop_of[0]) n += 1;
    return n;
}

/// Hands the app's drag to other apps (#1057): `items` its formats, `actions` what they may do. Only while the
/// left button is held (else false); started once the frame is done (`DoDragDrop`, modal), its end a `drag_end`.
/// ponytail: no drag picture (`IDragSourceHelper`); the cursor shows the drag.
pub fn startDrag(w: *Window, items: []const formats.Item, actions: Event.DragActions, icon: ?Bitmap) (Error || formats.Error)!bool {
    _ = icon;
    if (w.held & 1 == 0) return false;
    const data = ole.Data.init(w.gpa, items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidFormat => return error.InvalidFormat,
    } orelse return false;
    w.cancelDrag();
    w.drag_out = .{ .data = data, .ok = ole.allowed(actions.copy, actions.move, actions.ask) };
    if (w32.PostMessageW(w.hwnd, drag_message, 0, 0) == 0) {
        w.cancelDrag();
        return false;
    }
    return true;
}

/// Cancels a drag out not yet started, with no `drag_end` (one under way ends by Escape, in Windows' loop).
pub fn cancelDrag(w: *Window) void {
    const o = w.drag_out orelse return;
    o.data.release();
    w.drag_out = null;
}

fn runDrag(w: *Window) void {
    const o = w.drag_out orelse return;
    w.drag_out = null;
    defer o.data.release();
    // Windows' loop takes the pointer: ours is let go, as a move of the window does.
    w.held = 0;
    _ = w32.ReleaseCapture();
    if (w.pointer_in) {
        w.pointer_in = false;
        w.events.push(.pointer_leave);
    }
    const end = ole.drag(o.data, o.ok);
    w.events.push(.{ .drag_end = switch (end) {
        .cancelled => .cancelled,
        .copy => .copy,
        .move => .move,
    } });
}

fn button(w: *Window, b: Event.MouseButton, down: bool, lparam: w32.LPARAM) w32.LRESULT {
    const p = input.pointOf(lparam);
    return w.buttonAt(b, down, p.x, p.y, w.hwnd);
}

/// A button at a point in the window's pixels; `capture` (the window or
/// a popup's) takes the pointer while buttons are held.
fn buttonAt(w: *Window, b: Event.MouseButton, down: bool, x: f32, y: f32, capture: w32.HWND) w32.LRESULT {
    const bit: u8 = @as(u8, 1) << @backingInt(b);
    if (down) {
        if (w.held == 0) _ = w32.SetCapture(capture); // a drag past the edge stays ours
        w.held |= bit;
    } else {
        w.held &= ~bit;
        if (w.held == 0) _ = w32.ReleaseCapture();
    }
    w.events.push(.{ .pointer_button = .{ .button = b, .pressed = down, .x = x, .y = y, .mods = mods() } });
    return 0;
}

fn downNow(vk: i32) bool {
    return w32.GetKeyState(vk) < 0; // the high bit: down
}

fn lockedNow(vk: i32) bool {
    return w32.GetKeyState(vk) & 1 != 0;
}

/// The modifiers held now, as the message being handled saw them.
fn mods() keys.Mods {
    return input.modsOf(.{
        .shift = downNow(w32.VK_SHIFT),
        .ctrl = downNow(w32.VK_CONTROL),
        .alt = downNow(w32.VK_MENU),
        .super = downNow(w32.VK_LWIN) or downNow(w32.VK_RWIN),
        .caps_lock = lockedNow(w32.VK_CAPITAL),
        .num_lock = lockedNow(w32.VK_NUMLOCK),
        .alt_gr = downNow(w32.VK_RMENU) and downNow(w32.VK_LCONTROL),
    });
}

const testing = std.testing;

fn skipOffWindows() !void {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
}

// Messages sent to the window are handled at once (`SendMessageW`), as
// Windows delivers input: what they become, in order.
test "#70: a window opens at its logical size, unshown; messages become events" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 320, 200);
    defer w.close();
    const first = w.nextEvent().?;
    try testing.expect(first.resize.width >= 320 and first.resize.height >= 200);
    try testing.expect(!w.shown);
    w.bind();
    _ = w32.SendMessageW(w.hwnd, w32.WM_MOUSEMOVE, 0, (20 << 16) | 10);
    _ = w32.SendMessageW(w.hwnd, w32.WM_MOUSEMOVE, 0, (21 << 16) | 11);
    _ = w32.SendMessageW(w.hwnd, w32.WM_LBUTTONDOWN, 1, (21 << 16) | 11);
    _ = w32.SendMessageW(w.hwnd, w32.WM_LBUTTONUP, 0, (21 << 16) | 11);
    _ = w32.SendMessageW(w.hwnd, w32.WM_KEYDOWN, 0x41, 0x001e0001);
    _ = w32.SendMessageW(w.hwnd, w32.WM_CHAR, 'a', 0x001e0001);
    _ = w32.SendMessageW(w.hwnd, w32.WM_CHAR, 0xd83d, 0);
    _ = w32.SendMessageW(w.hwnd, w32.WM_CHAR, 0xde00, 0);
    _ = w32.SendMessageW(w.hwnd, w32.WM_CHAR, 0x08, 0); // Backspace: a key, not text
    _ = w32.SendMessageW(w.hwnd, w32.WM_MOUSEWHEEL, @as(usize, 120) << 16, 0);
    _ = w32.SendMessageW(w.hwnd, w32.WM_CLOSE, 0, 0);
    try testing.expectEqual(Event.Point{ .x = 10, .y = 20 }, w.nextEvent().?.pointer_enter);
    try testing.expectEqual(Event.Point{ .x = 11, .y = 21 }, w.nextEvent().?.pointer_motion);
    const down = w.nextEvent().?.pointer_button;
    try testing.expect(down.button == .left and down.pressed and down.x == 11);
    try testing.expect(!w.nextEvent().?.pointer_button.pressed);
    const key = w.nextEvent().?.key;
    try testing.expect(key.sym == .a and key.pressed and key.code == 0x1e);
    try testing.expectEqualStrings("a", w.nextEvent().?.text.slice());
    try testing.expectEqualStrings("😀", w.nextEvent().?.text.slice());
    const s = w.nextEvent().?.scroll;
    try testing.expect(s.y < 0 and s.steps_y == -1 and s.source == .wheel);
    try testing.expect(w.nextEvent().? == .close);
    try testing.expect(w.nextEvent() == null);
    try testing.expect(!w.gone); // a close asks; the app decides
}

test "#70: a frame is drawn into the window's pixels and shows it; frames are paced" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    const f = try w.frame();
    try testing.expectEqual(@as(usize, @intCast(f.width * f.height)), f.pixels.len);
    try testing.expect(w.needsCommit());
    @memset(f.pixels, 0xff336699);
    try w.present(f, null);
    try testing.expect(w.shown and !w.needsCommit());
    try testing.expect(!w.canDraw()); // within frame_ms of the last
    try w.requestFrame();
    // Showing it queued messages (focus, size): the waits end on them
    // first, then once the next frame may be drawn, never past a second.
    const start = w32.GetTickCount64();
    while (!w.canDraw()) {
        _ = try w.wait(1000);
        while (w.nextEvent()) |_| {}
        try testing.expect(w32.GetTickCount64() - start < 1000);
    }
}

test "#70 review: a frame asked with nothing presented waits its time too" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    const f = try w.frame();
    try w.present(f, null);
    const start = w32.GetTickCount64();
    while (!w.canDraw()) {
        _ = try w.wait(1000);
        while (w.nextEvent()) |_| {}
        try testing.expect(w32.GetTickCount64() - start < 1000);
    }
    try w.requestFrame(); // redraw with nothing changed: no present
    try testing.expect(!w.canDraw()); // paced all the same
}

test "#70 review: after a present the next wait ends once a frame may be drawn" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    const f = try w.frame();
    try w.present(f, null);
    const start = w32.GetTickCount64();
    while (!w.canDraw()) {
        _ = try w.wait(5000); // the app's loop still dirty: it asks nothing more
        while (w.nextEvent()) |_| {}
        try testing.expect(w32.GetTickCount64() - start < 1000);
    }
}

test "#71 review: capture taken by another window forgets the buttons held" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    w.held = 1;
    _ = w.handle(w32.WM_CAPTURECHANGED, 0, 0);
    try testing.expectEqual(0, w.held);
}

test "#1059: the desktop's settings read from Windows; each settings message counts" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    const s = w.systemSettings().?;
    // What a runner has varies: what it says must be what Windows can say.
    if (s.caret_blink_ms) |ms| try testing.expect(ms > 0 and ms <= 2 * system.max_ms);
    if (s.double_click_ms) |ms| try testing.expect(ms > 0 and ms <= system.max_ms);
    try testing.expect(s.contrast != null); // SPI_GETHIGHCONTRAST always answers
    const before = w.system_changes;
    _ = w.handle(w32.WM_SETTINGCHANGE, 0, 0);
    _ = w.handle(w32.WM_THEMECHANGED, 0, 0);
    _ = w.handle(w32.WM_DWMCOLORIZATIONCOLORCHANGED, 0, 0);
    try testing.expectEqual(before +% 3, w.system_changes);
}

test "#70: the waker's event ends a wait from another thread" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    while (w.nextEvent()) |_| {}
    const ev = w32.CreateEventW(null, 1, 0, null).?;
    defer _ = w32.CloseHandle(ev);
    w.wake_event = ev;
    const t = try std.Thread.spawn(.{}, struct {
        fn set(e: w32.HANDLE) void {
            _ = w32.SetEvent(e);
        }
    }.set, .{ev});
    defer t.join();
    // Messages may end a wait first; the event ends one well before its
    // 10 s.
    const start = w32.GetTickCount64();
    while (w32.WaitForSingleObject(ev, 0) != w32.WAIT_OBJECT_0) {
        _ = try w.wait(10_000);
        try testing.expect(w32.GetTickCount64() - start < 5000);
    }
    _ = try w.wait(10_000); // set: ends at once
    try testing.expect(w32.GetTickCount64() - start < 5000);
}

test "#1066: frames paced by the monitor's refresh rate" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    var mode: w32.DEVMODEW = .{};
    const hz: u32 = if (w32.EnumDisplaySettingsW(null, w32.ENUM_CURRENT_SETTINGS, &mode) != 0) mode.dmDisplayFrequency else 0;
    try testing.expectEqual(pacing.frameMs(hz), w.frame_time); // one monitor here
    try testing.expect(w.monitor != null);
    const f = try w.frame();
    try w.present(f, null);
    try testing.expect(w.next_frame_ms -| w32.GetTickCount64() <= w.frame_time);
}

test "#1066: a present puts only its damage; the rest of the window keeps what was there" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    for (0..5) |_| _ = try w.wait(0);
    while (w.nextEvent()) |_| {}
    var f = try w.frame();
    @memset(f.pixels, 0xffff0000); // red
    try w.present(f, null);
    for (0..5) |_| _ = try w.wait(0); // its paints handled
    const dc = w32.GetDC(w.hwnd).?;
    defer _ = w32.ReleaseDC(w.hwnd, dc);
    if (w32.GetPixel(dc, 30, 30) == w32.CLR_INVALID) return error.SkipZigTest; // no desktop to read back
    try testing.expectEqual(0x0000ff, w32.GetPixel(dc, 30, 30)); // COLORREF: 0x00BBGGRR
    f = try w.frame();
    try testing.expect(!w.needsCommit());
    @memset(f.pixels, 0xff0000ff); // blue, all of it
    try w.present(f, &.{ .{ .x = 10, .y = 10, .width = 8, .height = 6 }, .{ .x = -4, .y = 40, .width = 8, .height = 4 } });
    try testing.expectEqual(0xff0000, w32.GetPixel(dc, 12, 12));
    try testing.expectEqual(0xff0000, w32.GetPixel(dc, 17, 15));
    try testing.expectEqual(0xff0000, w32.GetPixel(dc, 0, 41)); // held to the frame
    try testing.expectEqual(0x0000ff, w32.GetPixel(dc, 18, 12)); // past it: as it was
    try testing.expectEqual(0x0000ff, w32.GetPixel(dc, 12, 16));
    try testing.expectEqual(0x0000ff, w32.GetPixel(dc, 30, 30));
    try testing.expectEqual(0x0000ff, w32.GetPixel(dc, 4, 41));
}

test "#1064: one of the app's handles signalled ends a wait" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    for (0..5) |_| _ = try w.wait(0);
    while (w.nextEvent()) |_| {}
    const ev = w32.CreateEventW(null, 1, 1, null).?; // set from the start
    defer _ = w32.CloseHandle(ev);
    w.app_handles[0] = ev;
    w.app_handles_len = 1;
    // Messages coming may end a wait first (a desktop's paints); the
    // handle ends one soon after, well before the 4 s each would take.
    const start = w32.GetTickCount64();
    var heard = false;
    for (0..20) |_| if (try w.wait(4000)) {
        heard = true;
        break;
    };
    try testing.expect(heard);
    try testing.expect(w32.GetTickCount64() - start < 2000);
}

test "#1064 review: the app's handle that ended a wait is kept for Sources" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    const ev = w32.CreateEventW(null, 0, 1, null).?; // auto-reset, set
    defer _ = w32.CloseHandle(ev);
    w.app_handles[0] = ev;
    w.app_handles_len = 1;
    for (0..20) |_| {
        while (w.nextEvent()) |_| {} // else wait returns before waiting
        _ = try w.wait(4000);
        if (w.app_signalled != null) break;
    }
    try testing.expectEqual(@as(?w32.HANDLE, ev), w.app_signalled);
}

comptime {
    // What MsgWaitForMultipleObjectsEx takes beside the message queue.
    std.debug.assert(2 + Sources.max_handles <= 63);
}

test "#72: copies go on the Windows clipboard in every format and paste back" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    const copied = w.setClipboardData(&.{
        .{ .mime = formats.text, .data = "one\ntwo" },
        .{ .mime = formats.html, .data = "<b>one</b>" },
        .{ .mime = "application/x-zui-test", .data = "\x00\x01raw" },
    }) catch |err| switch (err) {
        error.ClipboardFailed => return error.SkipZigTest, // a session without a clipboard
        else => |e| return e,
    };
    try testing.expect(copied);
    const t = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("one\ntwo", t);
    const h = (try w.readClipboardData(testing.allocator, &.{ "image/png", formats.html })).?;
    defer testing.allocator.free(h.data);
    try testing.expectEqualStrings(formats.html, h.mime);
    try testing.expectEqualStrings("<b>one</b>", h.data);
    const own = (try w.readClipboardData(testing.allocator, &.{"application/x-zui-test"})).?;
    defer testing.allocator.free(own.data);
    try testing.expectEqualStrings("\x00\x01raw", own.data);
    // Other apps read CR LF text, through CF_UNICODETEXT.
    try testing.expect(w32.OpenClipboard(w.hwnd) != 0);
    defer _ = w32.CloseClipboard();
    const mem = w32.GetClipboardData(w32.CF_UNICODETEXT).?;
    const p: [*:0]const u16 = @ptrCast(@alignCast(w32.GlobalLock(mem).?));
    defer _ = w32.GlobalUnlock(mem);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("one\r\ntwo"), std.mem.span(p));
}

test "#72 review: a paste answers in the type asked for; an app's own empty data comes back empty; a copy that isn't valid is refused, the clipboard kept" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    _ = w.setClipboardData(&.{
        .{ .mime = formats.text, .data = "kept" },
        .{ .mime = "application/x-zui-empty", .data = "" },
    }) catch |err| switch (err) {
        error.ClipboardFailed => return error.SkipZigTest,
        else => |e| return e,
    };
    const t = (try w.readClipboardData(testing.allocator, &.{"text/plain"})).?;
    defer testing.allocator.free(t.data);
    try testing.expectEqualStrings("text/plain", t.mime);
    const e = (try w.readClipboardData(testing.allocator, &.{"application/x-zui-empty"})).?;
    defer testing.allocator.free(e.data);
    try testing.expectEqualStrings("", e.data);
    try testing.expect(!(w.setClipboardData(&.{.{ .mime = "", .data = "lost" }}) catch false));
    const k = (try w.readClipboard(testing.allocator)).?;
    defer testing.allocator.free(k);
    try testing.expectEqualStrings("kept", k);
}

test "#72: the cursor the app asks for is shown over the client area" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    try w.setCursor(.text);
    try testing.expectEqual(@as(?w32.LRESULT, 1), w.handle(w32.WM_SETCURSOR, @intFromPtr(w.hwnd), w32.HTCLIENT));
    try testing.expectEqual(w32.LoadCursorW(null, input.cursorId(.text)), w32.GetCursor());
    // Over the frame (a border): Windows' own.
    try testing.expectEqual(@as(?w32.LRESULT, null), w.handle(w32.WM_SETCURSOR, @intFromPtr(w.hwnd), 10));
}

test "#72: the input method is off until something takes text, then follows the caret" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    try testing.expectEqual(@as(?w32.HIMC, null), w32.ImmGetContext(w.hwnd));
    try w.setTextInput(.{ .x = 10, .y = 20, .w = 1, .h = 16 });
    const himc = w32.ImmGetContext(w.hwnd) orelse return error.SkipZigTest; // no input method service
    _ = w32.ImmReleaseContext(w.hwnd, himc);
    try w.setTextInput(null);
    try testing.expectEqual(@as(?w32.HIMC, null), w32.ImmGetContext(w.hwnd));
    // Its own composition window stays hidden: zui draws the preedit.
    const lp: w32.LPARAM = @bitCast(w32.ISC_SHOWUICOMPOSITIONWINDOW | 1);
    try testing.expectEqual(@as(usize, 1), @as(usize, @bitCast(withoutComposition(lp))));
}

fn screenLparam(w: *const Window, x: i32, y: i32) w32.LPARAM {
    var p: w32.POINT = .{ .x = x, .y = y };
    _ = w32.ClientToScreen(w.hwnd, &p);
    const lo16: u16 = @bitCast(@as(i16, @intCast(p.x)));
    const hi16: u16 = @bitCast(@as(i16, @intCast(p.y)));
    return @intCast(@as(u32, hi16) << 16 | lo16);
}

fn sizeOf(r: w32.RECT) [2]i32 {
    return .{ r.right - r.left, r.bottom - r.top };
}

test "#228: with the app's own frame the window is all client area, its maximize button Windows'" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 300, 200);
    defer w.close();
    var outer: w32.RECT = .{};
    var inner: w32.RECT = .{};
    try w.setDecorations(.client);
    try testing.expectEqual(WindowFrame.Decorations.client, w.decorations);
    _ = w32.GetWindowRect(w.hwnd, &outer);
    _ = w32.GetClientRect(w.hwnd, &inner);
    try testing.expectEqual(sizeOf(outer), sizeOf(inner));
    w.setMaximizeButton(.{ .x = 200, .y = 4, .w = 24, .h = 24 });
    try testing.expectEqual(@as(?w32.LRESULT, decor.ht.maxbutton), w.handle(w32.WM_NCHITTEST, 0, screenLparam(&w, 210, 10)));
    try testing.expectEqual(@as(?w32.LRESULT, decor.ht.client), w.handle(w32.WM_NCHITTEST, 0, screenLparam(&w, 20, 10)));
    // Hovering and clicking it come to zui, at its place in the window.
    while (w.nextEvent()) |_| {}
    _ = w.handle(w32.WM_NCMOUSEMOVE, decor.ht.maxbutton, screenLparam(&w, 210, 10));
    _ = w.handle(w32.WM_NCLBUTTONDOWN, decor.ht.maxbutton, screenLparam(&w, 210, 10));
    _ = w.handle(w32.WM_NCLBUTTONUP, decor.ht.maxbutton, screenLparam(&w, 210, 10));
    _ = w.handle(w32.WM_NCMOUSELEAVE, 0, 0);
    try testing.expectEqual(Event.Point{ .x = 210, .y = 10 }, w.nextEvent().?.pointer_enter);
    try testing.expect(w.nextEvent().?.pointer_button.pressed);
    try testing.expect(!w.nextEvent().?.pointer_button.pressed);
    try testing.expect(w.nextEvent().? == .pointer_leave);
    // The system's frame back.
    try w.setDecorations(.server);
    _ = w32.GetWindowRect(w.hwnd, &outer);
    _ = w32.GetClientRect(w.hwnd, &inner);
    try testing.expect(sizeOf(outer)[1] > sizeOf(inner)[1]);
    try testing.expectEqual(@as(?w32.LRESULT, null), w.handle(w32.WM_NCHITTEST, 0, screenLparam(&w, 210, 10)));
}

test "#228 review: with Windows' own frame its maximize button is Windows', not zui's" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 300, 200);
    defer w.close();
    w.setMaximizeButton(.{ .x = 200, .y = 4, .w = 24, .h = 24 });
    while (w.nextEvent()) |_| {}
    try testing.expectEqual(@as(?w32.LRESULT, null), w.handle(w32.WM_NCMOUSEMOVE, decor.ht.maxbutton, screenLparam(&w, 210, 10)));
    try testing.expectEqual(@as(?w32.LRESULT, null), w.handle(w32.WM_NCLBUTTONDOWN, decor.ht.maxbutton, screenLparam(&w, 210, 10)));
    try testing.expectEqual(@as(?w32.LRESULT, null), w.handle(w32.WM_NCMOUSELEAVE, 0, 0));
    try testing.expect(w.nextEvent() == null);
}

test "#228: maximize, restore, fullscreen and minimize asked for; the state follows" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 300, 200);
    defer w.close();
    try w.setDecorations(.client);
    try w.present(try w.frame(), null); // shown
    var before: w32.RECT = .{};
    _ = w32.GetWindowRect(w.hwnd, &before);
    try w.request(.maximize);
    w.pump();
    try testing.expect(w32.IsZoomed(w.hwnd) != 0 and w.state.maximized);
    try w.request(.unmaximize);
    w.pump();
    try testing.expect(w32.IsZoomed(w.hwnd) == 0 and !w.state.maximized);
    try w.request(.fullscreen);
    w.pump();
    try testing.expect(w.state.fullscreen);
    var info: w32.MONITORINFOEXW = .{};
    _ = w32.GetMonitorInfoW(w32.MonitorFromWindow(w.hwnd, w32.MONITOR_DEFAULTTONEAREST).?, &info);
    var full: w32.RECT = .{};
    _ = w32.GetWindowRect(w.hwnd, &full);
    try testing.expectEqual(info.rcMonitor, full);
    try w.request(.unfullscreen);
    w.pump();
    var after: w32.RECT = .{};
    _ = w32.GetWindowRect(w.hwnd, &after);
    try testing.expect(!w.state.fullscreen);
    try testing.expectEqual(before, after);
    try w.request(.minimize);
    w.pump();
    try testing.expect(w32.IsIconic(w.hwnd) != 0);
    while (w.nextEvent()) |_| {}
    try w.request(.close);
    try testing.expect(w.nextEvent().? == .close);
}

test "#70: setSize resizes by logical pixels at the window's scale" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui test", 100, 80);
    defer w.close();
    while (w.nextEvent()) |_| {}
    try w.setSize(300, 150);
    const r = w.nextEvent().?.resize;
    try testing.expectEqual(scaled(300, w.dpi()), r.width);
    try testing.expectEqual(scaled(150, w.dpi()), r.height);
    try w.setTitle("Renamed ✓");
}

test "#1055: another window on the same loop: messages go to the window they're for" {
    try skipOffWindows();
    var a = try open(testing.allocator, "zui first", 200, 120);
    defer a.close();
    const b = try a.openWindow("zui second", 160, 100);
    try testing.expectEqual(@as(usize, 1), a.others.items.len);
    a.bind(); // where the test keeps it
    while (a.nextEvent()) |_| {}
    while (b.nextEvent()) |_| {}
    _ = w32.SendMessageW(b.hwnd, w32.WM_CHAR, 'b', 0);
    _ = w32.SendMessageW(a.hwnd, w32.WM_CHAR, 'a', 0);
    try testing.expectEqualStrings("b", b.nextEvent().?.text.slice());
    try testing.expectEqualStrings("a", a.nextEvent().?.text.slice());
    try testing.expect(a.nextEvent() == null and b.nextEvent() == null);
    // The first's wait hears the other's messages too.
    _ = w32.PostMessageW(b.hwnd, w32.WM_CHAR, 'c', 0);
    try testing.expect(try a.wait(1000));
    try testing.expectEqualStrings("c", b.nextEvent().?.text.slice());
    // And is paced by its frames.
    try b.present(try b.frame(), null);
    try b.requestFrame();
    const start = w32.GetTickCount64();
    while (!b.canDraw()) {
        _ = try a.wait(5000);
        while (a.nextEvent()) |_| {}
        while (b.nextEvent()) |_| {}
        try testing.expect(w32.GetTickCount64() - start < 1000);
    }
    b.close(); // freed, out of the first's list
    try testing.expectEqual(@as(usize, 0), a.others.items.len);
}

test "#1055: the first window retired while another stays: hidden, it hears nothing more" {
    try skipOffWindows();
    var a = try open(testing.allocator, "zui first", 200, 120);
    defer a.close();
    try a.present(try a.frame(), null);
    const b = try a.openWindow("zui second", 160, 100);
    defer b.close();
    a.retire();
    try testing.expect(w32.IsWindowVisible(a.hwnd) == 0);
    try testing.expect(!a.canDraw());
    _ = w32.SendMessageW(a.hwnd, w32.WM_CHAR, 'a', 0);
    try testing.expect(a.nextEvent() == null);
    while (b.nextEvent()) |_| {}
    _ = w32.SendMessageW(b.hwnd, w32.WM_CHAR, 'b', 0);
    try testing.expectEqualStrings("b", b.nextEvent().?.text.slice());
}

test "#1055: a dialog is owned by its parent; a modal one disables it until it closes" {
    try skipOffWindows();
    var a = try open(testing.allocator, "zui first", 200, 120);
    defer a.close();
    const d = try a.openWindow("zui dialog", 120, 80);
    try d.setDialog(&a, true);
    try testing.expectEqual(@as(isize, @bitCast(@intFromPtr(a.hwnd))), w32.GetWindowLongPtrW(d.hwnd, w32.GWLP_HWNDPARENT));
    try testing.expect(w32.IsWindowEnabled(a.hwnd) == 0);
    try d.setDialog(&a, false); // no longer modal
    try testing.expect(w32.IsWindowEnabled(a.hwnd) != 0);
    try d.setDialog(&a, true);
    d.close();
    try testing.expect(w32.IsWindowEnabled(a.hwnd) != 0);
}

test "#1055 review: another window closed after the first is still freed" {
    try skipOffWindows();
    var a = try open(testing.allocator, "zui first", 200, 120);
    const b = try a.openWindow("zui second", 160, 100);
    a.close();
    b.close(); // testing.allocator says if it leaked
}

test "#1055 review: two modal dialogs over one parent: it's enabled again only with the last" {
    try skipOffWindows();
    var a = try open(testing.allocator, "zui first", 200, 120);
    defer a.close();
    a.bind();
    const d = try a.openWindow("zui one", 120, 80);
    const e = try a.openWindow("zui two", 120, 80);
    try d.setDialog(&a, true);
    try e.setDialog(&a, true);
    d.close();
    try testing.expect(w32.IsWindowEnabled(a.hwnd) == 0);
    e.close();
    try testing.expect(w32.IsWindowEnabled(a.hwnd) != 0);
    // A parent disabled by someone else stays so.
    _ = w32.EnableWindow(a.hwnd, 0);
    const f = try a.openWindow("zui three", 120, 80);
    try f.setDialog(&a, true);
    f.close();
    try testing.expect(w32.IsWindowEnabled(a.hwnd) == 0);
    _ = w32.EnableWindow(a.hwnd, 1);
}

test "#1055: Ui.run opens another window, and ends once both are closed" {
    try skipOffWindows();
    const Ui = @import("../../core/Ui.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var w = try open(testing.allocator, "zui run", 200, 120);
    defer w.close();
    const App = struct {
        frames: [2]u32 = .{ 0, 0 },
        first: *Window,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            const i: usize = if (f.window_id == .main) 0 else 1;
            app.frames[i] += 1;
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0x204060) } });
            // The main window closed first, the other after its first frame.
            if (i == 0 and app.frames[0] == 1) _ = w32.PostMessageW(app.first.hwnd, w32.WM_CLOSE, 0, 0);
            if (i == 1 and app.frames[1] == 1) _ = w32.PostMessageW(app.first.others.items[0].hwnd, w32.WM_CLOSE, 0, 0);
        }
    };
    var app: App = .{ .first = &w };
    _ = try ui.openWindow(.{ .title = "zui other", .width = 160, .height = 100 });
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.frames[0] >= 1 and app.frames[1] >= 1);
}

test "#1056: a menu on a window of its own, past the window's edge, never activated" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui popups", 200, 120);
    defer w.close();
    try w.present(try w.frame(), null);
    try testing.expect(w.canPopup());
    const ask: WindowFrame.Popup = .{ .key = 7, .anchor = .{ .x = 150, .y = 100, .w = 40, .h = 16 }, .width = 220, .height = 160, .grab = true, .margin = 8 };
    const before = w.popup_changes;
    try w.syncPopups(&.{ask});
    try testing.expect(w.popup_changes != before);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const places = try w.popupPlaces(arena.allocator());
    try testing.expectEqual(@as(usize, 1), places.len);
    const box = places[0].box.?;
    try testing.expect(box.x + box.w > 200 or box.y + box.h > 120); // past the window
    const pf = (try w.popupFrame(7)).?;
    try testing.expect(pf.fresh);
    try testing.expectEqual(@as(i32, 220 + 16), pf.frame.width);
    @memset(pf.frame.pixels, 0x80402010); // half-transparent
    try w.presentPopup(7, pf.frame, null);
    const hwnd = w.popups[0].hwnd.?;
    try testing.expect(w.popups[0].shown);
    // Seen only on a desktop (an SSH session shows no window at all).
    if (w32.IsWindowVisible(w.hwnd) != 0) try testing.expect(w32.IsWindowVisible(hwnd) != 0);
    const ex: usize = @bitCast(w32.GetWindowLongPtrW(hwnd, w32.GWL_EXSTYLE));
    try testing.expect(ex & w32.WS_EX_NOACTIVATE != 0 and ex & w32.WS_EX_LAYERED != 0);
    try testing.expectEqual(@as(isize, @bitCast(@intFromPtr(w.hwnd))), w32.GetWindowLongPtrW(hwnd, w32.GWLP_HWNDPARENT));
    // No longer asked: gone.
    try w.syncPopups(&.{});
    try testing.expectEqual(@as(usize, 0), w.popups_len);
}

test "#1056: input on a popup reaches its window at its place there" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui popups", 200, 120);
    defer w.close();
    try w.present(try w.frame(), null);
    try w.syncPopups(&.{.{ .key = 1, .anchor = .{ .x = 10, .y = 10, .w = 40, .h = 16 }, .width = 100, .height = 80, .margin = 4 }});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const box = (try w.popupPlaces(arena.allocator()))[0].box.?;
    const hwnd = w.popups[0].hwnd.?;
    while (w.nextEvent()) |_| {}
    _ = w32.SendMessageW(hwnd, w32.WM_MOUSEMOVE, 0, (10 << 16) | 6); // the popup window's (6, 10): its margin, then the box
    _ = w32.SendMessageW(hwnd, w32.WM_LBUTTONDOWN, 1, (10 << 16) | 6);
    _ = w32.SendMessageW(hwnd, w32.WM_LBUTTONUP, 0, (10 << 16) | 6);
    const at = w.nextEvent().?.pointer_enter;
    try testing.expectEqual(box.x + 2, at.x);
    try testing.expectEqual(box.y + 6, at.y);
    const down = w.nextEvent().?.pointer_button;
    try testing.expect(down.pressed and down.x == box.x + 2);
    try testing.expect(!w.nextEvent().?.pointer_button.pressed);
    try testing.expectEqual(@as(?w32.LRESULT, w32.MA_NOACTIVATE), w32.SendMessageW(hwnd, w32.WM_MOUSEACTIVATE, @intFromPtr(w.hwnd), 0));
}

test "#1056: the app losing the keyboard ends a grabbing menu, which stays closed; a tooltip stays" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui popups", 200, 120);
    defer w.close();
    try w.present(try w.frame(), null);
    const asks = [_]WindowFrame.Popup{
        .{ .key = 1, .anchor = .{ .x = 10, .y = 10, .w = 40, .h = 16 }, .width = 100, .height = 80, .grab = true },
        .{ .key = 2, .anchor = .{ .x = 60, .y = 10, .w = 40, .h = 16 }, .width = 60, .height = 20 },
    };
    try w.syncPopups(&asks);
    const before = w.popup_changes;
    _ = w.handle(w32.WM_KILLFOCUS, 0, 0);
    try testing.expect(w.popup_changes != before);
    try w.syncPopups(&asks); // still asked: the menu stays closed
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const places = try w.popupPlaces(arena.allocator());
    try testing.expect(places[0].done and places[0].box == null);
    try testing.expect(!places[1].done and places[1].box != null);
}

test "#70: Ui.run draws frames on the window and ends at its close" {
    try skipOffWindows();
    const Ui = @import("../../core/Ui.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var w = try open(testing.allocator, "zui run", 200, 120);
    defer w.close();
    const App = struct {
        frames: u32 = 0,
        hwnd: w32.HWND,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            app.frames += 1;
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0x204060) } });
            // Asked to close after the first frame, as a user would.
            if (app.frames == 1) _ = w32.PostMessageW(app.hwnd, w32.WM_CLOSE, 0, 0);
        }
    };
    var app: App = .{ .hwnd = w.hwnd };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.frames >= 1);
    try testing.expect(w.shown);
    try testing.expect(w.pixels.len > 0 and w.pixels[0] != 0); // drawn
}

test "#1057 review: dropped before any frame answered, every kind offered is read, so a text-only target gets it" {
    try skipOffWindows();
    var w = try open(testing.allocator, "zui drop", 200, 120);
    defer w.close();
    const data = (try ole.Data.init(testing.allocator, &.{
        .{ .mime = "text/plain", .data = "hello" },
        .{ .mime = "text/uri-list", .data = "file:///C:/a.txt\r\n" },
    })).?;
    defer data.release();
    _ = w.dropNote(.{ .enter = .{ .data = &data.iface, .x = 5, .y = 5, .offers = ole.offers(&data.iface), .own = false } });
    try testing.expectEqual(ole.effect_copy, w.dropNote(.{ .drop = .{ .data = &data.iface, .x = 5, .y = 5, .own = false } }));
    try testing.expectEqual(@as(usize, 2), w.dropKinds());
    try testing.expectEqualStrings("text/uri-list", w.dropData().?.kind);
    w.takeDrop();
    try testing.expectEqualStrings("text/plain", w.dropData().?.kind);
    try testing.expectEqualStrings("hello", w.dropData().?.data);
    // Once the app answered, only what it took.
    _ = w.dropNote(.{ .enter = .{ .data = &data.iface, .x = 5, .y = 5, .offers = ole.offers(&data.iface), .own = false } });
    try w.acceptDrag("text/plain");
    w.takeDrop();
    _ = w.dropNote(.{ .drop = .{ .data = &data.iface, .x = 5, .y = 5, .own = false } });
    try testing.expectEqual(@as(usize, 1), w.drops_len);
}

test "#331, #1080: a UI Automation client on another thread reads the window's tree, invokes a button and reads a field's text" {
    try skipOffWindows();
    // GitHub's Windows runners have no interactive desktop: UI Automation's calls from another thread time out
    // there (UIA_E_TIMEOUT), while they work on a desktop session. Run on a desktop (the CONTRIBUTING.md VM).
    if (testing.environ.contains(testing.allocator, "GITHUB_ACTIONS") catch false) return error.SkipZigTest;
    var w = try open(testing.allocator, "zui test", 200, 150);
    defer w.close();
    while (w.nextEvent()) |_| {}
    const nodes = [_]semantics.Node{
        .{ .id = @fromBackingInt(@intCast(21)), .role = .button, .label = "Press me", .value = "", .state = .{ .takes_focus = true }, .bounds = .{ .x = 10, .y = 10, .w = 80, .h = 30 }, .parent = null, .depth = 0 },
        // #1080: a field whose text the client reads through the Text pattern.
        .{ .id = @fromBackingInt(@intCast(22)), .role = .text_input, .label = "Note", .value = "hello world", .state = .{ .takes_focus = true }, .bounds = .{ .x = 10, .y = 50, .w = 120, .h = 24 }, .parent = null, .depth = 0 },
    };
    const Client = struct {
        hwnd: w32.HWND,
        done: std.atomic.Value(bool) = .init(false),
        name: [32]u16 = @splat(0),
        name_len: usize = 0,
        control_type: i32 = 0,
        invoked: bool = false,
        text: [32]u16 = @splat(0),
        text_len: usize = 0,
        invoke_hr: i32 = 0,
        fail: []const u8 = "",

        const Hr = i32;
        extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) Hr;
        extern "ole32" fn CoUninitialize() callconv(.winapi) void;
        extern "ole32" fn CoCreateInstance(clsid: *const [16]u8, outer: ?*anyopaque, ctx: u32, iid: *const [16]u8, out: *?*anyopaque) callconv(.winapi) Hr;
        extern "oleaut32" fn SysFreeString(s: ?[*:0]u16) callconv(.winapi) void;

        fn guid(a: u32, b: u16, c: u16, d: [8]u8) [16]u8 {
            var g: [16]u8 = undefined;
            std.mem.writeInt(u32, g[0..4], a, .little);
            std.mem.writeInt(u16, g[4..6], b, .little);
            std.mem.writeInt(u16, g[6..8], c, .little);
            g[8..16].* = d;
            return g;
        }
        /// Method `i` of a COM object's vtable, as `F`.
        fn m(comptime F: type, obj: *anyopaque, i: usize) F {
            const vt: *const [*]const *const anyopaque = @ptrCast(@alignCast(obj));
            return @ptrCast(vt.*[i]);
        }
        fn release(obj: *anyopaque) void {
            _ = m(*const fn (*anyopaque) callconv(.winapi) u32, obj, 2)(obj);
        }
        fn run(c: *@This()) void {
            defer c.done.store(true, .release);
            _ = CoInitializeEx(null, 0); // multithreaded
            defer CoUninitialize();
            const clsid = guid(0xff48dba4, 0x60ef, 0x4201, .{ 0xaa, 0x87, 0x54, 0x10, 0x3e, 0xef, 0x59, 0x4e });
            const iid = guid(0x30cbe57d, 0xd9d0, 0x452a, .{ 0xab, 0x13, 0x7a, 0xc5, 0xac, 0x48, 0x25, 0xee });
            var auto: ?*anyopaque = null;
            if (CoCreateInstance(&clsid, null, 1, &iid, &auto) < 0) {
                c.fail = "CoCreateInstance";
                return;
            }
            defer release(auto.?);
            var walker: ?*anyopaque = null;
            if (m(*const fn (*anyopaque, *?*anyopaque) callconv(.winapi) Hr, auto.?, 16)(auto.?, &walker) < 0) {
                c.fail = "RawViewWalker";
                return;
            }
            defer release(walker.?);
            // The tree comes with the window's next frame: asked again until it's there.
            const start = w32.GetTickCount64();
            while (w32.GetTickCount64() - start < 10_000) {
                var window_el: ?*anyopaque = null;
                if (m(*const fn (*anyopaque, w32.HWND, *?*anyopaque) callconv(.winapi) Hr, auto.?, 6)(auto.?, c.hwnd, &window_el) < 0 or window_el == null) {
                    c.fail = "ElementFromHandle";
                    return;
                }
                defer release(window_el.?);
                // The window's own parts (its title bar) come too: the button found among the children.
                var child: ?*anyopaque = null;
                _ = m(*const fn (*anyopaque, *anyopaque, *?*anyopaque) callconv(.winapi) Hr, walker.?, 4)(walker.?, window_el.?, &child);
                const el = while (child) |ch| {
                    var ty: i32 = 0;
                    _ = m(*const fn (*anyopaque, *i32) callconv(.winapi) Hr, ch, 21)(ch, &ty);
                    if (ty == 50000) break ch;
                    var next: ?*anyopaque = null;
                    _ = m(*const fn (*anyopaque, *anyopaque, *?*anyopaque) callconv(.winapi) Hr, walker.?, 6)(walker.?, ch, &next);
                    release(ch);
                    child = next;
                } else {
                    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(50), .awake) catch {};
                    continue;
                };
                defer release(el);
                var name: ?[*:0]u16 = null;
                _ = m(*const fn (*anyopaque, *?[*:0]u16) callconv(.winapi) Hr, el, 23)(el, &name);
                if (name) |s| {
                    const span = std.mem.span(s);
                    c.name_len = @min(span.len, c.name.len);
                    @memcpy(c.name[0..c.name_len], span[0..c.name_len]);
                    SysFreeString(s);
                }
                c.control_type = 50000;
                var pattern: ?*anyopaque = null;
                _ = m(*const fn (*anyopaque, i32, *?*anyopaque) callconv(.winapi) Hr, el, 16)(el, 10000, &pattern);
                if (pattern) |p| {
                    defer release(p);
                    c.invoke_hr = m(*const fn (*anyopaque) callconv(.winapi) Hr, p, 3)(p);
                    c.invoked = c.invoke_hr >= 0;
                } else {
                    c.fail = "no Invoke pattern";
                }
                // #1080: the field (an Edit) among the children: its Text pattern's whole range read.
                var sib: ?*anyopaque = null;
                _ = m(*const fn (*anyopaque, *anyopaque, *?*anyopaque) callconv(.winapi) Hr, walker.?, 6)(walker.?, el, &sib);
                const field = sib orelse {
                    c.fail = "no field after the button";
                    return;
                };
                defer release(field);
                var tp: ?*anyopaque = null;
                _ = m(*const fn (*anyopaque, i32, *?*anyopaque) callconv(.winapi) Hr, field, 16)(field, 10014, &tp);
                const text_pattern = tp orelse {
                    c.fail = "no Text pattern";
                    return;
                };
                defer release(text_pattern);
                var doc: ?*anyopaque = null;
                if (m(*const fn (*anyopaque, *?*anyopaque) callconv(.winapi) Hr, text_pattern, 7)(text_pattern, &doc) < 0 or doc == null) {
                    c.fail = "DocumentRange";
                    return;
                }
                defer release(doc.?);
                var got: ?[*:0]u16 = null;
                if (m(*const fn (*anyopaque, i32, *?[*:0]u16) callconv(.winapi) Hr, doc.?, 12)(doc.?, -1, &got) < 0) {
                    c.fail = "GetText";
                    return;
                }
                if (got) |g| {
                    const span = std.mem.span(g);
                    c.text_len = @min(span.len, c.text.len);
                    @memcpy(c.text[0..c.text_len], span[0..c.text_len]);
                    SysFreeString(g);
                }
                return;
            }
            c.fail = "no child within 10 s";
        }
    };
    var client: Client = .{ .hwnd = w.hwnd };
    const t = try std.Thread.spawn(.{}, Client.run, .{&client});
    var clicks: usize = 0;
    const start = w32.GetTickCount64();
    while (!client.done.load(.acquire) and w32.GetTickCount64() - start < 15_000) {
        _ = try w.wait(20);
        // As `Ui.run` does: a provider asked for wants a frame, whose tree it then answers from.
        if (w.accessWantsFrame()) w.setSemantics(&nodes, "zui test");
        for (w.takeAccessRequests()) |r| if (r == .click) {
            clicks += 1;
            try testing.expectEqual(@as(f32, 50), r.click.x);
        };
    }
    t.join();
    if (client.fail.len > 0) std.debug.print("UI Automation client: {s}\n", .{client.fail});
    try testing.expectEqualStrings("", client.fail);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Press me"), client.name[0..client.name_len]);
    try testing.expectEqual(@as(i32, 50000), client.control_type);
    if (!client.invoked) std.debug.print("UI Automation client: Invoke 0x{x}\n", .{@as(u32, @bitCast(client.invoke_hr))});
    try testing.expect(client.invoked);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("hello world"), client.text[0..client.text_len]);
    // The invoke's click is taken by the next turn.
    _ = try w.wait(20);
    for (w.takeAccessRequests()) |r| if (r == .click) {
        clicks += 1;
    };
    try testing.expectEqual(@as(usize, 1), clicks);
}
