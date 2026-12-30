// SPDX-License-Identifier: MIT

//! #331: a window's semantic tree as a UI Automation provider (Windows only): what Narrator, NVDA and
//! Accessibility Insights read. A window answers `WM_GETOBJECT` for `UiaRootObjectId` with its `Provider`'s root
//! element, a fragment root over the client area hosted by the window's own provider (`UiaHostProviderFromHwnd`);
//! each node is an element under it, a COM object written by hand as its vtables (`IRawElementProviderSimple`,
//! `IRawElementProviderFragment`, and the patterns `uia.patternsOf` gives: Invoke, Toggle, Value, RangeValue).
//!
//! Every call comes on the window's thread (`ProviderOptions_UseComThreading` in a single-threaded apartment:
//! UI Automation's calls are marshalled through the message loop `wait` runs), so the provider reads the last
//! frame's tree (`update`) without a lock. What a screen reader asks done (a press, the focus, a value) is a
//! `uia.Request` the frame loop takes (`takeRequests`) and does through the app's input. After each frame its
//! changes are raised as events while clients listen: the focus, names, values, toggle states, range values,
//! enabled, and the root's children invalidated when the tree's shape changed.
//!
//! An element names its node by key (`uia.Snapshot`); one whose node is gone answers
//! `UIA_E_ELEMENTNOTAVAILABLE`, and so does every element once the window closes (`close`).
//!
//! ponytail: no Text, Selection, ExpandCollapse or Grid patterns yet (#1080); text values can't be set.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-providersoverview,
//! https://learn.microsoft.com/en-us/windows/win32/api/uiautomationcore/nn-uiautomationcore-irawelementprovidersimple,
//! https://learn.microsoft.com/en-us/windows/win32/api/uiautomationcore/nn-uiautomationcore-irawelementproviderfragment,
//! https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-howto-expose-serverside-uiautomation-provider

const std = @import("std");
const w32 = @import("api.zig");
const uia = @import("uia.zig");
const clipboard = @import("clipboard.zig");
const semantics = @import("../../core/semantics.zig");

const log = std.log.scoped(.win32);

pub const HRESULT = i32;
const S_OK: HRESULT = 0;
fn hr(comptime v: u32) HRESULT {
    return @bitCast(v);
}
const E_NOINTERFACE = hr(0x80004002);
const E_POINTER = hr(0x80004003);
const E_INVALIDARG = hr(0x80070057);
const E_OUTOFMEMORY = hr(0x8007000E);
const UIA_E_ELEMENTNOTENABLED = hr(0x80040200);
const UIA_E_ELEMENTNOTAVAILABLE = hr(0x80040201);
const UIA_E_INVALIDOPERATION = hr(0x80131509);

/// `WM_GETOBJECT`'s object id for a UI Automation provider.
pub const root_object_id: i32 = -25;

const provider_options: i32 = 0x2 | 0x20; // ServerSideProvider | UseComThreading

const GUID = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const iid_unknown: GUID = .{ .a = 0, .b = 0, .c = 0, .d = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };
const iid_simple: GUID = .{ .a = 0xd6dd68d1, .b = 0x86fd, .c = 0x4332, .d = .{ 0x86, 0x66, 0x9a, 0xbe, 0xde, 0xa2, 0xd2, 0x4c } };
const iid_fragment: GUID = .{ .a = 0xf7063da8, .b = 0x8359, .c = 0x439c, .d = .{ 0x92, 0x97, 0xbb, 0xc5, 0x29, 0x9a, 0x7d, 0x87 } };
const iid_root: GUID = .{ .a = 0x620ce2a5, .b = 0xab8f, .c = 0x40a9, .d = .{ 0x86, 0xcb, 0xde, 0x3c, 0x75, 0x59, 0x9b, 0x58 } };
const iid_invoke: GUID = .{ .a = 0x54fcb24b, .b = 0xe18e, .c = 0x47a2, .d = .{ 0xb4, 0xd3, 0xec, 0xcb, 0xe7, 0x75, 0x99, 0xa2 } };
const iid_toggle: GUID = .{ .a = 0x56d00bd0, .b = 0xc4f4, .c = 0x433c, .d = .{ 0xa8, 0x36, 0x1a, 0x52, 0xa5, 0x7e, 0x08, 0x92 } };
const iid_value: GUID = .{ .a = 0xc7935180, .b = 0x6fb3, .c = 0x4201, .d = .{ 0xb1, 0x74, 0x7d, 0xf7, 0x3a, 0xdb, 0xf6, 0x4a } };
const iid_range: GUID = .{ .a = 0x36dc7aef, .b = 0x33e6, .c = 0x4691, .d = .{ 0xaf, 0xe1, 0x2b, 0xe7, 0x27, 0x4b, 0x3d, 0x33 } };

fn same(a: *const GUID, b: GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(&b));
}

// Pattern, property and event ids (UIAutomationClient.h).
const pattern_invoke = 10000;
const pattern_value = 10002;
const pattern_range = 10003;
const pattern_toggle = 10015;
const prop_bounding = 30001;
const prop_process_id = 30002;
const prop_control_type = 30003;
const prop_name = 30005;
const prop_accelerator = 30006;
const prop_has_focus = 30008;
const prop_focusable = 30009;
const prop_enabled = 30010;
const prop_automation_id = 30011;
const prop_help_text = 30013;
const prop_control_element = 30016;
const prop_content_element = 30017;
const prop_password = 30019;
const prop_offscreen = 30022;
const prop_framework = 30024;
const prop_required = 30025;
const prop_item_status = 30026;
const prop_value_value = 30045;
const prop_range_value = 30047;
const prop_toggle_state = 30086;
const prop_data_valid = 30103;
const prop_heading_level = 30173;
const event_focus = 20005;
const structure_children_invalidated = 2;
const heading_level1 = 80051;

