// SPDX-License-Identifier: MIT

//! The Win32 calls the Windows backend makes (#70, #71, #467):
//! user32 (windows, messages, input, DPI), gdi32 (putting pixels on a
//! window) and the kernel32 calls std doesn't bind. Declared here as
//! the SDK's headers write them, x64 and ARM64 alike; referenced only
//! when building for Windows.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/api/winuser/
//! https://learn.microsoft.com/en-us/windows/win32/api/wingdi/

const std = @import("std");

/// A window handle.
pub const HWND = *opaque {};
/// A module handle (the program's, for its window class).
pub const HINSTANCE = *opaque {};
/// A device context: where GDI draws.
pub const HDC = *opaque {};
/// A cursor handle.
pub const HCURSOR = *opaque {};
/// A kernel object handle (events, files).
pub const HANDLE = *anyopaque;
/// Win32's BOOL: nonzero is true.
pub const BOOL = c_int;
/// A message's first parameter.
pub const WPARAM = usize;
/// A message's second parameter.
pub const LPARAM = isize;
/// What a window procedure returns.
pub const LRESULT = isize;

/// A window procedure: what each message to the window is handed to.
pub const WNDPROC = *const fn (HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

/// A point in pixels.
pub const POINT = extern struct { x: i32 = 0, y: i32 = 0 };
/// A rectangle in pixels, right and bottom past its last pixel.
pub const RECT = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };

/// A window class: its procedure, cursor and name (`RegisterClassExW`).
pub const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32 = 0,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?HINSTANCE = null,
    hIcon: ?*anyopaque = null,
    hCursor: ?HCURSOR = null,
    hbrBackground: ?*anyopaque = null,
    lpszMenuName: ?[*:0]const u16 = null,
    lpszClassName: [*:0]const u16,
    hIconSm: ?*anyopaque = null,
};

/// A message as `PeekMessageW` gives it.
pub const MSG = extern struct {
    hwnd: ?HWND = null,
    message: u32 = 0,
    wParam: WPARAM = 0,
    lParam: LPARAM = 0,
    time: u32 = 0,
    pt: POINT = .{},
    lPrivate: u32 = 0,
};

/// What `BeginPaint` fills.
pub const PAINTSTRUCT = extern struct {
    hdc: ?HDC = null,
    fErase: BOOL = 0,
    rcPaint: RECT = .{},
    fRestore: BOOL = 0,
    fIncUpdate: BOOL = 0,
    rgbReserved: [32]u8 = @splat(0),
};

/// `TrackMouseEvent`'s ask: a `WM_MOUSELEAVE` when the pointer goes.
pub const TRACKMOUSEEVENT = extern struct {
    cbSize: u32 = @sizeOf(TRACKMOUSEEVENT),
    dwFlags: u32,
    hwndTrack: HWND,
    dwHoverTime: u32 = 0,
};

/// A device-independent bitmap's header: size, 32 bits a pixel, no compression.
pub const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = 0, // BI_RGB
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};

/// A DIB's header and (unused) color table: `SetDIBitsToDevice`'s description of the pixels.
pub const BITMAPINFO = extern struct {
    bmiHeader: BITMAPINFOHEADER,
    bmiColors: [1]u32 = .{0},
};

// Messages.
/// The `WM_DESTROY` message.
pub const WM_DESTROY = 0x0002;
/// The `WM_SIZE` message.
pub const WM_SIZE = 0x0005;
/// The `WM_SETFOCUS` message.
pub const WM_SETFOCUS = 0x0007;
/// The `WM_KILLFOCUS` message.
pub const WM_KILLFOCUS = 0x0008;
/// The `WM_PAINT` message.
pub const WM_PAINT = 0x000F;
/// The `WM_CLOSE` message.
pub const WM_CLOSE = 0x0010;
/// The `WM_ERASEBKGND` message.
pub const WM_ERASEBKGND = 0x0014;
/// The `WM_ACTIVATEAPP` message.
pub const WM_ACTIVATEAPP = 0x001C;
/// The `WM_SETCURSOR` message.
pub const WM_SETCURSOR = 0x0020;
/// The `WM_GETMINMAXINFO` message.
pub const WM_GETMINMAXINFO = 0x0024;
/// The `WM_KEYDOWN` message.
pub const WM_KEYDOWN = 0x0100;
/// The `WM_KEYUP` message.
pub const WM_KEYUP = 0x0101;
/// The `WM_CHAR` message.
pub const WM_CHAR = 0x0102;
/// The `WM_SYSKEYDOWN` message.
pub const WM_SYSKEYDOWN = 0x0104;
/// The `WM_SYSKEYUP` message.
pub const WM_SYSKEYUP = 0x0105;
/// The `WM_SYSCHAR` message.
pub const WM_SYSCHAR = 0x0106;
/// The `WM_MOUSEMOVE` message.
pub const WM_MOUSEMOVE = 0x0200;
/// The `WM_LBUTTONDOWN` message.
pub const WM_LBUTTONDOWN = 0x0201;
/// The `WM_LBUTTONUP` message.
pub const WM_LBUTTONUP = 0x0202;
/// The `WM_RBUTTONDOWN` message.
pub const WM_RBUTTONDOWN = 0x0204;
/// The `WM_RBUTTONUP` message.
pub const WM_RBUTTONUP = 0x0205;
/// The `WM_MBUTTONDOWN` message.
pub const WM_MBUTTONDOWN = 0x0207;
/// The `WM_MBUTTONUP` message.
pub const WM_MBUTTONUP = 0x0208;
/// The `WM_MOUSEWHEEL` message.
pub const WM_MOUSEWHEEL = 0x020A;
/// The `WM_XBUTTONDOWN` message.
pub const WM_XBUTTONDOWN = 0x020B;
/// The `WM_XBUTTONUP` message.
pub const WM_XBUTTONUP = 0x020C;
/// The `WM_MOUSEHWHEEL` message.
pub const WM_MOUSEHWHEEL = 0x020E;
/// The `WM_CAPTURECHANGED` message.
pub const WM_CAPTURECHANGED = 0x0215;
/// The `WM_MOUSELEAVE` message.
pub const WM_MOUSELEAVE = 0x02A3;
/// The `WM_DPICHANGED` message.
pub const WM_DPICHANGED = 0x02E0;
/// The `WM_USER` message.
pub const WM_USER = 0x0400;

