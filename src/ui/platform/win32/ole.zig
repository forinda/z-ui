// SPDX-License-Identifier: MIT

//! #1057: drag and drop on Windows through OLE (Windows only). Three COM objects, written by hand as their
//! vtables: `Target`, an `IDropTarget` a window registers (`RegisterDragDrop`), telling the window's `Hook` of
//! each drag over it; `Data`, an `IDataObject` holding a drag out's formats; and `Source`, the `IDropSource`
//! `DoDragDrop` asks whether the drag goes on. `offers` and `read` take what another app's `IDataObject` holds:
//! files (`CF_HDROP`, as a URI list), text (`CF_UNICODETEXT`) and PNG, each within `clipboard.max_read`.
//!
//! `DoDragDrop` is modal: it runs its own message loop until the drop, so no frame is built while the app's
//! drag is out (ponytail: Windows' own way; frames go on once it's dropped). `outgoing` says, while it runs,
//! that a drag over any of the app's windows is its own.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/com/drag-and-drop,
//! https://learn.microsoft.com/en-us/windows/win32/api/oleidl/nn-oleidl-idroptarget,
//! https://learn.microsoft.com/en-us/windows/win32/api/objidl/nn-objidl-idataobject,
//! https://learn.microsoft.com/en-us/windows/win32/api/ole2/nf-ole2-dodragdrop

const std = @import("std");
const w32 = @import("api.zig");
const formats = @import("../formats.zig");
const clipboard = @import("clipboard.zig");
const dragdrop = @import("dragdrop.zig");

const log = std.log.scoped(.win32);

/// A COM result: 0 or more success, negative failure.
pub const HRESULT = i32;
const S_OK: HRESULT = 0;
const S_FALSE: HRESULT = 1;
fn hr(comptime v: u32) HRESULT {
    return @bitCast(v);
}
const E_NOINTERFACE = hr(0x80004002);
const E_NOTIMPL = hr(0x80004001);
const E_POINTER = hr(0x80004003);
const E_OUTOFMEMORY = hr(0x8007000E);
const DV_E_FORMATETC = hr(0x80040064);
const OLE_E_ADVISENOTSUPPORTED = hr(0x80040003);
const DRAGDROP_S_DROP: HRESULT = 0x00040100;
const DRAGDROP_S_CANCEL: HRESULT = 0x00040101;
const DRAGDROP_S_USEDEFAULTCURSORS: HRESULT = 0x00040102;

/// Drop effects (`DROPEFFECT_*`).
/// Nothing done: refused.
pub const effect_none: u32 = 0;
/// The target copies the data; the source keeps it.
pub const effect_copy: u32 = 1;
/// The target takes it; the source removes its own.
pub const effect_move: u32 = 2;

const CF_HDROP: u16 = 15;
const DVASPECT_CONTENT: u32 = 1;
const TYMED_HGLOBAL: u32 = 1;
const DATADIR_GET: u32 = 1;
const MK_LBUTTON: u32 = 1;

const GUID = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
fn iid(a: u32) GUID {
    return .{ .a = a, .b = 0, .c = 0, .d = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };
}
const iid_unknown = iid(0);
const iid_data = iid(0x10E);
const iid_drop_source = iid(0x121);
const iid_drop_target = iid(0x122);

/// What a format is asked for as: its clipboard format id, the content aspect, in global memory (`HGLOBAL`).
pub const FORMATETC = extern struct { cf: u16, ptd: ?*anyopaque = null, aspect: u32 = DVASPECT_CONTENT, lindex: i32 = -1, tymed: u32 = TYMED_HGLOBAL };
/// Data handed over: `GetData`'s, the caller's to free with `ReleaseStgMedium`; zui's give global memory alone.
pub const STGMEDIUM = extern struct { tymed: u32 = 0, hglobal: ?w32.HANDLE = null, release: ?*anyopaque = null };
/// A point in screen pixels (the drop target's; `clientOf` takes them to the window's).
pub const POINTL = extern struct { x: i32, y: i32 };

