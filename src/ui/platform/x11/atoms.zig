// SPDX-License-Identifier: MIT

//! The atoms a window uses (X protocol § InternAtom), interned at once:
//! every request sent, then every reply read, one round trip for all, as
//! xcb's cookies allow. The names are ICCCM's
//! (https://x.org/releases/X11R7.6/doc/xorg-docs/specs/ICCCM/icccm.html,
//! § 4.1.2.7 WM_PROTOCOLS) and EWMH's
//! (https://specifications.freedesktop.org/wm-spec/latest/: _NET_WM_NAME,
//! _NET_WM_PID, _NET_WM_PING, _NET_WM_WINDOW_TYPE; #791: _NET_WM_STATE,
//! _NET_SUPPORTED, _NET_WM_ALLOWED_ACTIONS, _NET_WM_MOVERESIZE,
//! _NET_ACTIVE_WINDOW), Motif's _MOTIF_WM_HINTS and GTK's
//! _GTK_SHOW_WINDOW_MENU; #792: ICCCM § 2's selections (CLIPBOARD,
//! TARGETS, TIMESTAMP, INCR, TEXT) and the properties pastes are read
//! through (ZUI_CLIPBOARD, ZUI_PRIMARY, and _2 of each after an INCR
//! read cut short); #932: CLIPBOARD_MANAGER and SAVE_TARGETS
//! (https://www.freedesktop.org/wiki/ClipboardManager/), MULTIPLE and
//! ATOM_PAIR (§ 2.6.2); #936: _NET_WM_WINDOW_TYPE_DROPDOWN_MENU and
//! _COMBO; #931: _NET_STARTUP_ID, _NET_STARTUP_INFO(_BEGIN)
//! (https://specifications.freedesktop.org/startup-notification-spec/latest/)
//! and _NET_WM_USER_TIME; #930: the input drivers' valuator labels
//! ("Abs Pressure", "Abs Tilt X", "Abs Tilt Y", xserver's
//! xserver-properties.h); #933: XDND's (XdndAware, XdndEnter...,
//! https://freedesktop.org/wiki/Specifications/XDND/). The predefined atoms
//! the core protocol numbers itself (WM_NAME, WM_CLASS...) are
//! `predefined`'s.
//!
//! Linux only (through `Connection`).

const std = @import("std");
const wire = @import("wire.zig");
const Connection = @import("Connection.zig");

/// The core protocol's own atoms (its "Predefined Atoms" appendix).
pub const predefined = struct {
    pub const primary = 1;
    pub const atom = 4;
    pub const cardinal = 6;
    pub const integer = 19;
    pub const string = 31;
    pub const wm_hints = 35;
    pub const wm_client_machine = 36;
    pub const wm_name = 39;
    pub const wm_normal_hints = 40;
    pub const wm_size_hints = 41;
    pub const wm_class = 67;
    pub const resource_manager = 23;
    pub const window = 33;
    pub const wm_transient_for = 68;
};