/// `WM_GETMINMAXINFO`'s sizes: the window's least and greatest track sizes.
pub const MINMAXINFO = extern struct {
    ptReserved: POINT = .{},
    ptMaxSize: POINT = .{},
    ptMaxPosition: POINT = .{},
    ptMinTrackSize: POINT = .{},
    ptMaxTrackSize: POINT = .{},
};

/// A top-level window with a title bar, borders and the system's buttons.
pub const WS_OVERLAPPEDWINDOW = 0x00CF0000;
/// The system picks the place.
pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));
/// Repaint when the width changes.
pub const CS_HREDRAW = 0x0002;
/// Repaint when the height changes.
pub const CS_VREDRAW = 0x0001;
/// Each window its own device context.
pub const CS_OWNDC = 0x0020;
/// `ShowWindow`: show it as it is.
pub const SW_SHOW = 5;
/// `PeekMessageW`: take the message off the queue.
pub const PM_REMOVE = 0x0001;
/// Any message wakes the wait.
pub const QS_ALLINPUT = 0x04FF;
/// Wake for messages already in the queue too.
pub const MWMO_INPUTAVAILABLE = 0x0004;
/// The first handle waited on was signaled; the next ones follow it.
pub const WAIT_OBJECT_0 = 0;
/// A wait's time ran out.
pub const WAIT_TIMEOUT = 258;
/// Wait as long as it takes.
pub const INFINITE: u32 = 0xFFFFFFFF;
/// The window's spare pointer: its `Window`.
pub const GWLP_USERDATA = -21;
/// `SetWindowPos`: keep its place in the stack.
pub const SWP_NOZORDER = 0x0004;
/// `SetWindowPos`: don't activate it.
pub const SWP_NOACTIVATE = 0x0010;
/// `SetWindowPos`: keep its position.
pub const SWP_NOMOVE = 0x0002;
/// Track the pointer leaving.
pub const TME_LEAVE = 0x0002;
/// A DIB's colors are RGB values, not palette indices.
pub const DIB_RGB_COLORS = 0;
/// `WM_SETCURSOR`: the pointer is over the client area.
pub const HTCLIENT = 1;
/// The standard arrow cursor.
pub const IDC_ARROW: usize = 32512;
/// `RegisterClassExW`: the class is registered already (another window).
pub const ERROR_CLASS_ALREADY_EXISTS = 1410;
/// `DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2`.
pub const per_monitor_v2: isize = -4;

/// Virtual key `VK_SHIFT`.
pub const VK_SHIFT = 0x10;
/// Virtual key `VK_CONTROL`.
pub const VK_CONTROL = 0x11;
/// Virtual key `VK_MENU`.
pub const VK_MENU = 0x12;
/// Virtual key `VK_CAPITAL`.
pub const VK_CAPITAL = 0x14;
/// Virtual key `VK_LWIN`.
pub const VK_LWIN = 0x5B;
/// Virtual key `VK_RWIN`.
pub const VK_RWIN = 0x5C;
/// Virtual key `VK_NUMLOCK`.
pub const VK_NUMLOCK = 0x90;
/// Virtual key `VK_LCONTROL`.
pub const VK_LCONTROL = 0xA2;
/// Virtual key `VK_RMENU`.
pub const VK_RMENU = 0xA5;
/// Virtual key `VK_F4`.
pub const VK_F4 = 0x73;
/// A key carrying a Unicode character from an input method or `SendInput`: its text comes as `WM_CHAR`.
pub const VK_PACKET = 0xE7;