const VT_EMPTY: u16 = 0;
const VT_I4: u16 = 3;
const VT_R8: u16 = 5;
const VT_BSTR: u16 = 8;
const VT_BOOL: u16 = 11;

/// A COM `VARIANT`: a type tag and its value.
const VARIANT = extern struct {
    vt: u16 = VT_EMPTY,
    r1: u16 = 0,
    r2: u16 = 0,
    r3: u16 = 0,
    v: extern union { i: i32, d: f64, b: i16, p: ?*anyopaque, pad: [2]usize } = .{ .pad = .{ 0, 0 } },
};
const UiaRect = extern struct { left: f64, top: f64, width: f64, height: f64 };
const SAFEARRAY = opaque {};

extern "uiautomationcore" fn UiaReturnRawElementProvider(hwnd: w32.HWND, wparam: w32.WPARAM, lparam: w32.LPARAM, el: ?*ISimple) callconv(.winapi) w32.LRESULT;
extern "uiautomationcore" fn UiaHostProviderFromHwnd(hwnd: w32.HWND, out: *?*anyopaque) callconv(.winapi) HRESULT;
extern "uiautomationcore" fn UiaRaiseAutomationEvent(el: *ISimple, id: i32) callconv(.winapi) HRESULT;
extern "uiautomationcore" fn UiaRaiseAutomationPropertyChangedEvent(el: *ISimple, id: i32, old: VARIANT, new: VARIANT) callconv(.winapi) HRESULT;
extern "uiautomationcore" fn UiaRaiseStructureChangedEvent(el: *ISimple, kind: i32, runtime_id: ?[*]i32, len: i32) callconv(.winapi) HRESULT;
extern "uiautomationcore" fn UiaClientsAreListening() callconv(.winapi) w32.BOOL;
extern "uiautomationcore" fn UiaDisconnectProvider(el: *ISimple) callconv(.winapi) HRESULT;
extern "oleaut32" fn SysAllocStringLen(s: ?[*]const u16, len: u32) callconv(.winapi) ?[*:0]u16;
extern "oleaut32" fn SysFreeString(s: ?[*:0]u16) callconv(.winapi) void;
extern "oleaut32" fn SafeArrayCreateVector(vt: u16, lbound: i32, n: u32) callconv(.winapi) ?*SAFEARRAY;
extern "oleaut32" fn SafeArrayPutElement(a: *SAFEARRAY, index: *const i32, v: *const anyopaque) callconv(.winapi) HRESULT;
extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) HRESULT;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

fn Iface(comptime Vt: type) type {
    return extern struct { vt: *const Vt };
}

const ISimple = Iface(SimpleVt);
const SimpleVt = extern struct {
    QueryInterface: *const fn (*ISimple, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*ISimple) callconv(.winapi) u32,
    Release: *const fn (*ISimple) callconv(.winapi) u32,
    get_ProviderOptions: *const fn (*ISimple, *i32) callconv(.winapi) HRESULT,
    GetPatternProvider: *const fn (*ISimple, i32, *?*anyopaque) callconv(.winapi) HRESULT,
    GetPropertyValue: *const fn (*ISimple, i32, *VARIANT) callconv(.winapi) HRESULT,
    get_HostRawElementProvider: *const fn (*ISimple, *?*anyopaque) callconv(.winapi) HRESULT,
};
const IFragment = Iface(FragmentVt);
const FragmentVt = extern struct {
    QueryInterface: *const fn (*IFragment, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IFragment) callconv(.winapi) u32,
    Release: *const fn (*IFragment) callconv(.winapi) u32,
    Navigate: *const fn (*IFragment, i32, *?*anyopaque) callconv(.winapi) HRESULT,
    GetRuntimeId: *const fn (*IFragment, *?*SAFEARRAY) callconv(.winapi) HRESULT,
    get_BoundingRectangle: *const fn (*IFragment, *UiaRect) callconv(.winapi) HRESULT,
    GetEmbeddedFragmentRoots: *const fn (*IFragment, *?*SAFEARRAY) callconv(.winapi) HRESULT,
    SetFocus: *const fn (*IFragment) callconv(.winapi) HRESULT,
    get_FragmentRoot: *const fn (*IFragment, *?*anyopaque) callconv(.winapi) HRESULT,
};
const IRoot = Iface(RootVt);
const RootVt = extern struct {
    QueryInterface: *const fn (*IRoot, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IRoot) callconv(.winapi) u32,
    Release: *const fn (*IRoot) callconv(.winapi) u32,
    ElementProviderFromPoint: *const fn (*IRoot, f64, f64, *?*anyopaque) callconv(.winapi) HRESULT,
    GetFocus: *const fn (*IRoot, *?*anyopaque) callconv(.winapi) HRESULT,
};
const IInvoke = Iface(InvokeVt);
const InvokeVt = extern struct {
    QueryInterface: *const fn (*IInvoke, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IInvoke) callconv(.winapi) u32,
    Release: *const fn (*IInvoke) callconv(.winapi) u32,
    Invoke: *const fn (*IInvoke) callconv(.winapi) HRESULT,
};
const IToggle = Iface(ToggleVt);
const ToggleVt = extern struct {
    QueryInterface: *const fn (*IToggle, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IToggle) callconv(.winapi) u32,
    Release: *const fn (*IToggle) callconv(.winapi) u32,
    Toggle: *const fn (*IToggle) callconv(.winapi) HRESULT,
    get_ToggleState: *const fn (*IToggle, *i32) callconv(.winapi) HRESULT,
};
const IValue = Iface(ValueVt);
const ValueVt = extern struct {
    QueryInterface: *const fn (*IValue, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IValue) callconv(.winapi) u32,
    Release: *const fn (*IValue) callconv(.winapi) u32,
    SetValue: *const fn (*IValue, ?[*:0]const u16) callconv(.winapi) HRESULT,
    get_Value: *const fn (*IValue, *?[*:0]u16) callconv(.winapi) HRESULT,
    get_IsReadOnly: *const fn (*IValue, *w32.BOOL) callconv(.winapi) HRESULT,
};
const IRange = Iface(RangeVt);
const RangeVt = extern struct {
    QueryInterface: *const fn (*IRange, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IRange) callconv(.winapi) u32,
    Release: *const fn (*IRange) callconv(.winapi) u32,
    SetValue: *const fn (*IRange, f64) callconv(.winapi) HRESULT,
    get_Value: *const fn (*IRange, *f64) callconv(.winapi) HRESULT,
    get_IsReadOnly: *const fn (*IRange, *w32.BOOL) callconv(.winapi) HRESULT,
    get_Maximum: *const fn (*IRange, *f64) callconv(.winapi) HRESULT,
    get_Minimum: *const fn (*IRange, *f64) callconv(.winapi) HRESULT,
    get_LargeChange: *const fn (*IRange, *f64) callconv(.winapi) HRESULT,
    get_SmallChange: *const fn (*IRange, *f64) callconv(.winapi) HRESULT,
};