/// Any `IDataObject`: another app's or ours.
pub const IDataObject = extern struct { vt: *const DataVt };

const DataVt = extern struct {
    QueryInterface: *const fn (*IDataObject, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IDataObject) callconv(.winapi) u32,
    Release: *const fn (*IDataObject) callconv(.winapi) u32,
    GetData: *const fn (*IDataObject, *const FORMATETC, *STGMEDIUM) callconv(.winapi) HRESULT,
    GetDataHere: *const fn (*IDataObject, *const FORMATETC, *STGMEDIUM) callconv(.winapi) HRESULT,
    QueryGetData: *const fn (*IDataObject, *const FORMATETC) callconv(.winapi) HRESULT,
    GetCanonicalFormatEtc: *const fn (*IDataObject, *const FORMATETC, *FORMATETC) callconv(.winapi) HRESULT,
    SetData: *const fn (*IDataObject, *const FORMATETC, *STGMEDIUM, i32) callconv(.winapi) HRESULT,
    EnumFormatEtc: *const fn (*IDataObject, u32, *?*anyopaque) callconv(.winapi) HRESULT,
    DAdvise: *const fn (*IDataObject, *const FORMATETC, u32, ?*anyopaque, *u32) callconv(.winapi) HRESULT,
    DUnadvise: *const fn (*IDataObject, u32) callconv(.winapi) HRESULT,
    EnumDAdvise: *const fn (*IDataObject, *?*anyopaque) callconv(.winapi) HRESULT,
};

const ITarget = extern struct { vt: *const TargetVt };
const TargetVt = extern struct {
    QueryInterface: *const fn (*ITarget, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*ITarget) callconv(.winapi) u32,
    Release: *const fn (*ITarget) callconv(.winapi) u32,
    DragEnter: *const fn (*ITarget, *IDataObject, u32, POINTL, *u32) callconv(.winapi) HRESULT,
    DragOver: *const fn (*ITarget, u32, POINTL, *u32) callconv(.winapi) HRESULT,
    DragLeave: *const fn (*ITarget) callconv(.winapi) HRESULT,
    Drop: *const fn (*ITarget, *IDataObject, u32, POINTL, *u32) callconv(.winapi) HRESULT,
};

const ISource = extern struct { vt: *const SourceVt };
const SourceVt = extern struct {
    QueryInterface: *const fn (*ISource, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*ISource) callconv(.winapi) u32,
    Release: *const fn (*ISource) callconv(.winapi) u32,
    QueryContinueDrag: *const fn (*ISource, i32, u32) callconv(.winapi) HRESULT,
    GiveFeedback: *const fn (*ISource, u32) callconv(.winapi) HRESULT,
};

extern "ole32" fn OleInitialize(reserved: ?*anyopaque) callconv(.winapi) HRESULT;
extern "ole32" fn RegisterDragDrop(hwnd: w32.HWND, target: *ITarget) callconv(.winapi) HRESULT;
extern "ole32" fn RevokeDragDrop(hwnd: w32.HWND) callconv(.winapi) HRESULT;
extern "ole32" fn DoDragDrop(data: *IDataObject, source: *ISource, ok: u32, effect: *u32) callconv(.winapi) HRESULT;
extern "ole32" fn ReleaseStgMedium(m: *STGMEDIUM) callconv(.winapi) void;
extern "shell32" fn SHCreateStdEnumFmtEtc(n: u32, fmts: [*]const FORMATETC, out: *?*anyopaque) callconv(.winapi) HRESULT;
extern "kernel32" fn GlobalSize(mem: w32.HANDLE) callconv(.winapi) usize;

fn same(a: *const GUID, b: GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(&b));
}

/// The app's drag out under way on this thread (`drag`): a drag over its windows is its own.
pub threadlocal var outgoing: bool = false;