/// `RegisterClassExW` (user32).
pub extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
/// `CreateWindowExW` (user32).
pub extern "user32" fn CreateWindowExW(ex_style: u32, class: [*:0]const u16, name: [*:0]const u16, style: u32, x: i32, y: i32, w: i32, h: i32, parent: ?HWND, menu: ?*anyopaque, instance: ?HINSTANCE, param: ?*anyopaque) callconv(.winapi) ?HWND;
/// `DefWindowProcW` (user32).
pub extern "user32" fn DefWindowProcW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
/// `DestroyWindow` (user32).
pub extern "user32" fn DestroyWindow(HWND) callconv(.winapi) BOOL;
/// `ShowWindow` (user32).
pub extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) BOOL;
/// `PeekMessageW` (user32).
pub extern "user32" fn PeekMessageW(*MSG, ?HWND, u32, u32, u32) callconv(.winapi) BOOL;
/// `TranslateMessage` (user32).
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) BOOL;
/// `DispatchMessageW` (user32).
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
/// `MsgWaitForMultipleObjectsEx` (user32).
pub extern "user32" fn MsgWaitForMultipleObjectsEx(count: u32, handles: ?[*]const HANDLE, ms: u32, wake_mask: u32, flags: u32) callconv(.winapi) u32;
/// `GetDC` (user32).
pub extern "user32" fn GetDC(?HWND) callconv(.winapi) ?HDC;
/// `ReleaseDC` (user32).
pub extern "user32" fn ReleaseDC(?HWND, HDC) callconv(.winapi) i32;
/// `BeginPaint` (user32).
pub extern "user32" fn BeginPaint(HWND, *PAINTSTRUCT) callconv(.winapi) ?HDC;
/// `EndPaint` (user32).
pub extern "user32" fn EndPaint(HWND, *const PAINTSTRUCT) callconv(.winapi) BOOL;
/// `GetClientRect` (user32).
pub extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) BOOL;
/// `SetWindowTextW` (user32).
pub extern "user32" fn SetWindowTextW(HWND, [*:0]const u16) callconv(.winapi) BOOL;
/// `SetWindowLongPtrW` (user32).
pub extern "user32" fn SetWindowLongPtrW(HWND, i32, isize) callconv(.winapi) isize;
/// `GetWindowLongPtrW` (user32).
pub extern "user32" fn GetWindowLongPtrW(HWND, i32) callconv(.winapi) isize;
/// `SetWindowPos` (user32).
pub extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) BOOL;
/// `GetDpiForWindow` (user32).
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) u32;
/// `SetProcessDpiAwarenessContext` (user32).
pub extern "user32" fn SetProcessDpiAwarenessContext(isize) callconv(.winapi) BOOL;
/// `AdjustWindowRectExForDpi` (user32).
pub extern "user32" fn AdjustWindowRectExForDpi(*RECT, style: u32, menu: BOOL, ex_style: u32, dpi: u32) callconv(.winapi) BOOL;
/// `GetKeyState` (user32).
pub extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
/// `TrackMouseEvent` (user32).
pub extern "user32" fn TrackMouseEvent(*TRACKMOUSEEVENT) callconv(.winapi) BOOL;
/// `SetCapture` (user32).
pub extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
/// `ReleaseCapture` (user32).
pub extern "user32" fn ReleaseCapture() callconv(.winapi) BOOL;
/// `LoadCursorW` (user32).
pub extern "user32" fn LoadCursorW(?HINSTANCE, usize) callconv(.winapi) ?HCURSOR;
/// `PostMessageW` (user32).
pub extern "user32" fn PostMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) BOOL;
/// `SendMessageW` (user32).
pub extern "user32" fn SendMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

/// `SetDIBitsToDevice` (gdi32).
pub extern "gdi32" fn SetDIBitsToDevice(HDC, x: i32, y: i32, w: u32, h: u32, src_x: i32, src_y: i32, start_scan: u32, lines: u32, bits: *const anyopaque, info: *const BITMAPINFO, use: u32) callconv(.winapi) i32;

/// `GetModuleHandleW` (kernel32).
pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?HINSTANCE;
/// `CreateEventW` (kernel32).
pub extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual_reset: BOOL, initial: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
/// `SetEvent` (kernel32).
pub extern "kernel32" fn SetEvent(HANDLE) callconv(.winapi) BOOL;
/// `ResetEvent` (kernel32).
pub extern "kernel32" fn ResetEvent(HANDLE) callconv(.winapi) BOOL;
/// `CloseHandle` (kernel32).
pub extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) BOOL;