/// Elements outlive the window when a client still holds them: their memory isn't the window's.
const heap = std.heap.smp_allocator;

/// One element: every interface it may give, its count, and the node it names (key 0: the root).
const Element = struct {
    simple: ISimple = .{ .vt = &simple_vt },
    fragment: IFragment = .{ .vt = &fragment_vt },
    root: IRoot = .{ .vt = &root_vt },
    invoke: IInvoke = .{ .vt = &invoke_vt },
    toggle: IToggle = .{ .vt = &toggle_vt },
    value: IValue = .{ .vt = &value_vt },
    range: IRange = .{ .vt = &range_vt },
    refs: std.atomic.Value(u32) = .init(1),
    /// Null once the window closed: every call `UIA_E_ELEMENTNOTAVAILABLE`.
    provider: ?*Provider,
    key: u64,

    fn addRef(e: *Element) u32 {
        return e.refs.fetchAdd(1, .monotonic) + 1;
    }

    fn release(e: *Element) u32 {
        const left = e.refs.fetchSub(1, .acq_rel) - 1;
        if (left == 0) {
            if (e.provider) |p| _ = p.elements.remove(e.key);
            heap.destroy(e);
        }
        return left;
    }

    fn query(e: *Element, iid: *const GUID, out: *?*anyopaque) HRESULT {
        out.* = null;
        const pats = e.patterns();
        if (same(iid, iid_unknown) or same(iid, iid_simple)) {
            out.* = &e.simple;
        } else if (same(iid, iid_fragment)) {
            out.* = &e.fragment;
        } else if (same(iid, iid_root) and e.key == 0) {
            out.* = &e.root;
        } else if (same(iid, iid_invoke) and pats.invoke) {
            out.* = &e.invoke;
        } else if (same(iid, iid_toggle) and pats.toggle) {
            out.* = &e.toggle;
        } else if (same(iid, iid_value) and pats.value) {
            out.* = &e.value;
        } else if (same(iid, iid_range) and pats.range) {
            out.* = &e.range;
        } else return E_NOINTERFACE;
        _ = e.addRef();
        return S_OK;
    }

    /// Its node in the last frame's tree; null for the root or a node gone.
    fn node(e: *const Element) ?*const semantics.Node {
        const p = e.provider orelse return null;
        const i = p.snap.find(e.key) orelse return null;
        return &p.snap.nodes[i];
    }

    fn patterns(e: *const Element) uia.Patterns {
        return if (e.node()) |n| uia.patternsOf(n) else .{};
    }

    /// Its provider and node, or why there's none: the window closed, the node gone.
    fn live(e: *const Element) error{Gone}!struct { *Provider, ?u32 } {
        const p = e.provider orelse return error.Gone;
        if (e.key == 0) return .{ p, null };
        return .{ p, p.snap.find(e.key) orelse return error.Gone };
    }
};

fn ofSimple(s: *ISimple) *Element {
    return @fieldParentPtr("simple", s);
}
fn ofFragment(s: *IFragment) *Element {
    return @fieldParentPtr("fragment", s);
}
fn ofRoot(s: *IRoot) *Element {
    return @fieldParentPtr("root", s);
}
fn ofInvoke(s: *IInvoke) *Element {
    return @fieldParentPtr("invoke", s);
}
fn ofToggle(s: *IToggle) *Element {
    return @fieldParentPtr("toggle", s);
}
fn ofValue(s: *IValue) *Element {
    return @fieldParentPtr("value", s);
}
fn ofRange(s: *IRange) *Element {
    return @fieldParentPtr("range", s);
}

/// The IUnknown part of an interface of `Element`, `of` taking it to the element.
fn unknownOf(comptime T: type, comptime of: fn (*T) *Element) type {
    return struct {
        fn qi(s: *T, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
            return of(s).query(iid, out);
        }
        fn add(s: *T) callconv(.winapi) u32 {
            return of(s).addRef();
        }
        fn rel(s: *T) callconv(.winapi) u32 {
            return of(s).release();
        }
    };
}

/// A BSTR of UTF-8 text (bad bytes U+FFFD); null when out of memory.
fn bstr(text: []const u8) ?[*:0]u16 {
    var buf: [512]u16 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(std.mem.sliceAsBytes(&buf));
    // Review of #331: line endings as they are (the clipboard's own CR LF isn't UI Automation's).
    const wide = uia.wide(fba.allocator(), text) catch uia.wide(heap, text) catch return null;
    defer if (wide.ptr != &buf) heap.free(wide);
    return SysAllocStringLen(wide.ptr, @intCast(wide.len));
}