/// OLE on this thread, once: false when it can't be (a thread COM already set up multithreaded), logged.
var ole_state: enum { unknown, ready, refused } = .unknown;
fn oleReady() bool {
    if (ole_state == .unknown) {
        const r = OleInitialize(null);
        ole_state = if (r >= 0) .ready else .refused;
        if (ole_state == .refused) log.info("drag and drop: OLE refused (0x{x}); no drops", .{@as(u32, @bitCast(r))});
    }
    return ole_state == .ready;
}

/// What another app's drag offers that zui reads.
pub const Offers = struct { uris: bool = false, text: bool = false, png: bool = false };

/// What a drop is read as.
pub const Kind = enum { uris, text, png };

fn pngId() u16 {
    return @intCast(clipboard.formatId(.png) orelse 0);
}

fn has(d: *IDataObject, cf: u16) bool {
    if (cf == 0) return false;
    const fe: FORMATETC = .{ .cf = cf };
    return d.vt.QueryGetData(d, &fe) == S_OK;
}

/// What `d` holds of what zui reads.
pub fn offers(d: *IDataObject) Offers {
    return .{ .uris = has(d, CF_HDROP), .text = has(d, w32.CF_UNICODETEXT), .png = has(d, pngId()) };
}

/// `d`'s data as `kind`, in zui's form (a URI list, UTF-8 text, PNG bytes), owned; null when it doesn't hold it,
/// not in memory, past `clipboard.max_read`, or not readable (an HDROP of no local file).
pub fn read(gpa: std.mem.Allocator, d: *IDataObject, kind: Kind) error{OutOfMemory}!?[]u8 {
    const cf: u16 = switch (kind) {
        .uris => CF_HDROP,
        .text => w32.CF_UNICODETEXT,
        .png => pngId(),
    };
    if (cf == 0) return null;
    const fe: FORMATETC = .{ .cf = cf };
    var m: STGMEDIUM = .{};
    if (d.vt.GetData(d, &fe, &m) != S_OK) return null;
    defer ReleaseStgMedium(&m);
    if (m.tymed != TYMED_HGLOBAL) return null;
    const mem = m.hglobal orelse return null;
    const size = GlobalSize(mem);
    if (size > clipboard.max_read) {
        log.info("drag and drop: a drop past {d} bytes ({d}) left out", .{ clipboard.max_read, size });
        return null;
    }
    const p: [*]const u8 = @ptrCast(w32.GlobalLock(mem) orelse return null);
    defer _ = w32.GlobalUnlock(mem);
    const bytes = p[0..size];
    return switch (kind) {
        .uris => try dragdrop.uriListOf(gpa, bytes),
        .png => try gpa.dupe(u8, bytes),
        .text => blk: {
            const units = try gpa.alloc(u16, bytes.len / 2);
            defer gpa.free(units);
            @memcpy(std.mem.sliceAsBytes(units), bytes[0 .. units.len * 2]);
            break :blk try clipboard.wideToText(gpa, units);
        },
    };
}

/// What a drag over a window does, as its `Hook` is told it; points in the window's client pixels.
pub const Note = union(enum) {
    enter: struct { data: *IDataObject, x: f32, y: f32, offers: Offers, own: bool },
    over: struct { x: f32, y: f32 },
    leave,
    drop: struct { data: *IDataObject, x: f32, y: f32, own: bool },
};

/// Told each drag step over `hwnd`; returns the drop effect (`effect_*`).
pub const Hook = *const fn (hwnd: w32.HWND, note: Note) u32;

/// A window's `IDropTarget`.
pub const Target = struct {
    iface: ITarget = .{ .vt = &target_vt },
    refs: std.atomic.Value(u32) = .init(1),
    gpa: std.mem.Allocator,
    hwnd: w32.HWND,
    hook: Hook,

    fn of(p: *ITarget) *Target {
        return @fieldParentPtr("iface", p);
    }
};