/// #584: a transition's date in `DYNAMIC_TIME_ZONE_INFORMATION` (and `SYSTEMTIME` generally).
pub const SYSTEMTIME = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};

/// #584: the local zone as `GetDynamicTimeZoneInformation` gives it.
pub const DYNAMIC_TIME_ZONE_INFORMATION = extern struct {
    Bias: i32,
    StandardName: [32]u16,
    StandardDate: SYSTEMTIME,
    StandardBias: i32,
    DaylightName: [32]u16,
    DaylightDate: SYSTEMTIME,
    DaylightBias: i32,
    TimeZoneKeyName: [128]u16,
    DynamicDaylightTimeDisabled: u8,
};
/// `GetDynamicTimeZoneInformation`'s failure.
pub const TIME_ZONE_ID_INVALID: u32 = 0xFFFFFFFF;
pub extern "kernel32" fn GetDynamicTimeZoneInformation(info: *DYNAMIC_TIME_ZONE_INFORMATION) callconv(.winapi) u32;
/// `WaitForSingleObject` (kernel32).
pub extern "kernel32" fn WaitForSingleObject(HANDLE, ms: u32) callconv(.winapi) u32;
/// `GetTickCount64` (kernel32).
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
/// `GetLastError` (kernel32).
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;

/// The `WM_MOVE` message: the window moved.
pub const WM_MOVE = 0x0003;
/// The `WM_DISPLAYCHANGE` message: a display's mode changed.
pub const WM_DISPLAYCHANGE = 0x007E;
/// `MonitorFromWindow`: the monitor nearest the window.
pub const MONITOR_DEFAULTTONEAREST = 2;
/// `EnumDisplaySettingsW`: the mode in use now.
pub const ENUM_CURRENT_SETTINGS: u32 = 0xFFFFFFFF;
/// `GetPixel`'s answer for a pixel it can't read.
pub const CLR_INVALID: u32 = 0xFFFFFFFF;
/// A monitor.
pub const HMONITOR = *opaque {};
/// `GetMonitorInfoW`'s answer, with the monitor's device name.
pub const MONITORINFOEXW = extern struct { cbSize: u32 = @sizeOf(MONITORINFOEXW), rcMonitor: RECT = .{}, rcWork: RECT = .{}, dwFlags: u32 = 0, szDevice: [32]u16 = @splat(0) };
/// A display's mode (`EnumDisplaySettingsW`): its display fields; the
/// printer ones kept for the layout.
pub const DEVMODEW = extern struct {
    dmDeviceName: [32]u16 = @splat(0),
    dmSpecVersion: u16 = 0,
    dmDriverVersion: u16 = 0,
    dmSize: u16 = @sizeOf(DEVMODEW),
    dmDriverExtra: u16 = 0,
    dmFields: u32 = 0,
    dmPosition: [2]i32 = .{ 0, 0 },
    dmDisplayOrientation: u32 = 0,
    dmDisplayFixedOutput: u32 = 0,
    dmPrinter: [5]i16 = @splat(0),
    dmFormName: [32]u16 = @splat(0),
    dmLogPixels: u16 = 0,
    dmBitsPerPel: u32 = 0,
    dmPelsWidth: u32 = 0,
    dmPelsHeight: u32 = 0,
    dmDisplayFlags: u32 = 0,
    dmDisplayFrequency: u32 = 0,
    dmRest: [8]u32 = @splat(0),
};
/// `MonitorFromWindow` (user32).
pub extern "user32" fn MonitorFromWindow(hwnd: HWND, flags: u32) callconv(.winapi) ?HMONITOR;
/// `GetMonitorInfoW` (user32).
pub extern "user32" fn GetMonitorInfoW(monitor: HMONITOR, info: *MONITORINFOEXW) callconv(.winapi) BOOL;
/// `EnumDisplaySettingsW` (user32).
pub extern "user32" fn EnumDisplaySettingsW(device: ?[*:0]const u16, mode: u32, devmode: *DEVMODEW) callconv(.winapi) BOOL;
/// `GetPixel` (gdi32).
pub extern "gdi32" fn GetPixel(dc: HDC, x: i32, y: i32) callconv(.winapi) u32;

