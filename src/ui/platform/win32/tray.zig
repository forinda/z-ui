// SPDX-License-Identifier: MIT

//! #1061: the tray icon and notifications on Windows (`Frame.tray`, `Frame.notify`): one icon in the notification
//! area (`Shell_NotifyIconW`, version 4) owned by a message-only window on the frame's thread, its icon the app's
//! pixmap nearest the system's small icon size, its tooltip, its menu (`TrackPopupMenu`, a level of submenus), clicks
//! as `tray_events`; added again when Explorer restarts (`TaskbarCreated`). A notification is a balloon on that icon
//! (`NIF_INFO`): its title and body; a click on it is the notification's `default_action`. With no tray icon asked
//! for, a balloon brings the app's icon for as long as it shows.
//!
//! The parts that build anywhere (picking an icon, its pixels, the menu's commands, text cut to a field, the
//! callback's events) are tested anywhere.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/api/shellapi/nf-shellapi-shell_notifyiconw
//! https://learn.microsoft.com/en-us/windows/win32/api/shellapi/ns-shellapi-notifyicondataw
//! https://learn.microsoft.com/en-us/windows/win32/shell/taskbar (TaskbarCreated)
//!
//! ponytail: no scrolls (the notification area sends none) or middle clicks; balloons, not toasts with buttons
//! (WinRT's ToastNotificationManager needs an AppUserModelID and a shortcut: a follow-up); balloons the shell queues reported
//! in the order it shows them, a withdrawn queued one still shown.

const std = @import("std");
const builtin = @import("builtin");
const tray_ = @import("../portal/tray.zig");
const notification = @import("../portal/notification.zig");

const log = std.log.scoped(.win32);
const windows = builtin.os.tag == .windows;

/// The pixmap nearest `side` from above (the smallest at least it), else the largest; null for none.
pub fn pick(icons: []const tray_.Pixmap, side: u16) ?tray_.Pixmap {
    var best: ?tray_.Pixmap = null;
    for (icons) |p| {
        const b = best orelse {
            best = p;
            continue;
        };
        const fits = p.width >= side;
        const b_fits = b.width >= side;
        if (fits and (!b_fits or p.width < b.width)) best = p else if (!fits and !b_fits and p.width > b.width) best = p;
    }
    return best;
}

/// `p`'s pixels as a top-down 32-bit DIB wants them: BGRA, straight alpha (the pixmap's ARGB in big-endian order).
pub fn bgraOf(dst: []u8, p: tray_.Pixmap) void {
    var i: usize = 0;
    while (i + 4 <= p.argb.len and i + 4 <= dst.len) : (i += 4) {
        dst[i] = p.argb[i + 3];
        dst[i + 1] = p.argb[i + 2];
        dst[i + 2] = p.argb[i + 1];
        dst[i + 3] = p.argb[i];
    }
}

/// `text` as UTF-16 in `dst`, NUL-ended, cut on a character to fit; text that isn't UTF-8 nothing.
pub fn wideInto(dst: []u16, text: []const u8) void {
    if (dst.len == 0) return;
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(text) catch {
        dst[0] = 0;
        return;
    }).iterator();
    while (it.nextCodepoint()) |cp| {
        const units: usize = if (cp >= 0x10000) 2 else 1;
        if (n + units > dst.len - 1) break;
        if (units == 2) {
            const v = cp - 0x10000;
            dst[n] = @intCast(0xD800 + (v >> 10));
            dst[n + 1] = @intCast(0xDC00 + (v & 0x3ff));
        } else dst[n] = @intCast(cp);
        n += units;
    }
    dst[n] = 0;
}

/// `label` with `&` doubled: a menu shows it, no mnemonic made of it.
pub fn menuLabel(buf: []u8, label: []const u8) []const u8 {
    var n: usize = 0;
    for (label) |c| {
        const need: usize = if (c == '&') 2 else 1;
        if (n + need > buf.len) break;
        buf[n] = c;
        if (c == '&') buf[n + 1] = '&';
        n += need;
    }
    return buf[0..n];
}