const target_vt: TargetVt = .{
    .QueryInterface = struct {
        fn f(p: *ITarget, id: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
            if (same(id, iid_unknown) or same(id, iid_drop_target)) {
                _ = Target.of(p).refs.fetchAdd(1, .monotonic);
                out.* = p;
                return S_OK;
            }
            out.* = null;
            return E_NOINTERFACE;
        }
    }.f,
    .AddRef = struct {
        fn f(p: *ITarget) callconv(.winapi) u32 {
            return Target.of(p).refs.fetchAdd(1, .monotonic) + 1;
        }
    }.f,
    .Release = struct {
        fn f(p: *ITarget) callconv(.winapi) u32 {
            const t = Target.of(p);
            const left = t.refs.fetchSub(1, .acq_rel) - 1;
            if (left == 0) t.gpa.destroy(t);
            return left;
        }
    }.f,
    .DragEnter = struct {
        fn f(p: *ITarget, d: *IDataObject, _: u32, pt: POINTL, effect: *u32) callconv(.winapi) HRESULT {
            const t = Target.of(p);
            const c = clientOf(t.hwnd, pt);
            effect.* = t.hook(t.hwnd, .{ .enter = .{ .data = d, .x = c[0], .y = c[1], .offers = offers(d), .own = outgoing } }) & effect.*;
            return S_OK;
        }
    }.f,
    .DragOver = struct {
        fn f(p: *ITarget, _: u32, pt: POINTL, effect: *u32) callconv(.winapi) HRESULT {
            const t = Target.of(p);
            const c = clientOf(t.hwnd, pt);
            effect.* = t.hook(t.hwnd, .{ .over = .{ .x = c[0], .y = c[1] } }) & effect.*;
            return S_OK;
        }
    }.f,
    .DragLeave = struct {
        fn f(p: *ITarget) callconv(.winapi) HRESULT {
            const t = Target.of(p);
            _ = t.hook(t.hwnd, .leave);
            return S_OK;
        }
    }.f,
    .Drop = struct {
        fn f(p: *ITarget, d: *IDataObject, _: u32, pt: POINTL, effect: *u32) callconv(.winapi) HRESULT {
            const t = Target.of(p);
            const c = clientOf(t.hwnd, pt);
            effect.* = t.hook(t.hwnd, .{ .drop = .{ .data = d, .x = c[0], .y = c[1], .own = outgoing } }) & effect.*;
            return S_OK;
        }
    }.f,
};

fn clientOf(hwnd: w32.HWND, pt: POINTL) [2]f32 {
    var p: w32.POINT = .{ .x = pt.x, .y = pt.y };
    _ = w32.ScreenToClient(hwnd, &p);
    return .{ @floatFromInt(p.x), @floatFromInt(p.y) };
}

/// A drop target for `hwnd`, registered with OLE; null when OLE or the registration refuses (logged).
pub fn register(gpa: std.mem.Allocator, hwnd: w32.HWND, hook: Hook) ?*Target {
    if (!oleReady()) return null;
    const t = gpa.create(Target) catch return null;
    t.* = .{ .gpa = gpa, .hwnd = hwnd, .hook = hook };
    const r = RegisterDragDrop(hwnd, &t.iface);
    if (r != S_OK) {
        log.info("drag and drop: RegisterDragDrop refused (0x{x}); no drops on this window", .{@as(u32, @bitCast(r))});
        gpa.destroy(t);
        return null;
    }
    return t;
}

/// Undoes `register` (before the window is destroyed); OLE lets go of its reference, ours goes here.
pub fn revoke(t: *Target) void {
    _ = RevokeDragDrop(t.hwnd);
    _ = target_vt.Release(&t.iface);
}