/// The interned atoms, by their field names; `names` holds their X names.
pub const Atoms = struct {
    wm_protocols: u32,
    wm_delete_window: u32,
    net_wm_ping: u32,
    net_wm_name: u32,
    utf8_string: u32,
    net_wm_pid: u32,
    net_wm_window_type: u32,
    net_wm_window_type_normal: u32,
    net_supporting_wm_check: u32,
    // #791: the window frame's state and requests.
    net_supported: u32,
    net_wm_state: u32,
    net_wm_state_maximized_vert: u32,
    net_wm_state_maximized_horz: u32,
    net_wm_state_fullscreen: u32,
    net_wm_allowed_actions: u32,
    net_wm_action_maximize_horz: u32,
    net_wm_action_maximize_vert: u32,
    net_wm_action_fullscreen: u32,
    net_wm_action_minimize: u32,
    net_wm_moveresize: u32,
    net_active_window: u32,
    wm_change_state: u32,
    motif_wm_hints: u32,
    gtk_show_window_menu: u32,
    // #792: selections.
    clipboard: u32,
    targets: u32,
    timestamp: u32,
    incr: u32,
    text: u32,
    zui_clipboard: u32,
    zui_primary: u32,
    // After an INCR read cut short, the next goes into these.
    zui_clipboard_2: u32,
    zui_primary_2: u32,
    // #793: popups: the compositing manager's selection
    // (_NET_WM_CM_S<n>, the connection's screen's: `intern` adds the
    // number), a menu's and a tooltip's window types.
    net_wm_cm_s: u32,
    net_wm_window_type_popup_menu: u32,
    net_wm_window_type_tooltip: u32,
    // #936: a dropdown menu's and a combo box's.
    net_wm_window_type_dropdown_menu: u32,
    net_wm_window_type_combo: u32,
    // #794: XIM (the XIM Transport Specification's X transport): the
    // root's list of servers, the connect and data messages, the
    // properties zui sends long messages in.
    xim_servers: u32,
    xim_xconnect: u32,
    xim_protocol: u32,
    xim_moredata: u32,
    zui_xim_0: u32,
    zui_xim_1: u32,
    zui_xim_2: u32,
    zui_xim_3: u32,
    // #929: a dialog window (`setDialog`) and its modal state.
    net_wm_window_type_dialog: u32,
    // #1137: a splash screen (`setSplash`).
    net_wm_window_type_splash: u32,
    net_wm_state_modal: u32,
    // #932: the clipboard handed to a clipboard manager at exit
    // (freedesktop ClipboardManager), and ICCCM § 2.6.2's MULTIPLE.
    clipboard_manager: u32,
    save_targets: u32,
    multiple: u32,
    atom_pair: u32,
    // #931: startup notification (the freedesktop Startup Notification
    // spec) and the time of the window's latest input (EWMH).
    net_startup_id: u32,
    net_startup_info: u32,
    net_startup_info_begin: u32,
    net_wm_user_time: u32,
    // #930: the labels of a pen's valuators (the X server's XI_PROP
    // names, as the input drivers label them): `label_names`.
    abs_pressure: u32,
    abs_tilt_x: u32,
    abs_tilt_y: u32,
    // #933: XDND (https://freedesktop.org/wiki/Specifications/XDND/):
    // its messages, properties, actions and selection (`xdnd_`: Xdnd in
    // camel case), the property drops are read into, a drag icon's window
    // type, and the MIME types drops are offered in (`label_names`).
    xdnd_aware: u32,
    xdnd_proxy: u32,
    xdnd_enter: u32,
    xdnd_position: u32,
    xdnd_status: u32,
    xdnd_leave: u32,
    xdnd_drop: u32,
    xdnd_finished: u32,
    xdnd_selection: u32,
    xdnd_type_list: u32,
    xdnd_action_copy: u32,
    xdnd_action_move: u32,
    xdnd_action_ask: u32,
    xdnd_action_list: u32,
    xdnd_action_description: u32,
    zui_xdnd: u32,
    zui_xdnd_2: u32,
    net_wm_window_type_dnd: u32,
    mime_uri_list: u32,
    mime_text_utf8: u32,
    mime_text: u32,
    mime_png: u32,
    mime_jpeg: u32,
};

/// Atoms whose names aren't their fields' in capitals.
const label_names = .{
    .{ "abs_pressure", "Abs Pressure" },
    .{ "abs_tilt_x", "Abs Tilt X" },
    .{ "abs_tilt_y", "Abs Tilt Y" },
    .{ "mime_uri_list", "text/uri-list" },
    .{ "mime_text_utf8", "text/plain;charset=utf-8" },
    .{ "mime_text", "text/plain" },
    .{ "mime_png", "image/png" },
    .{ "mime_jpeg", "image/jpeg" },
};

/// Each field's atom name.
pub const names = blk: {
    @setEvalBranchQuota(10_000);
    const fields = @typeInfo(Atoms).@"struct".field_names;
    var out: [fields.len][]const u8 = undefined;
    for (fields, &out) |f, *o| {
        var up: [f.len]u8 = undefined;
        for (&up, f) |*d, c| d.* = std.ascii.toUpper(c);
        const n = up;
        // net_wm_x → _NET_WM_X (motif_, gtk_ the same); the others as
        // they are.
        const private = std.mem.startsWith(u8, f, "net_") or std.mem.startsWith(u8, f, "motif_") or std.mem.startsWith(u8, f, "gtk_") or
            (std.mem.startsWith(u8, f, "xim_") and !std.mem.eql(u8, f, "xim_servers"));
        o.* = if (private) "_" ++ &n else &n;
        // xdnd_type_list → XdndTypeList.
        if (std.mem.startsWith(u8, f, "xdnd_")) o.* = camel(f);
        for (label_names) |l| if (std.mem.eql(u8, f, l[0])) {
            o.* = l[1];
        };
    }
    break :blk out;
};

/// `xdnd_type_list` as XDND names it: XdndTypeList.
fn camel(comptime f: []const u8) []const u8 {
    comptime var out: []const u8 = "Xdnd";
    comptime var up = true;
    inline for (f["xdnd_".len..]) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        out = out ++ &[1]u8{if (up) std.ascii.toUpper(c) else c};
        up = false;
    }
    return out;
}