/// What the menu's command `cmd` (an entry's index + 1) chose; null for none, a separator or a submenu's parent.
pub fn chosenOf(entries: []const tray_.Entry, cmd: usize) ?tray_.Chosen {
    if (cmd == 0 or cmd > entries.len) return null;
    const e = entries[cmd - 1];
    if (e.separator) return null;
    var c: tray_.Chosen = .{ .item = e.item, .sub = e.sub };
    const n = @min(e.action.len, c.action_buf.len);
    @memcpy(c.action_buf[0..n], e.action[0..n]);
    c.action_len = @intCast(n);
    return c;
}

/// Whether entry `i` (an index) holds others: a submenu.
fn hasKids(entries: []const tray_.Entry, i: usize) bool {
    for (entries) |e| if (e.parent == i + 1) return true;
    return false;
}

const NIN_SELECT = 0x400;
const NIN_KEYSELECT = 0x401;
const NIN_BALLOONSHOW = 0x402;
const NIN_BALLOONHIDE = 0x403;
const NIN_BALLOONTIMEOUT = 0x404;
const NIN_BALLOONUSERCLICK = 0x405;
const WM_CONTEXTMENU = 0x007B;

/// What the icon's callback said (version 4: the event in `lparam`'s low word, the place in `wparam`).
pub const Callback = union(enum) { activate: tray_.Point, menu: tray_.Point, balloon_shown, balloon_clicked, balloon_gone, other };

/// The icon's callback message read: `wparam` and `lparam` as Windows sent them (version 4).
pub fn callbackOf(wparam: usize, lparam: isize) Callback {
    const event: u16 = @truncate(@as(usize, @bitCast(lparam)));
    const at: tray_.Point = .{ .x = @as(i16, @bitCast(@as(u16, @truncate(wparam)))), .y = @as(i16, @bitCast(@as(u16, @truncate(wparam >> 16)))) };
    return switch (event) {
        NIN_SELECT, NIN_KEYSELECT => .{ .activate = at },
        WM_CONTEXTMENU => .{ .menu = at },
        NIN_BALLOONSHOW => .balloon_shown,
        NIN_BALLOONUSERCLICK => .balloon_clicked,
        NIN_BALLOONTIMEOUT, NIN_BALLOONHIDE => .balloon_gone,
        else => .other,
    };
}

test "#1061: the icon nearest the system's size from above, else the largest" {
    const px: []const u8 = &.{};
    const icons = [_]tray_.Pixmap{ .{ .width = 24, .height = 24, .argb = px }, .{ .width = 48, .height = 48, .argb = px } };
    try std.testing.expectEqual(24, pick(&icons, 16).?.width);
    try std.testing.expectEqual(24, pick(&icons, 24).?.width);
    try std.testing.expectEqual(48, pick(&icons, 32).?.width);
    try std.testing.expectEqual(48, pick(&icons, 64).?.width);
    try std.testing.expectEqual(null, pick(&.{}, 16));
}

test "#1061: pixels BGRA, labels' & doubled, text cut on a character, menu commands to what they choose" {
    var out: [4]u8 = undefined;
    bgraOf(&out, .{ .width = 1, .height = 1, .argb = &.{ 0x80, 0x11, 0x22, 0x33 } });
    try std.testing.expectEqualSlices(u8, &.{ 0x33, 0x22, 0x11, 0x80 }, &out);
    var lb: [16]u8 = undefined;
    try std.testing.expectEqualStrings("Save && Quit", menuLabel(&lb, "Save & Quit"));
    var w: [4]u16 = undefined;
    wideInto(&w, "a\u{1F600}b");
    try std.testing.expectEqualSlices(u16, &.{ 'a', 0xD83D, 0xDE00, 0 }, &w);
    wideInto(&w, "\xff");
    try std.testing.expectEqual(0, w[0]);
    const entries = [_]tray_.Entry{
        .{ .label = "Open", .action = "open", .item = 0 },
        .{ .separator = true, .item = 1 },
        .{ .label = "Recent", .item = 2 },
        .{ .parent = 3, .label = "notes.txt", .action = "recent", .item = 2, .sub = 0 },
    };
    try std.testing.expectEqualStrings("open", chosenOf(&entries, 1).?.action());
    try std.testing.expectEqual(null, chosenOf(&entries, 2));
    const sub = chosenOf(&entries, 4).?;
    try std.testing.expectEqual(2, sub.item);
    try std.testing.expectEqual(0, sub.sub.?);
    try std.testing.expectEqual(null, chosenOf(&entries, 0));
    try std.testing.expectEqual(null, chosenOf(&entries, 9));
    try std.testing.expect(hasKids(&entries, 2));
}