/// A drag out's data: its formats rendered once, handed to whoever asks (`IDataObject`). Counted: a target may
/// keep it past the drop.
pub const Data = struct {
    iface: IDataObject = .{ .vt = &data_vt },
    refs: std.atomic.Value(u32) = .init(1),
    gpa: std.mem.Allocator,
    fmts: [max]FORMATETC = undefined,
    rendered: [max]clipboard.Rendered = undefined,
    len: usize = 0,

    const max = formats.max_items + 1; // + CF_HDROP for a URI list

    fn of(p: *IDataObject) *Data {
        return @fieldParentPtr("iface", p);
    }

    /// `items` rendered (text, HTML, PNG, an app's own kind as the clipboard puts them; a URI list's local files
    /// also as `CF_HDROP`); null when none goes out.
    pub fn init(gpa: std.mem.Allocator, items: []const formats.Item) (error{ OutOfMemory, InvalidFormat })!?*Data {
        try clipboard.checkItems(items);
        const d = try gpa.create(Data);
        d.* = .{ .gpa = gpa };
        errdefer d.free();
        d.len = try clipboard.render(gpa, items, d.rendered[0..formats.max_items]);
        // Review: every buffer its own (a PNG's are the caller's): a target may keep the object past the drag.
        for (d.rendered[0..d.len]) |*r| if (!r.owned) {
            r.bytes = try gpa.dupe(u8, r.bytes);
            r.owned = true;
        };
        for (items) |it| if (std.ascii.eqlIgnoreCase(it.mime, "text/uri-list")) {
            if (try dragdrop.hdropOf(gpa, it.data)) |b| {
                d.rendered[d.len] = .{ .id = CF_HDROP, .bytes = b, .owned = true };
                d.len += 1;
            }
            break;
        };
        for (d.rendered[0..d.len], 0..) |r, i| d.fmts[i] = .{ .cf = @intCast(r.id) };
        if (d.len == 0) {
            d.free();
            return null;
        }
        return d;
    }

    fn free(d: *Data) void {
        clipboard.freeRendered(d.gpa, d.rendered[0..d.len]);
        d.gpa.destroy(d);
    }

    /// Lets go of the app's reference.
    pub fn release(d: *Data) void {
        _ = data_vt.Release(&d.iface);
    }

    fn find(d: *const Data, fe: *const FORMATETC) ?usize {
        if (fe.aspect != DVASPECT_CONTENT or fe.tymed & TYMED_HGLOBAL == 0) return null;
        for (d.fmts[0..d.len], 0..) |f, i| if (f.cf == fe.cf) return i;
        return null;
    }
};