fn boolOf(b: bool) VARIANT {
    return .{ .vt = VT_BOOL, .v = .{ .b = if (b) -1 else 0 } };
}
fn intOf(i: i32) VARIANT {
    return .{ .vt = VT_I4, .v = .{ .i = i } };
}
fn realOf(d: f64) VARIANT {
    return .{ .vt = VT_R8, .v = .{ .d = d } };
}
fn textOf(text: []const u8) VARIANT {
    const s = bstr(text) orelse return .{};
    return .{ .vt = VT_BSTR, .v = .{ .p = s } };
}
fn clear(v: *VARIANT) void {
    if (v.vt == VT_BSTR) SysFreeString(@ptrCast(@alignCast(v.v.p)));
    v.* = .{};
}

const simple_vt: SimpleVt = blk: {
    const u = unknownOf(ISimple, ofSimple);
    break :blk .{ .QueryInterface = u.qi, .AddRef = u.add, .Release = u.rel, .get_ProviderOptions = simpleOptions, .GetPatternProvider = simplePattern, .GetPropertyValue = simpleProperty, .get_HostRawElementProvider = simpleHost };
};

fn simpleOptions(_: *ISimple, out: *i32) callconv(.winapi) HRESULT {
    out.* = provider_options;
    return S_OK;
}

fn simplePattern(s: *ISimple, id: i32, out: *?*anyopaque) callconv(.winapi) HRESULT {
    out.* = null;
    const e = ofSimple(s);
    _ = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    const pats = e.patterns();
    const iface: ?*anyopaque = switch (id) {
        pattern_invoke => if (pats.invoke) &e.invoke else null,
        pattern_toggle => if (pats.toggle) &e.toggle else null,
        pattern_value => if (pats.value) &e.value else null,
        pattern_range => if (pats.range) &e.range else null,
        else => null,
    };
    if (iface) |i| {
        _ = e.addRef();
        out.* = i;
    }
    return S_OK;
}

fn simpleProperty(s: *ISimple, id: i32, out: *VARIANT) callconv(.winapi) HRESULT {
    out.* = .{};
    const e = ofSimple(s);
    const p, const at = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    const i = at orelse {
        // The root: the client area, under the window's own element (its title, its type).
        out.* = switch (id) {
            prop_name => textOf(p.snap.title),
            prop_framework => textOf("zui"),
            prop_process_id => intOf(@bitCast(GetCurrentProcessId())),
            else => .{},
        };
        return S_OK;
    };
    const n = &p.snap.nodes[i];
    var id_buf: [16]u8 = undefined;
    out.* = switch (id) {
        prop_control_type => intOf(@backingInt(uia.controlTypeOf(n.role))),
        prop_name => textOf(uia.nameOf(n)),
        prop_help_text => if (n.description.len > 0) textOf(n.description) else .{},
        prop_accelerator => if (n.shortcut.len > 0) textOf(n.shortcut) else .{},
        prop_automation_id => if (n.id != .none) textOf(std.fmt.bufPrint(&id_buf, "{x:0>16}", .{@backingInt(n.id)}) catch unreachable) else .{},
        prop_enabled => boolOf(!n.state.disabled),
        prop_has_focus => boolOf(n.state.focused and p.active),
        prop_focusable => boolOf(n.state.takes_focus or n.state.focused),
        prop_offscreen => boolOf(n.state.clipped),
        prop_password => boolOf(n.role == .password_input),
        prop_required => boolOf(n.state.required),
        prop_data_valid => boolOf(!n.state.invalid),
        prop_item_status => if (n.state.busy) textOf("Busy") else .{},
        prop_control_element, prop_content_element => boolOf(true),
        prop_framework => textOf("zui"),
        prop_process_id => intOf(@bitCast(GetCurrentProcessId())),
        prop_heading_level => if (n.role == .heading and n.level >= 1 and n.level <= 9) intOf(heading_level1 + @as(i32, n.level) - 1) else .{},
        else => .{},
    };
    return S_OK;
}

fn simpleHost(s: *ISimple, out: *?*anyopaque) callconv(.winapi) HRESULT {
    out.* = null;
    const e = ofSimple(s);
    const p, const at = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    if (at != null) return S_OK;
    return UiaHostProviderFromHwnd(p.hwnd, out);
}

const fragment_vt: FragmentVt = blk: {
    const u = unknownOf(IFragment, ofFragment);
    break :blk .{ .QueryInterface = u.qi, .AddRef = u.add, .Release = u.rel, .Navigate = fragmentNavigate, .GetRuntimeId = fragmentRuntimeId, .get_BoundingRectangle = fragmentBounds, .GetEmbeddedFragmentRoots = fragmentEmbedded, .SetFocus = fragmentFocus, .get_FragmentRoot = fragmentRoot };
};

/// `out` the element for node `i` (null: none) as the `IRawElementProviderFragment` Navigate,
/// ElementProviderFromPoint and GetFocus return (review of #331), one reference the caller's.
fn give(p: *Provider, i: ?u32, out: *?*anyopaque) HRESULT {
    const at = i orelse return S_OK;
    const e = p.elementFor(p.snap.keys[at]) catch return E_OUTOFMEMORY;
    out.* = &e.fragment;
    return S_OK;
}

fn fragmentNavigate(s: *IFragment, dir: i32, out: *?*anyopaque) callconv(.winapi) HRESULT {
    out.* = null;
    const e = ofFragment(s);
    const p, const at = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    const snap = &p.snap;
    const i = at orelse return switch (dir) {
        3 => give(p, snap.first_top, out),
        4 => give(p, snap.last_top, out),
        else => S_OK, // the root's parent and siblings are the window's own
    };
    return switch (dir) {
        0 => if (snap.nodes[i].parent) |parent| give(p, parent, out) else blk: {
            _ = p.root.addRef();
            out.* = &p.root.fragment;
            break :blk S_OK;
        },
        1 => give(p, snap.next[i], out),
        2 => give(p, snap.prev[i], out),
        3 => give(p, snap.first_child[i], out),
        4 => give(p, snap.last_child[i], out),
        else => E_INVALIDARG,
    };
}