test "#1061: the icon's callback: a click, the menu, a balloon clicked or gone" {
    const at: usize = (@as(usize, 40) << 16) | 30;
    try std.testing.expectEqual(Callback{ .activate = .{ .x = 30, .y = 40 } }, callbackOf(at, NIN_SELECT));
    try std.testing.expectEqual(Callback{ .menu = .{ .x = 30, .y = 40 } }, callbackOf(at, WM_CONTEXTMENU | (1 << 16)));
    try std.testing.expectEqual(Callback.balloon_clicked, callbackOf(0, NIN_BALLOONUSERCLICK));
    try std.testing.expectEqual(Callback.balloon_shown, callbackOf(0, NIN_BALLOONSHOW));
    try std.testing.expectEqual(Callback.balloon_gone, callbackOf(0, NIN_BALLOONTIMEOUT));
    try std.testing.expectEqual(Callback.other, callbackOf(0, 0x200));
}

// ------------------------------------------------------------- Windows

const HWND = *opaque {};
const HICON = *opaque {};
const HMENU = *opaque {};
const GUID = extern struct { a: u32 = 0, b: u16 = 0, c: u16 = 0, d: [8]u8 = @splat(0) };
const NOTIFYICONDATAW = extern struct {
    cbSize: u32 = @sizeOf(NOTIFYICONDATAW),
    hWnd: ?HWND = null,
    uID: u32 = 1,
    uFlags: u32 = 0,
    uCallbackMessage: u32 = 0,
    hIcon: ?HICON = null,
    szTip: [128]u16 = @splat(0),
    dwState: u32 = 0,
    dwStateMask: u32 = 0,
    szInfo: [256]u16 = @splat(0),
    uVersion: u32 = 0,
    szInfoTitle: [64]u16 = @splat(0),
    dwInfoFlags: u32 = 0,
    guidItem: GUID = .{},
    hBalloonIcon: ?HICON = null,
};
const NIM_ADD = 0;
const NIM_MODIFY = 1;
const NIM_DELETE = 2;
const NIM_SETVERSION = 4;
const NIF_MESSAGE = 0x1;
const NIF_ICON = 0x2;
const NIF_TIP = 0x4;
const NIF_INFO = 0x10;
const NIF_SHOWTIP = 0x80;
const NIIF_NONE = 0;
const NOTIFYICON_VERSION_4 = 4;
const callback_message = 0x8000 + 2; // WM_APP + 2
const ICONINFO = extern struct { fIcon: i32 = 1, xHotspot: u32 = 0, yHotspot: u32 = 0, hbmMask: ?*anyopaque, hbmColor: ?*anyopaque };
const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = 0,
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};
const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32 = 0,
    lpfnWndProc: *const fn (HWND, u32, usize, isize) callconv(.winapi) isize,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?*anyopaque = null,
    hIcon: ?*anyopaque = null,
    hCursor: ?*anyopaque = null,
    hbrBackground: ?*anyopaque = null,
    lpszMenuName: ?[*:0]const u16 = null,
    lpszClassName: [*:0]const u16,
    hIconSm: ?*anyopaque = null,
};
const POINT = extern struct { x: i32 = 0, y: i32 = 0 };
const MF_STRING = 0x0;
const MF_GRAYED = 0x1;
const MF_CHECKED = 0x8;
const MF_POPUP = 0x10;
const MF_SEPARATOR = 0x800;
const TPM_RETURNCMD = 0x100;
const TPM_RIGHTBUTTON = 0x2;
const TPM_NONOTIFY = 0x80;
const GWLP_USERDATA = -21;
const WS_POPUP: u32 = 0x80000000;
const WS_EX_TOOLWINDOW: u32 = 0x80;
const IDI_APPLICATION: usize = 32512;
const SM_CXSMICON = 49;