const data_vt: DataVt = .{
    .QueryInterface = struct {
        fn f(p: *IDataObject, id: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
            if (same(id, iid_unknown) or same(id, iid_data)) {
                _ = Data.of(p).refs.fetchAdd(1, .monotonic);
                out.* = p;
                return S_OK;
            }
            out.* = null;
            return E_NOINTERFACE;
        }
    }.f,
    .AddRef = struct {
        fn f(p: *IDataObject) callconv(.winapi) u32 {
            return Data.of(p).refs.fetchAdd(1, .monotonic) + 1;
        }
    }.f,
    .Release = struct {
        fn f(p: *IDataObject) callconv(.winapi) u32 {
            const d = Data.of(p);
            const left = d.refs.fetchSub(1, .acq_rel) - 1;
            if (left == 0) d.free();
            return left;
        }
    }.f,
    .GetData = struct {
        fn f(p: *IDataObject, fe: *const FORMATETC, m: *STGMEDIUM) callconv(.winapi) HRESULT {
            const d = Data.of(p);
            const i = d.find(fe) orelse return DV_E_FORMATETC;
            const bytes = d.rendered[i].bytes;
            // Zeroed: the block may be bigger than asked, and the target reads all of it (as the clipboard's).
            const mem = w32.GlobalAlloc(w32.GMEM_MOVEABLE | w32.GMEM_ZEROINIT, @max(bytes.len, 1)) orelse return E_OUTOFMEMORY;
            const dst: [*]u8 = @ptrCast(w32.GlobalLock(mem) orelse {
                _ = w32.GlobalFree(mem);
                return E_OUTOFMEMORY;
            });
            @memcpy(dst[0..bytes.len], bytes);
            _ = w32.GlobalUnlock(mem);
            m.* = .{ .tymed = TYMED_HGLOBAL, .hglobal = mem, .release = null };
            return S_OK;
        }
    }.f,
    .GetDataHere = struct {
        fn f(_: *IDataObject, _: *const FORMATETC, _: *STGMEDIUM) callconv(.winapi) HRESULT {
            return E_NOTIMPL;
        }
    }.f,
    .QueryGetData = struct {
        fn f(p: *IDataObject, fe: *const FORMATETC) callconv(.winapi) HRESULT {
            return if (Data.of(p).find(fe) != null) S_OK else DV_E_FORMATETC;
        }
    }.f,
    .GetCanonicalFormatEtc = struct {
        fn f(_: *IDataObject, _: *const FORMATETC, out: *FORMATETC) callconv(.winapi) HRESULT {
            out.ptd = null;
            return E_NOTIMPL;
        }
    }.f,
    .SetData = struct {
        fn f(_: *IDataObject, _: *const FORMATETC, _: *STGMEDIUM, _: i32) callconv(.winapi) HRESULT {
            return E_NOTIMPL; // ponytail: the shell's drop descriptions aren't kept
        }
    }.f,
    .EnumFormatEtc = struct {
        fn f(p: *IDataObject, dir: u32, out: *?*anyopaque) callconv(.winapi) HRESULT {
            out.* = null;
            if (dir != DATADIR_GET) return E_NOTIMPL;
            const d = Data.of(p);
            return SHCreateStdEnumFmtEtc(@intCast(d.len), &d.fmts, out);
        }
    }.f,
    .DAdvise = struct {
        fn f(_: *IDataObject, _: *const FORMATETC, _: u32, _: ?*anyopaque, _: *u32) callconv(.winapi) HRESULT {
            return OLE_E_ADVISENOTSUPPORTED;
        }
    }.f,
    .DUnadvise = struct {
        fn f(_: *IDataObject, _: u32) callconv(.winapi) HRESULT {
            return OLE_E_ADVISENOTSUPPORTED;
        }
    }.f,
    .EnumDAdvise = struct {
        fn f(_: *IDataObject, out: *?*anyopaque) callconv(.winapi) HRESULT {
            out.* = null;
            return OLE_E_ADVISENOTSUPPORTED;
        }
    }.f,
};

/// The drop source: the drag goes on while the left button is held, Escape cancels it.
const source_vt: SourceVt = .{
    .QueryInterface = struct {
        fn f(p: *ISource, id: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
            if (same(id, iid_unknown) or same(id, iid_drop_source)) {
                out.* = p;
                return S_OK;
            }
            out.* = null;
            return E_NOINTERFACE;
        }
    }.f,
    // Lives on `drag`'s stack, through `DoDragDrop` alone: not counted.
    .AddRef = struct {
        fn f(_: *ISource) callconv(.winapi) u32 {
            return 1;
        }
    }.f,
    .Release = struct {
        fn f(_: *ISource) callconv(.winapi) u32 {
            return 1;
        }
    }.f,
    .QueryContinueDrag = struct {
        fn f(_: *ISource, escape: i32, keys: u32) callconv(.winapi) HRESULT {
            return continueDrag(escape != 0, keys);
        }
    }.f,
    .GiveFeedback = struct {
        fn f(_: *ISource, _: u32) callconv(.winapi) HRESULT {
            return DRAGDROP_S_USEDEFAULTCURSORS;
        }
    }.f,
};

/// `QueryContinueDrag`'s answer: Escape cancels, the left button let go drops, else on.
pub fn continueDrag(escape: bool, keys: u32) HRESULT {
    if (escape) return DRAGDROP_S_CANCEL;
    if (keys & MK_LBUTTON == 0) return DRAGDROP_S_DROP;
    return S_OK;
}

/// How a drag out ended.
pub const End = enum { cancelled, copy, move };

/// The effects a drag out allows: copy, move (an ask is a copy, as Windows has no menu of its own for it).
pub fn allowed(copy: bool, move: bool, ask: bool) u32 {
    var e: u32 = 0;
    if (copy or ask) e |= effect_copy;
    if (move) e |= effect_move;
    return e;
}