fn fragmentRuntimeId(s: *IFragment, out: *?*SAFEARRAY) callconv(.winapi) HRESULT {
    out.* = null;
    const e = ofFragment(s);
    _, const at = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    if (at == null) return S_OK; // the root's id is the window's
    const parts = [3]i32{ 3, @bitCast(@as(u32, @truncate(e.key))), @bitCast(@as(u32, @truncate(e.key >> 32))) }; // UiaAppendRuntimeId
    const a = SafeArrayCreateVector(VT_I4, 0, parts.len) orelse return E_OUTOFMEMORY;
    for (parts, 0..) |v, k| {
        const index: i32 = @intCast(k);
        _ = SafeArrayPutElement(a, &index, &v);
    }
    out.* = a;
    return S_OK;
}

fn fragmentBounds(s: *IFragment, out: *UiaRect) callconv(.winapi) HRESULT {
    out.* = .{ .left = 0, .top = 0, .width = 0, .height = 0 };
    const e = ofFragment(s);
    const p, const at = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    const i = at orelse return S_OK; // the root: the window's
    const n = &p.snap.nodes[i];
    if (n.state.clipped) return S_OK;
    var o: w32.POINT = .{};
    _ = w32.ClientToScreen(p.hwnd, &o);
    const r = n.shown orelse n.bounds;
    out.* = .{ .left = @as(f64, @floatFromInt(o.x)) + r.x, .top = @as(f64, @floatFromInt(o.y)) + r.y, .width = r.w, .height = r.h };
    return S_OK;
}

fn fragmentEmbedded(_: *IFragment, out: *?*SAFEARRAY) callconv(.winapi) HRESULT {
    out.* = null;
    return S_OK;
}

fn fragmentFocus(s: *IFragment) callconv(.winapi) HRESULT {
    const e = ofFragment(s);
    const p, const at = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    const i = at orelse return S_OK;
    const n = &p.snap.nodes[i];
    if (n.state.disabled) return UIA_E_ELEMENTNOTENABLED;
    if (n.id == .none) return UIA_E_INVALIDOPERATION;
    return p.ask(.{ .focus = n.id });
}

fn fragmentRoot(s: *IFragment, out: *?*anyopaque) callconv(.winapi) HRESULT {
    out.* = null;
    const e = ofFragment(s);
    const p, _ = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    _ = p.root.addRef();
    out.* = &p.root.root;
    return S_OK;
}

const root_vt: RootVt = blk: {
    const u = unknownOf(IRoot, ofRoot);
    break :blk .{ .QueryInterface = u.qi, .AddRef = u.add, .Release = u.rel, .ElementProviderFromPoint = rootAt, .GetFocus = rootFocus };
};

fn rootAt(s: *IRoot, x: f64, y: f64, out: *?*anyopaque) callconv(.winapi) HRESULT {
    out.* = null;
    const p, _ = ofRoot(s).live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    var o: w32.POINT = .{};
    _ = w32.ClientToScreen(p.hwnd, &o);
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return E_INVALIDARG;
    return give(p, p.snap.at(@floatCast(x - @as(f64, @floatFromInt(o.x))), @floatCast(y - @as(f64, @floatFromInt(o.y)))), out);
}

fn rootFocus(s: *IRoot, out: *?*anyopaque) callconv(.winapi) HRESULT {
    out.* = null;
    const p, _ = ofRoot(s).live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    return give(p, if (p.active) p.snap.focused() else null, out);
}

const invoke_vt: InvokeVt = blk: {
    const u = unknownOf(IInvoke, ofInvoke);
    break :blk .{ .QueryInterface = u.qi, .AddRef = u.add, .Release = u.rel, .Invoke = invokeInvoke };
};

/// A press of the element's node, as a click at its middle.
fn press(e: *Element) HRESULT {
    const p, const at = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    const i = at orelse return UIA_E_INVALIDOPERATION;
    if (p.snap.nodes[i].state.disabled) return UIA_E_ELEMENTNOTENABLED;
    // Covered, clipped, or no point on the window: a click would land on something else.
    return p.ask(uia.pressOf(&p.snap, i) orelse return UIA_E_INVALIDOPERATION);
}

fn invokeInvoke(s: *IInvoke) callconv(.winapi) HRESULT {
    return press(ofInvoke(s));
}

const toggle_vt: ToggleVt = blk: {
    const u = unknownOf(IToggle, ofToggle);
    break :blk .{ .QueryInterface = u.qi, .AddRef = u.add, .Release = u.rel, .Toggle = toggleToggle, .get_ToggleState = toggleState };
};

fn toggleToggle(s: *IToggle) callconv(.winapi) HRESULT {
    return press(ofToggle(s));
}

fn toggleState(s: *IToggle, out: *i32) callconv(.winapi) HRESULT {
    out.* = 0;
    const n = ofToggle(s).node() orelse return UIA_E_ELEMENTNOTAVAILABLE;
    out.* = @intFromBool(uia.isOn(n)); // ToggleState_Off 0, On 1
    return S_OK;
}

const value_vt: ValueVt = blk: {
    const u = unknownOf(IValue, ofValue);
    break :blk .{ .QueryInterface = u.qi, .AddRef = u.add, .Release = u.rel, .SetValue = valueSet, .get_Value = valueGet, .get_IsReadOnly = valueReadOnly };
};