const api = struct {
    extern "shell32" fn Shell_NotifyIconW(msg: u32, data: *const NOTIFYICONDATAW) callconv(.winapi) i32;
    extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
    extern "user32" fn CreateWindowExW(ex: u32, class: [*:0]const u16, name: [*:0]const u16, style: u32, x: i32, y: i32, w: i32, h: i32, parent: isize, menu: ?*anyopaque, instance: ?*anyopaque, param: ?*anyopaque) callconv(.winapi) ?HWND;
    extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
    extern "user32" fn DefWindowProcW(HWND, u32, usize, isize) callconv(.winapi) isize;
    extern "user32" fn SetWindowLongPtrW(HWND, i32, isize) callconv(.winapi) isize;
    extern "user32" fn GetWindowLongPtrW(HWND, i32) callconv(.winapi) isize;
    extern "user32" fn RegisterWindowMessageW([*:0]const u16) callconv(.winapi) u32;
    extern "user32" fn CreateIconIndirect(*const ICONINFO) callconv(.winapi) ?HICON;
    extern "user32" fn DestroyIcon(HICON) callconv(.winapi) i32;
    extern "user32" fn LoadIconW(?*anyopaque, usize) callconv(.winapi) ?HICON;
    extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
    extern "user32" fn CreatePopupMenu() callconv(.winapi) ?HMENU;
    extern "user32" fn AppendMenuW(HMENU, u32, usize, ?[*:0]const u16) callconv(.winapi) i32;
    extern "user32" fn DestroyMenu(HMENU) callconv(.winapi) i32;
    extern "user32" fn TrackPopupMenu(HMENU, u32, i32, i32, i32, HWND, ?*const anyopaque) callconv(.winapi) i32;
    extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) i32;
    extern "user32" fn PostMessageW(HWND, u32, usize, isize) callconv(.winapi) i32;
    extern "gdi32" fn CreateDIBSection(?*anyopaque, *const BITMAPINFOHEADER, u32, *?[*]u8, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "gdi32" fn CreateBitmap(i32, i32, u32, u32, ?*const anyopaque) callconv(.winapi) ?*anyopaque;
    extern "gdi32" fn DeleteObject(*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?*anyopaque;
};

/// What the icon's window heard, kept where it can't move (the window points at it).
const State = struct {
    gpa: std.mem.Allocator,
    hwnd: ?HWND = null,
    taskbar_created: u32 = 0,
    /// The menu as last asked: entries, their labels and actions in `arena`.
    arena: std.heap.ArenaAllocator,
    entries: []const tray_.Entry = &.{},
    events: std.ArrayList(tray_.Event) = .empty,
    /// Clicked balloons: the action of the notification that showed (its id and default action).
    clicked: std.ArrayList(notification.Action) = .empty,
    /// The icon is in the notification area, and with what.
    added: bool = false,
    data: NOTIFYICONDATAW = .{},
    icon: ?HICON = null,
    /// What `icon` was made of (its pixels' hash): made again only when they change (review of #1078).
    icon_key: u64 = 0,
    /// An item was asked for (else the icon is there only for a balloon).
    wanted: bool = false,
    /// Review of #1078: the balloons the shell took and hasn't shown yet, oldest first (Windows queues one sent
    /// while another shows), and the one on screen (its `NIN_BALLOONSHOW` came): each its id and default action,
    /// "-" for none. A click is the one on screen's.
    queued: [max_queued]notification.Action = undefined,
    queued_len: u8 = 0,
    shown: ?notification.Action = null,

    fn busy(s: *const State) bool {
        return s.shown != null or s.queued_len > 0;
    }
};
const max_queued = 4;

/// The tray icon and balloons, as `Ui.Desktop.tray`: `events` heard since the last frame.
pub const Tray = struct {
    gpa: std.mem.Allocator,
    state: ?*State = null,
    events: std.ArrayList(tray_.Event) = .empty,

    /// Takes the icon away and frees all it holds.
    pub fn deinit(t: *Tray) void {
        if (t.state) |s| {
            remove(s);
            if (s.icon) |i| _ = api.DestroyIcon(i);
            if (s.hwnd) |h| _ = api.DestroyWindow(h);
            s.events.deinit(s.gpa);
            s.clicked.deinit(s.gpa);
            s.arena.deinit();
            t.gpa.destroy(s);
        }
        t.events.deinit(t.gpa);
    }

    /// Forgets the events the last frame heard.
    pub fn clearEvents(t: *Tray) void {
        t.events.clearRetainingCapacity();
    }

    /// The icon is in the notification area.
    pub fn shown(t: *const Tray) bool {
        const s = t.state orelse return false;
        return s.added and s.wanted;
    }

    fn ensure(t: *Tray) ?*State {
        if (t.state) |s| return s;
        if (!windows) return null;
        const s = t.gpa.create(State) catch return null;
        s.* = .{ .gpa = t.gpa, .arena = .init(t.gpa) };
        const class = std.unicode.utf8ToUtf16LeStringLiteral("zui.tray");
        _ = api.RegisterClassExW(&.{ .lpfnWndProc = proc, .hInstance = api.GetModuleHandleW(null), .lpszClassName = class });
        // A top-level window never shown, not a message-only one: those hear no broadcasts, and TaskbarCreated is
        // one (review of #1078).
        s.hwnd = api.CreateWindowExW(WS_EX_TOOLWINDOW, class, class, WS_POPUP, 0, 0, 0, 0, 0, null, api.GetModuleHandleW(null), null) orelse {
            log.info("tray: no window for its icon", .{});
            t.gpa.destroy(s);
            return null;
        };
        _ = api.SetWindowLongPtrW(s.hwnd.?, GWLP_USERDATA, @bitCast(@intFromPtr(s)));
        s.taskbar_created = api.RegisterWindowMessageW(std.unicode.utf8ToUtf16LeStringLiteral("TaskbarCreated"));
        t.state = s;
        return s;
    }

    /// Shows `item` (null: none), on this, the frame's, thread.
    pub fn set(t: *Tray, item: ?tray_.Item) error{OutOfMemory}!void {
        const it = item orelse {
            if (t.state) |s| {
                s.wanted = false;
                if (!s.busy()) remove(s);
            }
            return;
        };
        const s = t.ensure() orelse return;
        // Review of #1078: out of memory below leaves no menu, never one on memory reused.
        s.entries = &.{};
        _ = s.arena.reset(.retain_capacity);
        const a = s.arena.allocator();
        const entries = try a.alloc(tray_.Entry, @min(it.menu.len, tray_.max_entries));
        for (entries, it.menu[0..entries.len]) |*to, from| {
            to.* = from;
            to.label = try a.dupe(u8, from.label);
            to.action = try a.dupe(u8, from.action);
        }
        s.entries = entries;
        s.wanted = true;
        var d = s.data;
        wideInto(&d.szTip, if (it.tooltip.len > 0) it.tooltip else it.title);
        const side: u16 = @intCast(std.math.clamp(api.GetSystemMetrics(SM_CXSMICON), 16, 256));
        if (pick(it.icons, side)) |p| {
            var h: std.hash.Wyhash = .init(p.width);
            h.update(p.argb);
            const key = h.final() | 1; // never 0: none
            if (key != s.icon_key) if (iconOf(p)) |icon| {
                if (s.icon) |old| _ = api.DestroyIcon(old);
                s.icon = icon;
                s.icon_key = key;
            };
        } else if (s.icon) |old| {
            // None now (review of #1078): the app's icon again.
            _ = api.DestroyIcon(old);
            s.icon = null;
            s.icon_key = 0;
        }
        d.hIcon = s.icon orelse api.LoadIconW(null, IDI_APPLICATION);
        if (std.meta.eql(d.szTip, s.data.szTip) and d.hIcon == s.data.hIcon and s.added) return;
        s.data = d;
        show(s);
    }

    /// A balloon on the icon (the app's icon brought for it when no tray is asked for), after any on screen.
    pub fn notify(t: *Tray, n: notification.Notification) notification.Error!void {
        const s = t.ensure() orelse return error.NoPortal;
        if (s.data.hIcon == null) s.data.hIcon = api.LoadIconW(null, IDI_APPLICATION);
        var d = s.data;
        d.uFlags |= NIF_INFO;
        wideInto(&d.szInfoTitle, n.title);
        wideInto(&d.szInfo, if (n.body.len > 0) n.body else " "); // an empty one shows nothing
        d.dwInfoFlags = NIIF_NONE;
        // "-": none to report when clicked (an action's name is never one).
        const b = notification.Action.init(n.id, if (n.default_action.len > 0) n.default_action else "-") orelse return error.InvalidNotification;
        // Review of #1078: kept only once the shell took it.
        if (!s.added) add(s, &d) else if (api.Shell_NotifyIconW(NIM_MODIFY, &d) == 0) return error.NoPortal;
        if (!s.added) return error.NoPortal;
        if (s.queued_len == max_queued) {
            std.mem.copyForwards(notification.Action, s.queued[0 .. max_queued - 1], s.queued[1..max_queued]);
            s.queued_len -= 1;
        }
        s.queued[s.queued_len] = b;
        s.queued_len += 1;
    }

    /// Takes the balloon of `which` away if it shows; one still queued reports nothing when it shows
    /// (`ponytail:` the shell can't take back a queued balloon).
    pub fn withdraw(t: *Tray, which: []const u8) void {
        const s = t.state orelse return;
        for (s.queued[0..s.queued_len]) |*q| if (std.mem.eql(u8, q.id(), which)) {
            q.* = notification.Action.init(which, "-").?;
        };
        const b = s.shown orelse return;
        if (!std.mem.eql(u8, b.id(), which)) return;
        dismiss(s);
    }

    /// What the window heard, for the next frame: tray events, then clicked balloons' actions into `actions`.
    pub fn pull(t: *Tray, actions: *std.ArrayList(notification.Action), gpa: std.mem.Allocator) error{OutOfMemory}!void {
        const s = t.state orelse return;
        try t.events.appendSlice(t.gpa, s.events.items);
        s.events.clearRetainingCapacity();
        try actions.appendSlice(gpa, s.clicked.items);
        s.clicked.clearRetainingCapacity();
    }
};

fn show(s: *State) void {
    var d = s.data;
    if (!s.added) return add(s, &d);
    _ = api.Shell_NotifyIconW(NIM_MODIFY, &d);
}

fn add(s: *State, d: *NOTIFYICONDATAW) void {
    d.hWnd = s.hwnd;
    d.uFlags |= NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
    d.uCallbackMessage = callback_message;
    s.data.hWnd = s.hwnd;
    s.data.uFlags |= NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
    s.data.uCallbackMessage = callback_message;
    if (api.Shell_NotifyIconW(NIM_ADD, d) == 0) {
        log.info("tray: the notification area refused the icon", .{});
        return;
    }
    var v = s.data;
    v.uVersion = NOTIFYICON_VERSION_4;
    _ = api.Shell_NotifyIconW(NIM_SETVERSION, &v);
    s.added = true;
}

fn remove(s: *State) void {
    if (!s.added) return;
    _ = api.Shell_NotifyIconW(NIM_DELETE, &s.data);
    s.added = false;
}

/// The balloon on screen went (clicked, timed out, closed): the icon too when it came only for balloons.
fn balloonGone(s: *State) void {
    s.shown = null;
    if (!s.wanted and !s.busy()) remove(s);
}

/// Takes the balloon on screen away.
fn dismiss(s: *State) void {
    s.shown = null;
    if (!s.wanted and !s.busy()) return remove(s);
    var d = s.data;
    d.uFlags |= NIF_INFO;
    d.szInfo[0] = 0; // an empty text takes the balloon away
    _ = api.Shell_NotifyIconW(NIM_MODIFY, &d);
}

/// `p` as an icon: its pixels a 32-bit DIB with straight alpha, an empty mask.
fn iconOf(p: tray_.Pixmap) ?HICON {
    var bits: ?[*]u8 = null;
    const color = api.CreateDIBSection(null, &.{ .biWidth = p.width, .biHeight = -@as(i32, p.height) }, 0, &bits, null, 0) orelse return null;
    defer _ = api.DeleteObject(color);
    bgraOf(bits.?[0 .. @as(usize, p.width) * p.height * 4], p);
    const mask = api.CreateBitmap(p.width, p.height, 1, 1, null) orelse return null;
    defer _ = api.DeleteObject(mask);
    return api.CreateIconIndirect(&.{ .hbmMask = mask, .hbmColor = color });
}

fn proc(hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
    const at: usize = @bitCast(api.GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (at == 0) return api.DefWindowProcW(hwnd, msg, wparam, lparam);
    const s: *State = @ptrFromInt(at);
    if (msg == s.taskbar_created and s.taskbar_created != 0) {
        // Explorer restarted: the icon is gone with it.
        s.added = false;
        // The shell's balloons went with it.
        s.shown = null;
        s.queued_len = 0;
        if (s.wanted) show(s);
        return 0;
    }
    if (msg != callback_message) return api.DefWindowProcW(hwnd, msg, wparam, lparam);
    switch (callbackOf(wparam, lparam)) {
        .activate => |p| if (s.events.items.len < tray_.max_events) s.events.append(s.gpa, .{ .activate = p }) catch {},
        .menu => |p| showMenu(s, p),
        .balloon_shown => if (s.queued_len > 0) {
            s.shown = s.queued[0];
            std.mem.copyForwards(notification.Action, s.queued[0 .. s.queued_len - 1], s.queued[1..s.queued_len]);
            s.queued_len -= 1;
        },
        .balloon_clicked => {
            if (s.shown) |b| if (!std.mem.eql(u8, b.name(), "-")) s.clicked.append(s.gpa, b) catch {};
            balloonGone(s);
        },
        .balloon_gone => balloonGone(s),
        .other => {},
    }
    return 0;
}

fn showMenu(s: *State, at: tray_.Point) void {
    if (s.entries.len == 0) return;
    const root = api.CreatePopupMenu() orelse return;
    defer _ = api.DestroyMenu(root); // its submenus with it
    var subs: [tray_.max_entries]?HMENU = @splat(null);
    for (s.entries, 0..) |e, i| {
        const into = if (e.parent == 0) root else (subs[e.parent - 1] orelse continue);
        if (e.separator) {
            _ = api.AppendMenuW(into, MF_SEPARATOR, 0, null);
            continue;
        }
        var lb: [512]u8 = undefined;
        var w: [512]u16 = undefined;
        wideInto(&w, menuLabel(&lb, e.label));
        var flags: u32 = MF_STRING;
        if (!e.enabled) flags |= MF_GRAYED;
        if (e.checked orelse false) flags |= MF_CHECKED;
        if (e.parent == 0 and hasKids(s.entries, i)) {
            const sub = api.CreatePopupMenu() orelse continue;
            subs[i] = sub;
            _ = api.AppendMenuW(into, flags | MF_POPUP, @intFromPtr(sub), @ptrCast(&w));
        } else _ = api.AppendMenuW(into, flags, i + 1, @ptrCast(&w));
    }
    // As the shell's own: the window in front, so the menu closes when clicked away from.
    _ = api.SetForegroundWindow(s.hwnd.?);
    const cmd = api.TrackPopupMenu(root, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY, at.x, at.y, 0, s.hwnd.?, null);
    _ = api.PostMessageW(s.hwnd.?, 0, 0, 0);
    if (chosenOf(s.entries, @intCast(@max(cmd, 0)))) |c| if (s.events.items.len < tray_.max_events) s.events.append(s.gpa, .{ .chosen = c }) catch {};
}