/// Interns every atom in `Atoms`, waiting (until `deadline`) for the
/// replies after sending all the requests. `Malformed` when a reply
/// says atom 0 (None).
pub fn intern(c: *Connection, deadline: i64) Connection.Error!Atoms {
    var seqs: [names.len]u64 = undefined;
    for (names, &seqs) |name, *s| {
        var buf: [64]u8 = undefined;
        var named: [32]u8 = undefined;
        // The compositing manager's selection is the screen's (EWMH §
        // Compositing Managers).
        const full = if (std.mem.eql(u8, name, "_NET_WM_CM_S")) std.fmt.bufPrint(&named, "{s}{d}", .{ name, c.setup.screen_number }) catch unreachable else name;
        var w = wire.Writer.begin(&buf, 16, 0); // InternAtom, only-if-exists false
        w.card16(@intCast(full.len));
        w.skip(2);
        w.bytes(full);
        s.* = try c.send(try w.finish(c.setup.maximum_request_length), &.{});
    }
    var out: Atoms = undefined;
    inline for (@typeInfo(Atoms).@"struct".field_names, seqs) |f, s| {
        const reply = try c.awaitReply(s, deadline);
        const a = std.mem.readInt(u32, reply[8..12], .little);
        if (a == 0) return error.Malformed;
        @field(out, f) = a;
    }
    return out;
}

const testing = std.testing;
const Fake = @import("test_server.zig").Fake;

test "x11: atom names are ICCCM's and EWMH's" {
    try testing.expectEqualStrings("WM_PROTOCOLS", names[0]);
    try testing.expectEqualStrings("_NET_WM_PING", names[2]);
    try testing.expectEqualStrings("UTF8_STRING", names[4]);
    try testing.expectEqualStrings("_NET_WM_WINDOW_TYPE_NORMAL", names[7]);
    const want = .{
        .{ "net_wm_state_maximized_vert", "_NET_WM_STATE_MAXIMIZED_VERT" },
        .{ "wm_change_state", "WM_CHANGE_STATE" },
        .{ "motif_wm_hints", "_MOTIF_WM_HINTS" },
        .{ "gtk_show_window_menu", "_GTK_SHOW_WINDOW_MENU" },
        .{ "net_active_window", "_NET_ACTIVE_WINDOW" },
        .{ "net_wm_cm_s", "_NET_WM_CM_S" },
        .{ "net_wm_window_type_popup_menu", "_NET_WM_WINDOW_TYPE_POPUP_MENU" },
        .{ "net_wm_window_type_tooltip", "_NET_WM_WINDOW_TYPE_TOOLTIP" },
        .{ "xim_servers", "XIM_SERVERS" },
        .{ "xim_xconnect", "_XIM_XCONNECT" },
        .{ "xim_moredata", "_XIM_MOREDATA" },
        .{ "zui_xim_3", "ZUI_XIM_3" },
        .{ "net_startup_info_begin", "_NET_STARTUP_INFO_BEGIN" },
        .{ "net_wm_user_time", "_NET_WM_USER_TIME" },
        .{ "abs_pressure", "Abs Pressure" },
        .{ "abs_tilt_y", "Abs Tilt Y" },
        .{ "xdnd_aware", "XdndAware" },
        .{ "xdnd_type_list", "XdndTypeList" },
        .{ "xdnd_action_description", "XdndActionDescription" },
        .{ "zui_xdnd_2", "ZUI_XDND_2" },
        .{ "net_wm_window_type_dnd", "_NET_WM_WINDOW_TYPE_DND" },
        .{ "mime_text_utf8", "text/plain;charset=utf-8" },
    };
    @setEvalBranchQuota(10_000);
    inline for (want) |x| try testing.expectEqualStrings(x[1], names[std.meta.fieldIndex(Atoms, x[0]).?]);
}

test "x11: atoms are interned in one round trip; None is Malformed" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    {
        const f = try Fake.start(.{});
        defer f.stop();
        var c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
        defer c.close();
        const a = try intern(&c, Connection.now() + 1000);
        try testing.expectEqualStrings("WM_DELETE_WINDOW", f.atomName(a.wm_delete_window));
        try testing.expectEqualStrings("_NET_WM_WINDOW_TYPE_NORMAL", f.atomName(a.net_wm_window_type_normal));
        // One InternAtom each, numbered in order.
        var reqs: [128]@import("test_server.zig").Request = undefined;
        const got = f.requests(&reqs);
        try testing.expectEqual(names.len, got.len);
        for (got, 1..) |r, i| try testing.expectEqual(i, r.seq);
    }
    {
        const f = try Fake.start(.{ .atom_zero = true });
        defer f.stop();
        var c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
        defer c.close();
        try testing.expectError(error.Malformed, intern(&c, Connection.now() + 1000));
    }
    {
        // The server goes away while the replies are awaited.
        const f = try Fake.start(.{ .hang_up_at_intern = true });
        defer f.stop();
        var c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
        defer c.close();
        try testing.expectError(error.Disconnected, intern(&c, Connection.now() + 1000));
    }
}