fn valueSet(s: *IValue, _: ?[*:0]const u16) callconv(.winapi) HRESULT {
    const n = ofValue(s).node() orelse return UIA_E_ELEMENTNOTAVAILABLE;
    if (n.state.disabled) return UIA_E_ELEMENTNOTENABLED;
    return UIA_E_INVALIDOPERATION; // uia.valueReadOnly
}

fn valueGet(s: *IValue, out: *?[*:0]u16) callconv(.winapi) HRESULT {
    out.* = null;
    const n = ofValue(s).node() orelse return UIA_E_ELEMENTNOTAVAILABLE;
    out.* = bstr(n.value) orelse return E_OUTOFMEMORY;
    return S_OK;
}

fn valueReadOnly(s: *IValue, out: *w32.BOOL) callconv(.winapi) HRESULT {
    out.* = 1;
    const n = ofValue(s).node() orelse return UIA_E_ELEMENTNOTAVAILABLE;
    out.* = @intFromBool(uia.valueReadOnly(n));
    return S_OK;
}

const range_vt: RangeVt = blk: {
    const u = unknownOf(IRange, ofRange);
    break :blk .{ .QueryInterface = u.qi, .AddRef = u.add, .Release = u.rel, .SetValue = rangeSet, .get_Value = rangeValue, .get_IsReadOnly = rangeReadOnly, .get_Maximum = rangeMax, .get_Minimum = rangeMin, .get_LargeChange = rangeLarge, .get_SmallChange = rangeSmall };
};

fn rangeOf(s: *IRange) ?semantics.Range {
    const n = ofRange(s).node() orelse return null;
    return n.range;
}

fn rangeSet(s: *IRange, to: f64) callconv(.winapi) HRESULT {
    const e = ofRange(s);
    const p, const at = e.live() catch return UIA_E_ELEMENTNOTAVAILABLE;
    const n = &p.snap.nodes[at orelse return UIA_E_INVALIDOPERATION];
    const r = n.range orelse return UIA_E_INVALIDOPERATION;
    if (uia.rangeReadOnly(n)) return UIA_E_ELEMENTNOTENABLED;
    if (!std.math.isFinite(to) or to < r.min or to > r.max) return E_INVALIDARG;
    if (n.id == .none) return UIA_E_INVALIDOPERATION;
    return p.ask(.{ .value = .{ .id = n.id, .to = to } });
}

fn rangeGet(s: *IRange, out: *f64, comptime part: enum { value, min, max, large, small }) HRESULT {
    out.* = 0;
    const r = rangeOf(s) orelse return UIA_E_ELEMENTNOTAVAILABLE;
    const span = r.max - r.min;
    out.* = switch (part) {
        .value => r.value,
        .min => r.min,
        .max => r.max,
        .large => if (r.step > 0) @min(r.step * 10, span) else span / 10,
        .small => if (r.step > 0) r.step else span / 100,
    };
    return S_OK;
}
fn rangeValue(s: *IRange, out: *f64) callconv(.winapi) HRESULT {
    return rangeGet(s, out, .value);
}
fn rangeMax(s: *IRange, out: *f64) callconv(.winapi) HRESULT {
    return rangeGet(s, out, .max);
}
fn rangeMin(s: *IRange, out: *f64) callconv(.winapi) HRESULT {
    return rangeGet(s, out, .min);
}
fn rangeLarge(s: *IRange, out: *f64) callconv(.winapi) HRESULT {
    return rangeGet(s, out, .large);
}
fn rangeSmall(s: *IRange, out: *f64) callconv(.winapi) HRESULT {
    return rangeGet(s, out, .small);
}
fn rangeReadOnly(s: *IRange, out: *w32.BOOL) callconv(.winapi) HRESULT {
    out.* = 1;
    const n = ofRange(s).node() orelse return UIA_E_ELEMENTNOTAVAILABLE;
    out.* = @intFromBool(uia.rangeReadOnly(n));
    return S_OK;
}

/// At most this many requests wait for the frame loop; past it they're refused.
pub const max_requests = 32;