/// The `WM_SETTINGCHANGE` message: a system parameter changed.
pub const WM_SETTINGCHANGE = 0x001A;
/// The `WM_THEMECHANGED` message.
pub const WM_THEMECHANGED = 0x031A;
/// The `WM_DWMCOLORIZATIONCOLORCHANGED` message: the accent changed.
pub const WM_DWMCOLORIZATIONCOLORCHANGED = 0x0320;
/// `SystemParametersInfoW`: the high contrast settings (`HIGHCONTRASTW`).
pub const SPI_GETHIGHCONTRAST = 0x0042;
/// `SystemParametersInfoW`: animations in windows on (a BOOL).
pub const SPI_GETCLIENTAREAANIMATION = 0x1042;
/// `HIGHCONTRASTW.dwFlags`: high contrast is on.
pub const HCF_HIGHCONTRASTON = 0x00000001;
/// `RegGetValueW`: the current user's hive.
pub const HKEY_CURRENT_USER: usize = 0x80000001;
/// `RegGetValueW`: only a DWORD value (any other type fails).
pub const RRF_RT_REG_DWORD = 0x00000010;
/// `DwmSetWindowAttribute`: a dark title bar (Windows 10 20H1 and later).
pub const DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
/// `SystemParametersInfoW`'s high contrast settings.
pub const HIGHCONTRASTW = extern struct { cbSize: u32 = @sizeOf(HIGHCONTRASTW), dwFlags: u32 = 0, lpszDefaultScheme: ?[*:0]u16 = null };
/// `SystemParametersInfoW` (user32).
pub extern "user32" fn SystemParametersInfoW(action: u32, param: u32, pv: ?*anyopaque, win_ini: u32) callconv(.winapi) BOOL;
/// `GetCaretBlinkTime` (user32).
pub extern "user32" fn GetCaretBlinkTime() callconv(.winapi) u32;
/// `GetDoubleClickTime` (user32).
pub extern "user32" fn GetDoubleClickTime() callconv(.winapi) u32;
/// `RegGetValueW` (advapi32).
pub extern "advapi32" fn RegGetValueW(key: usize, sub_key: ?[*:0]const u16, value: ?[*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, len: ?*u32) callconv(.winapi) i32;
/// `DwmGetColorizationColor` (dwmapi).
pub extern "dwmapi" fn DwmGetColorizationColor(color: *u32, opaque_blend: *BOOL) callconv(.winapi) i32;
/// `DwmSetWindowAttribute` (dwmapi).
pub extern "dwmapi" fn DwmSetWindowAttribute(hwnd: HWND, attribute: u32, value: *const anyopaque, size: u32) callconv(.winapi) i32;

// #72: the clipboard, cursors and input methods.

/// `CF_DIB`: a bitmap, its header then its pixels.
pub const CF_DIB = 8;
/// `CF_UNICODETEXT`: NUL-ended UTF-16 text.
pub const CF_UNICODETEXT = 13;
/// `WM_APP`: the first message an app may use as its own.
pub const WM_APP = 0x8000;
/// `GlobalAlloc`: movable memory, what the clipboard takes.
pub const GMEM_MOVEABLE = 0x0002;
/// `GlobalAlloc`: zeroed.
pub const GMEM_ZEROINIT = 0x0040;
/// `OpenClipboard` (user32).
pub extern "user32" fn OpenClipboard(owner: ?HWND) callconv(.winapi) BOOL;
/// `CloseClipboard` (user32).
pub extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
/// `EmptyClipboard` (user32).
pub extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
/// `SetClipboardData` (user32): on success the memory is the system's.
pub extern "user32" fn SetClipboardData(format: u32, mem: ?HANDLE) callconv(.winapi) ?HANDLE;
/// `GetClipboardData` (user32): the clipboard's memory, not ours to free.
pub extern "user32" fn GetClipboardData(format: u32) callconv(.winapi) ?HANDLE;
/// `IsClipboardFormatAvailable` (user32).
pub extern "user32" fn IsClipboardFormatAvailable(format: u32) callconv(.winapi) BOOL;
/// `RegisterClipboardFormatW` (user32): 0 when it fails.
pub extern "user32" fn RegisterClipboardFormatW(name: [*:0]const u16) callconv(.winapi) u32;
/// `GlobalAlloc` (kernel32).
pub extern "kernel32" fn GlobalAlloc(flags: u32, bytes: usize) callconv(.winapi) ?HANDLE;
/// `GlobalLock` (kernel32).
pub extern "kernel32" fn GlobalLock(mem: HANDLE) callconv(.winapi) ?*anyopaque;
/// `GlobalUnlock` (kernel32).
pub extern "kernel32" fn GlobalUnlock(mem: HANDLE) callconv(.winapi) BOOL;
/// `GlobalSize` (kernel32).
pub extern "kernel32" fn GlobalSize(mem: HANDLE) callconv(.winapi) usize;
/// `GlobalFree` (kernel32).
pub extern "kernel32" fn GlobalFree(mem: HANDLE) callconv(.winapi) ?HANDLE;
/// `Sleep` (kernel32).
pub extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

/// `SetCursor` (user32): null hides it.
pub extern "user32" fn SetCursor(cursor: ?HCURSOR) callconv(.winapi) ?HCURSOR;
/// `GetCursor` (user32).
pub extern "user32" fn GetCursor() callconv(.winapi) ?HCURSOR;
/// `GetCursorPos` (user32): the pointer on the screen.
pub extern "user32" fn GetCursorPos(p: *POINT) callconv(.winapi) BOOL;
/// `ScreenToClient` (user32).
pub extern "user32" fn ScreenToClient(hwnd: HWND, p: *POINT) callconv(.winapi) BOOL;

/// An input method context.
pub const HIMC = *opaque {};
/// The `WM_IME_SETCONTEXT` message.
pub const WM_IME_SETCONTEXT = 0x0281;
/// The `WM_IME_STARTCOMPOSITION` message.
pub const WM_IME_STARTCOMPOSITION = 0x010D;
/// The `WM_IME_ENDCOMPOSITION` message.
pub const WM_IME_ENDCOMPOSITION = 0x010E;
/// The `WM_IME_COMPOSITION` message.
pub const WM_IME_COMPOSITION = 0x010F;
/// `WM_IME_SETCONTEXT`: the input method would show its own composition window.
pub const ISC_SHOWUICOMPOSITIONWINDOW: usize = 0x80000000;
/// `ImmGetCompositionStringW`: the text being composed.
pub const GCS_COMPSTR = 0x0008;
/// `ImmGetCompositionStringW`: the caret in it, in UTF-16 units.
pub const GCS_CURSORPOS = 0x0080;
/// `ImmGetCompositionStringW`: the text composed.
pub const GCS_RESULTSTR = 0x0800;
/// `COMPOSITIONFORM`: at `ptCurrentPos`.
pub const CFS_POINT = 0x0002;
/// `CANDIDATEFORM`: kept off `rcArea`.
pub const CFS_EXCLUDE = 0x0080;
/// `ImmAssociateContextEx`: the window's default context back.
pub const IACE_DEFAULT = 0x0010;
/// Where the input method shows what's being composed.
pub const COMPOSITIONFORM = extern struct { dwStyle: u32 = 0, ptCurrentPos: POINT = .{}, rcArea: RECT = .{} };
/// Where the input method shows its candidates.
pub const CANDIDATEFORM = extern struct { dwIndex: u32 = 0, dwStyle: u32 = 0, ptCurrentPos: POINT = .{}, rcArea: RECT = .{} };
/// `ImmGetContext` (imm32).
pub extern "imm32" fn ImmGetContext(hwnd: HWND) callconv(.winapi) ?HIMC;
/// `ImmReleaseContext` (imm32).
pub extern "imm32" fn ImmReleaseContext(hwnd: HWND, himc: HIMC) callconv(.winapi) BOOL;
/// `ImmGetCompositionStringW` (imm32): bytes, or a negative error.
pub extern "imm32" fn ImmGetCompositionStringW(himc: HIMC, index: u32, buf: ?*anyopaque, len: u32) callconv(.winapi) i32;
/// `ImmSetCompositionWindow` (imm32).
pub extern "imm32" fn ImmSetCompositionWindow(himc: HIMC, form: *const COMPOSITIONFORM) callconv(.winapi) BOOL;
/// `ImmSetCandidateWindow` (imm32).
pub extern "imm32" fn ImmSetCandidateWindow(himc: HIMC, form: *const CANDIDATEFORM) callconv(.winapi) BOOL;
/// `ImmAssociateContext` (imm32): the window's context set, the last returned.
pub extern "imm32" fn ImmAssociateContext(hwnd: HWND, himc: ?HIMC) callconv(.winapi) ?HIMC;
/// `ImmAssociateContextEx` (imm32).
pub extern "imm32" fn ImmAssociateContextEx(hwnd: HWND, himc: ?HIMC, flags: u32) callconv(.winapi) BOOL;

// #228: the app's own window frame.

/// The `WM_NCCALCSIZE` message: where the client area is in the window.
pub const WM_NCCALCSIZE = 0x0083;
/// The `WM_NCHITTEST` message: what part of the window a point is on.
pub const WM_NCHITTEST = 0x0084;
/// The `WM_NCMOUSEMOVE` message.
pub const WM_NCMOUSEMOVE = 0x00A0;
/// The `WM_NCLBUTTONDOWN` message.
pub const WM_NCLBUTTONDOWN = 0x00A1;
/// The `WM_NCLBUTTONUP` message.
pub const WM_NCLBUTTONUP = 0x00A2;
/// The `WM_NCLBUTTONDBLCLK` message.
pub const WM_NCLBUTTONDBLCLK = 0x00A3;
/// The `WM_NCMOUSELEAVE` message.
pub const WM_NCMOUSELEAVE = 0x02A2;
/// The `WM_SYSCOMMAND` message: a window menu command.
pub const WM_SYSCOMMAND = 0x0112;
/// `TrackMouseEvent`: the pointer leaving the window's frame.
pub const TME_NONCLIENT = 0x0010;
/// `ShowWindow`: minimize.
pub const SW_MINIMIZE = 6;
/// `ShowWindow`: maximize.
pub const SW_MAXIMIZE = 3;
/// `ShowWindow`: back to the floating size.
pub const SW_RESTORE = 9;
/// `WM_SIZE`: the window was maximized.
pub const SIZE_MAXIMIZED = 2;
/// `WM_SIZE`: the window floats.
pub const SIZE_RESTORED = 0;
/// `SetWindowPos`: the frame changed (`WM_NCCALCSIZE` again).
pub const SWP_FRAMECHANGED = 0x0020;
/// `SetWindowPos`: keep the size.
pub const SWP_NOSIZE = 0x0001;
/// `SetWindowPos`: leave owned windows' order.
pub const SWP_NOOWNERZORDER = 0x0200;
/// `GetWindowLongPtrW`: the window's style.
pub const GWL_STYLE = -16;
/// A window with no frame (fullscreen).
pub const WS_POPUP: u32 = 0x80000000;
/// `GetSystemMetricsForDpi`: the sizing border's width.
pub const SM_CXFRAME = 32;
/// `GetSystemMetricsForDpi`: the sizing border's height.
pub const SM_CYFRAME = 33;
/// `GetSystemMetricsForDpi`: the border's padding.
pub const SM_CXPADDEDBORDER = 92;
/// `EnableMenuItem`: by command.
pub const MF_BYCOMMAND = 0x0000;
/// `EnableMenuItem`: grayed.
pub const MF_GRAYED = 0x0001;
/// `TrackPopupMenu`: return the command chosen.
pub const TPM_RETURNCMD = 0x0100;
/// `TrackPopupMenu`: the right button chooses too.
pub const TPM_RIGHTBUTTON = 0x0002;
/// Window menu commands.
pub const SC_SIZE = 0xF000;
pub const SC_MOVE = 0xF010;
pub const SC_MINIMIZE = 0xF020;
pub const SC_MAXIMIZE = 0xF030;
pub const SC_CLOSE = 0xF060;
pub const SC_RESTORE = 0xF120;
/// A menu.
pub const HMENU = *opaque {};
/// `WM_NCCALCSIZE`'s rectangles: the first the client area proposed.
pub const NCCALCSIZE_PARAMS = extern struct { rgrc: [3]RECT, lppos: ?*anyopaque };
/// Where a window is, floating and otherwise.
pub const WINDOWPLACEMENT = extern struct {
    length: u32 = @sizeOf(WINDOWPLACEMENT),
    flags: u32 = 0,
    showCmd: u32 = 0,
    ptMinPosition: POINT = .{},
    ptMaxPosition: POINT = .{},
    rcNormalPosition: RECT = .{},
};
/// How far DWM's frame reaches into the client area.
pub const MARGINS = extern struct { cxLeftWidth: i32 = 0, cxRightWidth: i32 = 0, cyTopHeight: i32 = 0, cyBottomHeight: i32 = 0 };
/// `GetSystemMetricsForDpi` (user32).
pub extern "user32" fn GetSystemMetricsForDpi(index: i32, dpi: u32) callconv(.winapi) i32;
/// `IsZoomed` (user32): maximized.
pub extern "user32" fn IsZoomed(hwnd: HWND) callconv(.winapi) BOOL;
/// `SetForegroundWindow` (user32).
pub extern "user32" fn SetForegroundWindow(hwnd: HWND) callconv(.winapi) BOOL;
/// `IsIconic` (user32): minimized.
pub extern "user32" fn IsIconic(hwnd: HWND) callconv(.winapi) BOOL;
/// `GetWindowRect` (user32): on the screen, frame and all.
pub extern "user32" fn GetWindowRect(hwnd: HWND, r: *RECT) callconv(.winapi) BOOL;
/// `GetWindowPlacement` (user32).
pub extern "user32" fn GetWindowPlacement(hwnd: HWND, p: *WINDOWPLACEMENT) callconv(.winapi) BOOL;
/// `SetWindowPlacement` (user32).
pub extern "user32" fn SetWindowPlacement(hwnd: HWND, p: *const WINDOWPLACEMENT) callconv(.winapi) BOOL;
/// `ClientToScreen` (user32).
pub extern "user32" fn ClientToScreen(hwnd: HWND, p: *POINT) callconv(.winapi) BOOL;
/// `GetSystemMenu` (user32).
pub extern "user32" fn GetSystemMenu(hwnd: HWND, revert: BOOL) callconv(.winapi) ?HMENU;
/// `EnableMenuItem` (user32).
pub extern "user32" fn EnableMenuItem(menu: HMENU, id: u32, flags: u32) callconv(.winapi) BOOL;
/// `SetMenuDefaultItem` (user32).
pub extern "user32" fn SetMenuDefaultItem(menu: HMENU, id: u32, by_position: u32) callconv(.winapi) BOOL;
/// `TrackPopupMenu` (user32): with `TPM_RETURNCMD`, the command chosen, 0 none.
pub extern "user32" fn TrackPopupMenu(menu: HMENU, flags: u32, x: i32, y: i32, reserved: i32, hwnd: HWND, rect: ?*const RECT) callconv(.winapi) BOOL;
/// `DwmExtendFrameIntoClientArea` (dwmapi).
pub extern "dwmapi" fn DwmExtendFrameIntoClientArea(hwnd: HWND, margins: *const MARGINS) callconv(.winapi) i32;

// #1055: several windows.

/// `SetWindowLongPtrW`: the window's owner (a dialog's parent).
pub const GWLP_HWNDPARENT = -8;
/// `ShowWindow`: hide.
pub const SW_HIDE = 0;
/// `IsWindowVisible` (user32).
pub extern "user32" fn IsWindowVisible(hwnd: HWND) callconv(.winapi) BOOL;
/// `IsWindowEnabled` (user32).
pub extern "user32" fn IsWindowEnabled(hwnd: HWND) callconv(.winapi) BOOL;
/// `EnableWindow` (user32): a disabled window takes no input.
pub extern "user32" fn EnableWindow(hwnd: HWND, enable: BOOL) callconv(.winapi) BOOL;

// #1056: popups on windows of their own.

/// A GDI object (a bitmap).
pub const HGDIOBJ = *opaque {};
/// A size in pixels.
pub const SIZE = extern struct { cx: i32 = 0, cy: i32 = 0 };
/// How `UpdateLayeredWindow` blends: premultiplied alpha over what's behind.
pub const BLENDFUNCTION = extern struct { BlendOp: u8 = 0, BlendFlags: u8 = 0, SourceConstantAlpha: u8 = 255, AlphaFormat: u8 = 1 };
/// `UpdateLayeredWindow`: by the pixels' alpha.
pub const ULW_ALPHA = 0x00000002;
/// A layered window: drawn from a bitmap with alpha.
pub const WS_EX_LAYERED = 0x00080000;
/// A tool window: off the task bar and Alt+Tab.
pub const WS_EX_TOOLWINDOW = 0x00000080;
/// Never activated by a click.
pub const WS_EX_NOACTIVATE = 0x08000000;
/// `GetWindowLongPtrW`: the extended style.
pub const GWL_EXSTYLE = -20;
/// The `WM_MOUSEACTIVATE` message.
pub const WM_MOUSEACTIVATE = 0x0021;
/// `WM_MOUSEACTIVATE`: don't activate it.
pub const MA_NOACTIVATE = 3;
/// `ShowWindow`: show without activating.
pub const SW_SHOWNOACTIVATE = 4;
/// `MonitorFromRect`'s monitor nearest the rect.
pub extern "user32" fn MonitorFromRect(r: *const RECT, flags: u32) callconv(.winapi) ?HMONITOR;
/// `UpdateLayeredWindow` (user32).
pub extern "user32" fn UpdateLayeredWindow(hwnd: HWND, dst: ?HDC, at: ?*const POINT, size: ?*const SIZE, src: ?HDC, src_at: ?*const POINT, key: u32, blend: ?*const BLENDFUNCTION, flags: u32) callconv(.winapi) BOOL;
/// `CreateDIBSection` (gdi32): the pixels' memory in `bits`.
pub extern "gdi32" fn CreateDIBSection(dc: ?HDC, info: *const BITMAPINFO, usage: u32, bits: *?*anyopaque, section: ?HANDLE, offset: u32) callconv(.winapi) ?HGDIOBJ;
/// `CreateCompatibleDC` (gdi32).
pub extern "gdi32" fn CreateCompatibleDC(dc: ?HDC) callconv(.winapi) ?HDC;
/// `SelectObject` (gdi32).
pub extern "gdi32" fn SelectObject(dc: HDC, obj: HGDIOBJ) callconv(.winapi) ?HGDIOBJ;
/// `DeleteObject` (gdi32).
pub extern "gdi32" fn DeleteObject(obj: HGDIOBJ) callconv(.winapi) BOOL;
/// `DeleteDC` (gdi32).
pub extern "gdi32" fn DeleteDC(dc: HDC) callconv(.winapi) BOOL;

/// The low 16 bits of a message parameter.
pub fn lo(x: usize) u16 {
    return @truncate(x);
}

/// The high 16 bits of a message parameter.
pub fn hi(x: usize) u16 {
    return @truncate(x >> 16);
}

comptime {
    std.debug.assert(@sizeOf(DEVMODEW) == 220);
    std.debug.assert(@sizeOf(MONITORINFOEXW) == 104);
    std.debug.assert(@sizeOf(WINDOWPLACEMENT) == 44);
}