/// `DoDragDrop`'s result as an end: dropped with a move or copy, else cancelled.
pub fn endOf(r: HRESULT, effect: u32) End {
    if (r != DRAGDROP_S_DROP) return .cancelled;
    if (effect & effect_move != 0) return .move;
    if (effect & effect_copy != 0) return .copy;
    return .cancelled;
}

/// Runs the drag out until it's dropped or cancelled (modal: Windows' loop runs meanwhile).
pub fn drag(d: *Data, ok: u32) End {
    if (!oleReady()) return .cancelled;
    var src: ISource = .{ .vt = &source_vt };
    var effect: u32 = effect_none;
    outgoing = true;
    defer outgoing = false;
    const r = DoDragDrop(&d.iface, &src, ok, &effect);
    return endOf(r, effect);
}

const testing = std.testing;

test "#1057: a drag out's data object holds its formats; another app's view of it reads them back" {
    const items = [_]formats.Item{
        .{ .mime = "text/plain;charset=utf-8", .data = "héllo\nworld" },
        .{ .mime = "text/uri-list", .data = "file:///C:/Users/ada/a%20b.txt\r\n" },
    };
    const d = (try Data.init(testing.allocator, &items)).?;
    defer d.release();
    const o = offers(&d.iface);
    try testing.expect(o.text and o.uris and !o.png);
    const text = (try read(testing.allocator, &d.iface, .text)).?;
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("héllo\nworld", text);
    const uris = (try read(testing.allocator, &d.iface, .uris)).?;
    defer testing.allocator.free(uris);
    try testing.expectEqualStrings("file:///C:/Users/ada/a%20b.txt\r\n", uris);
    try testing.expectEqual(@as(?[]u8, null), try read(testing.allocator, &d.iface, .png));
    // Counted: a target keeping it past the drop.
    _ = d.iface.vt.AddRef(&d.iface);
    _ = d.iface.vt.Release(&d.iface);
}

test "#1057 review: a drag out's data owns its bytes: the payload freed, a target still reads it" {
    const png = try testing.allocator.dupe(u8, "\x89PNG\r\n\x1a\nfake");
    const d = (try Data.init(testing.allocator, &.{.{ .mime = "image/png", .data = png }})).?;
    defer d.release();
    @memset(png, 0);
    testing.allocator.free(png);
    const got = (try read(testing.allocator, &d.iface, .png)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\x89PNG\r\n\x1a\nfake", got);
}

test "#1057: a drop source drops on the release, cancels on Escape; ends from DoDragDrop's answer" {
    try testing.expectEqual(S_OK, continueDrag(false, MK_LBUTTON));
    try testing.expectEqual(DRAGDROP_S_DROP, continueDrag(false, 0));
    try testing.expectEqual(DRAGDROP_S_CANCEL, continueDrag(true, MK_LBUTTON));
    try testing.expectEqual(End.move, endOf(DRAGDROP_S_DROP, effect_move));
    try testing.expectEqual(End.copy, endOf(DRAGDROP_S_DROP, effect_copy));
    try testing.expectEqual(End.cancelled, endOf(DRAGDROP_S_DROP, effect_none));
    try testing.expectEqual(End.cancelled, endOf(DRAGDROP_S_CANCEL, effect_copy));
    try testing.expectEqual(effect_copy, allowed(true, false, false));
    try testing.expectEqual(effect_copy | effect_move, allowed(false, true, true));
}

test "#1057: nothing that goes out, no data object; out of memory leaves nothing" {
    try testing.expectEqual(@as(?*Data, null), try Data.init(testing.allocator, &.{}));
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const d = (try Data.init(gpa, &.{ .{ .mime = "text/plain", .data = "x" }, .{ .mime = "text/uri-list", .data = "file:///C:/a\r\n" } })) orelse return;
            d.release();
        }
    }.run, .{});
}