/// A window's provider: the last frame's tree, its elements, what screen readers asked.
pub const Provider = struct {
    gpa: std.mem.Allocator,
    hwnd: w32.HWND,
    /// The last frame's tree, and the one before it (for what changed).
    snap: uia.Snapshot,
    old: uia.Snapshot,
    root: *Element,
    /// The elements clients hold, by key (not counted: each removes itself as its count ends).
    elements: std.AutoHashMapUnmanaged(u64, *Element) = .empty,
    requests: std.ArrayList(uia.Request) = .empty,
    taken: std.ArrayList(uia.Request) = .empty,
    /// The element focus was last told on.
    focus_key: u64 = 0,
    /// A frame's tree came: events may be raised from then on.
    fed: bool = false,
    /// Its window has the keyboard: only then is a focused node the keyboard's focus.
    active: bool = true,

    /// A provider for `hwnd`'s client area; null when the thread's COM isn't single-threaded (UI Automation
    /// would call from its own threads) or out of memory.
    pub fn create(gpa: std.mem.Allocator, hwnd: w32.HWND) ?*Provider {
        const init_hr = CoInitializeEx(null, 0x2); // COINIT_APARTMENTTHREADED: S_FALSE when it already was
        if (init_hr < 0) {
            log.info("UI Automation: the window's thread isn't single-threaded COM (0x{x}); no provider", .{@as(u32, @bitCast(init_hr))});
            return null;
        }
        const p = gpa.create(Provider) catch return null;
        const root = heap.create(Element) catch {
            gpa.destroy(p);
            return null;
        };
        root.* = .{ .provider = p, .key = 0 };
        p.* = .{ .gpa = gpa, .hwnd = hwnd, .snap = .init(gpa), .old = .init(gpa), .root = root };
        return p;
    }

    /// `WM_GETOBJECT`'s answer: the root element, handed over (UI Automation takes its own reference).
    pub fn answer(p: *Provider, wparam: w32.WPARAM, lparam: w32.LPARAM) w32.LRESULT {
        return UiaReturnRawElementProvider(p.hwnd, wparam, lparam, &p.root.simple);
    }

    /// The element for `key`, a reference for the caller.
    fn elementFor(p: *Provider, key: u64) error{OutOfMemory}!*Element {
        if (p.elements.get(key)) |e| {
            _ = e.addRef();
            return e;
        }
        try p.elements.ensureUnusedCapacity(p.gpa, 1);
        const e = try heap.create(Element);
        e.* = .{ .provider = p, .key = key };
        p.elements.putAssumeCapacity(key, e);
        return e;
    }

    fn ask(p: *Provider, r: uia.Request) HRESULT {
        if (p.requests.items.len >= max_requests) return UIA_E_INVALIDOPERATION;
        p.requests.append(p.gpa, r) catch return E_OUTOFMEMORY;
        return S_OK;
    }

    /// What screen readers asked since the last call, for the frame loop to do.
    pub fn takeRequests(p: *Provider) []const uia.Request {
        p.taken.clearRetainingCapacity();
        std.mem.swap(std.ArrayList(uia.Request), &p.taken, &p.requests);
        return p.taken.items;
    }

    /// A frame shown: its tree is what elements answer from, and what changed since the last is raised as
    /// events while clients listen. Out of memory keeps the last tree.
    pub fn update(p: *Provider, nodes: []const semantics.Node, title: []const u8) void {
        p.old.take(p.snap.nodes, p.snap.title) catch return;
        p.snap.take(nodes, title) catch {
            std.mem.swap(uia.Snapshot, &p.snap, &p.old);
            return;
        };
        const first = !p.fed;
        p.fed = true;
        if (UiaClientsAreListening() == 0) {
            p.focus_key = p.focusKey();
            return;
        }
        // The first tree comes after a client asked (an empty root meanwhile): it reads the children again.
        if (first) {
            _ = UiaRaiseStructureChangedEvent(&p.root.simple, structure_children_invalidated, null, 0);
            p.focus_key = p.focusKey();
            return;
        }
        p.raise();
    }

    fn raise(p: *Provider) void {
        // A raise may call back into the provider (a client's call, a release ending an element): the elements
        // are held while their events go, never walked in the map itself.
        _ = p.root.addRef();
        defer _ = p.root.release();
        if (!uia.sameShape(&p.old, &p.snap)) _ = UiaRaiseStructureChangedEvent(&p.root.simple, structure_children_invalidated, null, 0);
        var held: std.ArrayList(*Element) = .empty;
        defer held.deinit(p.gpa);
        held.ensureTotalCapacity(p.gpa, p.elements.count()) catch return;
        var it = p.elements.valueIterator();
        while (it.next()) |e| {
            _ = e.*.addRef();
            held.appendAssumeCapacity(e.*);
        }
        defer for (held.items) |e| {
            _ = e.release();
        };
        for (held.items) |e| {
            if (e.provider == null) continue;
            const was = p.old.find(e.key) orelse continue;
            const now = p.snap.find(e.key) orelse continue;
            const a = &p.old.nodes[was];
            const b = &p.snap.nodes[now];
            const c = uia.changeOf(a, b);
            if (c.name) changed(e, prop_name, textOf(a.label), textOf(b.label));
            if (c.value and uia.patternsOf(b).value) changed(e, prop_value_value, textOf(a.value), textOf(b.value));
            if (c.toggle and uia.patternsOf(b).toggle) changed(e, prop_toggle_state, intOf(@intFromBool(uia.isOn(a))), intOf(@intFromBool(uia.isOn(b))));
            if (c.range) if (a.range) |ra| if (b.range) |rb| changed(e, prop_range_value, realOf(ra.value), realOf(rb.value));
            if (c.enabled) changed(e, prop_enabled, boolOf(!a.state.disabled), boolOf(!b.state.disabled));
        }
        const key = p.focusKey();
        if (key != p.focus_key) {
            p.focus_key = key;
            if (key != 0) if (p.elementFor(key)) |e| {
                _ = UiaRaiseAutomationEvent(&e.simple, event_focus);
                _ = e.release();
            } else |_| {};
        }
    }

    /// The keyboard's focus: the focused node's key while the window is active, else none (review of #331), so a
    /// window coming back to the front with the same widget focused tells it again.
    fn focusKey(p: *const Provider) u64 {
        if (!p.active) return 0;
        return if (p.snap.focused()) |i| p.snap.keys[i] else 0;
    }

    fn changed(e: *Element, id: i32, old: VARIANT, new: VARIANT) void {
        var o = old;
        var n = new;
        defer clear(&o);
        defer clear(&n);
        _ = UiaRaiseAutomationPropertyChangedEvent(&e.simple, id, o, n);
    }

    /// The window closing: every element told it's gone, UI Automation let go of the window, the provider freed
    /// (elements clients still hold stay until they release them, answering `UIA_E_ELEMENTNOTAVAILABLE`).
    pub fn close(p: *Provider) void {
        _ = UiaReturnRawElementProvider(p.hwnd, 0, 0, null);
        var it = p.elements.valueIterator();
        while (it.next()) |e| e.*.provider = null;
        p.root.provider = null;
        _ = UiaDisconnectProvider(&p.root.simple);
        _ = p.root.release();
        p.elements.deinit(p.gpa);
        p.requests.deinit(p.gpa);
        p.taken.deinit(p.gpa);
        p.snap.deinit();
        p.old.deinit();
        p.gpa.destroy(p);
    }
};

test "#331: elements answer from the tree, navigate it, and their patterns' requests queue (Windows)" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var nodes = [_]semantics.Node{
        .{ .id = @fromBackingInt(@intCast(10)), .role = .group, .label = "Main", .value = "", .state = .{}, .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .parent = null, .depth = 0 },
        .{ .id = @fromBackingInt(@intCast(11)), .role = .button, .label = "OK", .value = "", .state = .{ .takes_focus = true }, .bounds = .{ .x = 10, .y = 10, .w = 40, .h = 20 }, .parent = 0, .depth = 1 },
        .{ .id = @fromBackingInt(@intCast(12)), .role = .slider, .label = "Volume", .value = "40", .state = .{}, .bounds = .{ .x = 10, .y = 40, .w = 80, .h = 20 }, .parent = 0, .depth = 1, .range = .{ .min = 0, .max = 100, .value = 40, .step = 1 } },
    };
    // No window: the HWND is only used for screen coordinates and the host.
    const p = Provider.create(gpa, @ptrFromInt(1)) orelse return error.SkipZigTest;
    // Elements live past the provider in COM's hands; freeing them is the test's.
    defer p.close();
    p.update(&nodes, "Test");
    var out: ?*anyopaque = null;
    try std.testing.expectEqual(S_OK, p.root.fragment.vt.Navigate(&p.root.fragment, 3, &out));
    // Review of #331: Navigate gives the fragment interface, whose vtable is the fragment's.
    const main_fragment: *IFragment = @ptrCast(@alignCast(out.?));
    try std.testing.expectEqual(&fragment_vt, main_fragment.vt);
    const main = &ofFragment(main_fragment).simple;
    defer _ = main.vt.Release(main);
    var v: VARIANT = .{};
    try std.testing.expectEqual(S_OK, main.vt.GetPropertyValue(main, prop_control_type, &v));
    try std.testing.expectEqual(@as(i32, 50026), v.v.i);
    const me = ofSimple(main);
    try std.testing.expectEqual(S_OK, me.fragment.vt.Navigate(&me.fragment, 3, &out));
    const ok = &ofFragment(@ptrCast(@alignCast(out.?))).simple;
    defer _ = ok.vt.Release(ok);
    try std.testing.expectEqual(S_OK, ok.vt.GetPropertyValue(ok, prop_name, &v));
    try std.testing.expectEqual(VT_BSTR, v.vt);
    const name: [*:0]const u16 = @ptrCast(@alignCast(v.v.p));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("OK"), std.mem.span(name));
    clear(&v);
    var pat: ?*anyopaque = null;
    try std.testing.expectEqual(S_OK, ok.vt.GetPatternProvider(ok, pattern_invoke, &pat));
    const inv: *IInvoke = @ptrCast(@alignCast(pat.?));
    try std.testing.expectEqual(S_OK, inv.vt.Invoke(inv));
    _ = inv.vt.Release(inv);
    try std.testing.expectEqual(S_OK, ok.vt.GetPatternProvider(ok, pattern_toggle, &pat));
    try std.testing.expectEqual(@as(?*anyopaque, null), pat);
    const ue = ofSimple(ok);
    try std.testing.expectEqual(S_OK, ue.fragment.vt.Navigate(&ue.fragment, 1, &out));
    const slider = &ofFragment(@ptrCast(@alignCast(out.?))).simple;
    // Its fragment root is the root's FragmentRoot interface.
    try std.testing.expectEqual(S_OK, ue.fragment.vt.get_FragmentRoot(&ue.fragment, &out));
    try std.testing.expectEqual(@as(?*anyopaque, &p.root.root), out);
    _ = p.root.release();
    // A focused node, its window in the background: no keyboard focus (review of #331).
    nodes[1].state.focused = true;
    p.update(&nodes, "Test");
    p.active = false;
    try std.testing.expectEqual(S_OK, ok.vt.GetPropertyValue(ok, prop_has_focus, &v));
    try std.testing.expectEqual(@as(i16, 0), v.v.b);
    try std.testing.expectEqual(S_OK, p.root.root.vt.GetFocus(&p.root.root, &out));
    try std.testing.expectEqual(@as(?*anyopaque, null), out);
    // Its frames meanwhile tell no focus; back in front, the same widget's focus is told again.
    p.update(&nodes, "Test");
    try std.testing.expectEqual(@as(u64, 0), p.focus_key);
    p.active = true;
    p.update(&nodes, "Test");
    try std.testing.expectEqual(ofSimple(ok).key, p.focus_key);
    try std.testing.expectEqual(S_OK, ok.vt.GetPropertyValue(ok, prop_has_focus, &v));
    try std.testing.expectEqual(@as(i16, -1), v.v.b);
    defer _ = slider.vt.Release(slider);
    try std.testing.expectEqual(S_OK, slider.vt.GetPatternProvider(slider, pattern_range, &pat));
    const range: *IRange = @ptrCast(@alignCast(pat.?));
    defer _ = range.vt.Release(range);
    var d: f64 = 0;
    try std.testing.expectEqual(S_OK, range.vt.get_LargeChange(range, &d));
    try std.testing.expectEqual(@as(f64, 10), d);
    try std.testing.expectEqual(E_INVALIDARG, range.vt.SetValue(range, 200));
    try std.testing.expectEqual(S_OK, range.vt.SetValue(range, 75));
    const asked = p.takeRequests();
    try std.testing.expectEqual(@as(usize, 2), asked.len);
    try std.testing.expectEqual(@as(f32, 30), asked[0].click.x);
    try std.testing.expectEqual(@as(f64, 75), asked[1].value.to);
    // The next frame without OK: its element is gone.
    p.update(&[_]semantics.Node{ nodes[0], nodes[2] }, "Test");
    try std.testing.expectEqual(UIA_E_ELEMENTNOTAVAILABLE, ok.vt.GetPropertyValue(ok, prop_name, &v));
}
