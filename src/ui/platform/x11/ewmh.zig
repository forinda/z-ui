// SPDX-License-Identifier: MIT

//! What an X11 window asks of the window manager, and reads back from
//! it, in EWMH's terms (Extended Window Manager Hints 1.5:
//! https://specifications.freedesktop.org/wm-spec/latest/): client
//! messages to the root (`clientMessage`: _NET_WM_STATE to maximize or
//! fill the screen, _NET_WM_MOVERESIZE to move or resize with the
//! pointer, _NET_ACTIVE_WINDOW to come to the front; ICCCM's
//! WM_CHANGE_STATE to minimize, § 4.1.4:
//! https://x.org/releases/X11R7.6/doc/xorg-docs/specs/ICCCM/icccm.html;
//! GTK's _GTK_SHOW_WINDOW_MENU for the window menu), the window's state
//! from its _NET_WM_STATE property (`stateOf`), what the window manager
//! supports and allows (`capabilitiesOf`, from _NET_SUPPORTED and
//! _NET_WM_ALLOWED_ACTIONS), and the Motif hint that takes the window
//! manager's frame away (`motif_no_decorations`: MWM_HINTS_DECORATIONS
//! with none, as GTK and xprop read _MOTIF_WM_HINTS:
//! https://gitlab.gnome.org/GNOME/gtk/-/blob/main/gdk/x11/gdksurface-x11.c).
//!
//! #931: startup notification (the Startup Notification spec 0.1:
//! https://specifications.freedesktop.org/startup-notification-spec/latest/):
//! a launcher's id (`DESKTOP_STARTUP_ID`) checked (`validStartupId`), and
//! the "remove:" message that ends its busy cursor, in 20-byte pieces of
//! format-8 ClientMessages to the root (`startupChunks`, `startupEvent`).
//!
//! Properties another client can write (all of these) are untrusted:
//! atoms read only as whole 32-bit items of what's there.
//!
//! ponytail: no tiled state (_NET_WM_STATE has none; GTK reads
//! _GTK_EDGE_CONSTRAINTS), no _NET_WM_FULLSCREEN_MONITORS.
//!
//! Portable: no syscalls, so its tests run everywhere.

const std = @import("std");
const wire = @import("wire.zig");
const WindowFrame = @import("../frame.zig");

/// The masks a client message to the root goes with (EWMH § "Root
/// Window Properties": SubstructureNotify and SubstructureRedirect).
pub const to_root_mask = 1 << 19 | 1 << 20;

/// _NET_WM_STATE's actions.
pub const remove = 0;
pub const add = 1;

/// The source indication: a normal application.
pub const from_app = 1;

/// ICCCM's IconicState, for WM_CHANGE_STATE.
pub const iconic = 3;

/// _MOTIF_WM_HINTS with MWM_HINTS_DECORATIONS and none: the window
/// manager draws no frame (the app draws its own).
pub const motif_no_decorations = [5]u32{ 2, 0, 0, 0, 0 };

/// SendEvent of a ClientMessage of `type` about `window` to `root`, in
/// format 32 with `data`.
pub fn clientMessage(buf: *[44]u8, root: u32, window: u32, @"type": u32, data: [5]u32) []const u8 {
    var w = wire.Writer.begin(buf, 25, 0); // SendEvent, propagate no
    w.card32(root);
    w.card32(to_root_mask);
    w.card8(33); // ClientMessage
    w.card8(32);
    w.card16(0);
    w.card32(window);
    w.card32(@"type");
    for (data) |d| w.card32(d);
    return w.finish(11) catch unreachable;
}

/// The atoms of a _NET_WM_STATE property.
pub fn atomsOf(value: []const u8) AtomIterator {
    return .{ .bytes = value[0 .. value.len / 4 * 4] };
}

pub const AtomIterator = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(it: *AtomIterator) ?u32 {
        if (it.at + 4 > it.bytes.len) return null;
        defer it.at += 4;
        return std.mem.readInt(u32, it.bytes[it.at..][0..4], .little);
    }
};

/// Whether `atom` is among `value`'s atoms.
pub fn has(value: []const u8, atom: u32) bool {
    var it = atomsOf(value);
    while (it.next()) |x| if (x == atom) return true;
    return false;
}

/// The window's state from its _NET_WM_STATE atoms (`a`: the interned
/// `Atoms`): maximized only both ways, as GTK.
pub fn stateOf(value: []const u8, a: anytype) WindowFrame.State {
    return .{
        .maximized = has(value, a.net_wm_state_maximized_vert) and has(value, a.net_wm_state_maximized_horz),
        .fullscreen = has(value, a.net_wm_state_fullscreen),
    };
}

/// The _NET_WM_STATE atoms for a window to map with: both maximized
/// ones, fullscreen, modal (#929: a dialog modal to its parent).
pub fn stateAtoms(buf: *[4]u32, maximized: bool, fullscreen: bool, modal: bool, a: anytype) []const u32 {
    var n: usize = 0;
    if (maximized) {
        buf[0] = a.net_wm_state_maximized_vert;
        buf[1] = a.net_wm_state_maximized_horz;
        n = 2;
    }
    if (fullscreen) {
        buf[n] = a.net_wm_state_fullscreen;
        n += 1;
    }
    if (modal) {
        buf[n] = a.net_wm_state_modal;
        n += 1;
    }
    return buf[0..n];
}

/// What the window manager supports (`supported`: _NET_SUPPORTED's
/// atoms) and allows this window (`allowed`: _NET_WM_ALLOWED_ACTIONS',
/// null while it hasn't said). Without a window manager (`wm` false),
/// nothing.
pub fn capabilitiesOf(wm: bool, supported: []const u8, allowed: ?[]const u8, a: anytype) WindowFrame.Capabilities {
    if (!wm) return .{ .window_menu = false, .maximize = false, .fullscreen = false, .minimize = false };
    const states = has(supported, a.net_wm_state);
    const may = struct {
        fn may(list: ?[]const u8, atom: u32) bool {
            return if (list) |l| has(l, atom) else true;
        }
    }.may;
    return .{
        .window_menu = has(supported, a.gtk_show_window_menu),
        .maximize = states and has(supported, a.net_wm_state_maximized_vert) and has(supported, a.net_wm_state_maximized_horz) and
            may(allowed, a.net_wm_action_maximize_horz) and may(allowed, a.net_wm_action_maximize_vert),
        .fullscreen = states and has(supported, a.net_wm_state_fullscreen) and may(allowed, a.net_wm_action_fullscreen),
        // ICCCM's WM_CHANGE_STATE: any window manager.
        .minimize = may(allowed, a.net_wm_action_minimize),
    };
}

/// _NET_WM_MOVERESIZE's direction for a move or resize request; null
/// for other requests and a resize from no side.
pub fn direction(r: WindowFrame.Request) ?u32 {
    return switch (r) {
        .move => 8,
        .resize => |e| if (e.top)
            (if (e.left) 0 else if (e.right) 2 else 1)
        else if (e.bottom)
            (if (e.left) 6 else if (e.right) 4 else 5)
        else if (e.right) 3 else if (e.left) 7 else null,
        else => null,
    };
}

/// The X server time in a startup notification id (`..._TIME<n>`, as
/// GTK and libstartup-notification write it); null without one.
pub fn timeOfToken(token: []const u8) ?u32 {
    const at = std.mem.lastIndexOf(u8, token, "_TIME") orelse return null;
    const digits = token[at + 5 ..];
    var n: usize = 0;
    while (n < digits.len and digits[n] >= '0' and digits[n] <= '9') n += 1;
    if (n == 0) return null;
    return std.fmt.parseInt(u32, digits[0..n], 10) catch null;
}

/// The longest startup id taken (as `application.max_token`).
pub const max_startup_id = 256;

/// "remove: ID=", every byte of the id escaped, the NUL, in whole
/// 20-byte pieces.
pub const max_startup_bytes = (11 + 2 * max_startup_id + 1 + 19) / 20 * 20;

/// PropertyChangeMask: what startup messages go to the root with (the
/// spec's "Communication").
pub const startup_mask = 1 << 22;

/// Whether `id` is a startup id zui passes on: 1 to `max_startup_id`
/// bytes of printable ASCII, no space (the spec allows any UTF-8; every
/// launcher writes `<name>-<pid>-<host>-..._TIME<n>`).
pub fn validStartupId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_startup_id) return false;
    for (id) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

/// The "remove:" message for `id` (spec § "Messages": `remove: ID=<id>`,
/// '"' or '\\' in the value after a backslash; spaces are refused), ended by a NUL,
/// zero-padded to whole 20-byte pieces, one a ClientMessage; null for
/// an id `validStartupId` refuses.
pub fn startupChunks(buf: *[max_startup_bytes]u8, id: []const u8) ?[]const [20]u8 {
    if (!validStartupId(id)) return null;
    const head = "remove: ID=";
    @memcpy(buf[0..head.len], head);
    var n: usize = head.len;
    for (id) |c| {
        if (c == '"' or c == '\\') {
            buf[n] = '\\';
            n += 1;
        }
        buf[n] = c;
        n += 1;
    }
    // The NUL, then zeros to the piece's end.
    const end = (n + 1 + 19) / 20 * 20;
    @memset(buf[n..end], 0);
    return @ptrCast(buf[0..end]);
}

/// #1040: room for a "new:" message (`startupNewChunks`).
pub const max_startup_new_bytes = 1024;

/// The "new:" message announcing a launch the app starts (spec §
/// "Messages": `new: ID=<id> NAME=<name> SCREEN=<n>`, values quoted,
/// '"' and '\\' after a backslash), NUL-ended, in zero-padded 20-byte
/// pieces; null for an id `validStartupId` refuses or one that doesn't
/// fit. `name` is what launchers show while it starts.
pub fn startupNewChunks(buf: *[max_startup_new_bytes]u8, id: []const u8, name: []const u8, screen: u32) ?[]const [20]u8 {
    if (!validStartupId(id)) return null;
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 21]);
    w.writeAll("new: ID=") catch return null;
    quoted(&w, id) catch return null;
    w.writeAll(" NAME=") catch return null;
    quoted(&w, name) catch return null;
    w.print(" SCREEN={d}", .{screen}) catch return null;
    const n = w.end;
    const end = (n + 1 + 19) / 20 * 20;
    @memset(buf[n..end], 0);
    return @ptrCast(buf[0..end]);
}

/// `value` in double quotes, '"' and '\\' escaped, control bytes left out.
fn quoted(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (value) |c| {
        if (c < 0x20 or c == 0x7f) continue;
        if (c == '"' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

/// SendEvent of one piece (`type`: _NET_STARTUP_INFO_BEGIN for the
/// first, _NET_STARTUP_INFO after) about `window` to `root`, format 8,
/// PropertyChangeMask.
pub fn startupEvent(buf: *[44]u8, root: u32, window: u32, @"type": u32, chunk: *const [20]u8) []const u8 {
    var w = wire.Writer.begin(buf, 25, 0); // SendEvent, propagate no
    w.card32(root);
    w.card32(startup_mask);
    w.card8(33); // ClientMessage
    w.card8(8);
    w.card16(0);
    w.card32(window);
    w.card32(@"type");
    w.bytes(chunk);
    return w.finish(11) catch unreachable;
}

const testing = std.testing;

const TestAtoms = struct {
    net_wm_state_maximized_vert: u32 = 10,
    net_wm_state_maximized_horz: u32 = 11,
    net_wm_state_fullscreen: u32 = 12,
    net_wm_state: u32 = 13,
    gtk_show_window_menu: u32 = 14,
    net_wm_action_maximize_horz: u32 = 15,
    net_wm_action_maximize_vert: u32 = 16,
    net_wm_action_fullscreen: u32 = 17,
    net_wm_action_minimize: u32 = 18,
    net_wm_state_modal: u32 = 19,
};

fn bytesOf(comptime atoms: []const u32) []const u8 {
    return std.mem.sliceAsBytes(atoms);
}

test "x11: EWMH: client messages to the root, the state's atoms, move and resize directions, a token's time" {
    var buf: [44]u8 = undefined;
    const m = clientMessage(&buf, 0x100, 0x400001, 99, .{ 1, 2, 3, 4, 5 });
    try testing.expectEqual(44, m.len);
    try testing.expectEqualSlices(u8, &.{ 25, 0, 11, 0, 0, 1, 0, 0, 0, 0, 0x18, 0, 33, 32, 0, 0, 1, 0, 0x40, 0, 99, 0, 0, 0 }, m[0..24]);
    for (0..5) |i| try testing.expectEqual(i + 1, std.mem.readInt(u32, m[24 + 4 * i ..][0..4], .little));

    const a: TestAtoms = .{};
    try testing.expectEqual(WindowFrame.State{ .maximized = true }, stateOf(bytesOf(&.{ 10, 99, 11 }), a));
    try testing.expectEqual(WindowFrame.State{}, stateOf(bytesOf(&.{10}), a)); // one way only
    try testing.expectEqual(WindowFrame.State{ .fullscreen = true }, stateOf(bytesOf(&.{12}), a));
    // A part of an atom at the end is none.
    try testing.expectEqual(WindowFrame.State{}, stateOf(bytesOf(&.{11})[0..4] ++ [_]u8{ 10, 0, 0 }, a));
    var four: [4]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 10, 11, 12 }, stateAtoms(&four, true, true, false, a));
    try testing.expectEqualSlices(u32, &.{12}, stateAtoms(&four, false, true, false, a));
    try testing.expectEqualSlices(u32, &.{}, stateAtoms(&four, false, false, false, a));
    try testing.expectEqualSlices(u32, &.{ 10, 11, 12, 19 }, stateAtoms(&four, true, true, true, a));
    try testing.expectEqualSlices(u32, &.{19}, stateAtoms(&four, false, false, true, a));

    try testing.expectEqual(8, direction(.move).?);
    for ([_]struct { WindowFrame.Edges, u32 }{
        .{ .{ .top = true, .left = true }, 0 },     .{ .{ .top = true }, 1 },
        .{ .{ .top = true, .right = true }, 2 },    .{ .{ .right = true }, 3 },
        .{ .{ .bottom = true, .right = true }, 4 }, .{ .{ .bottom = true }, 5 },
        .{ .{ .bottom = true, .left = true }, 6 },  .{ .{ .left = true }, 7 },
    }) |c| try testing.expectEqual(c[1], direction(.{ .resize = c[0] }).?);
    try testing.expectEqual(null, direction(.{ .resize = .none }));
    try testing.expectEqual(null, direction(.maximize));

    try testing.expectEqual(12345, timeOfToken("gnome-shell-1234-box-app-0_TIME12345").?);
    try testing.expectEqual(7, timeOfToken("x_TIME7").?);
    try testing.expectEqual(9, timeOfToken("a_TIME1-b_TIME9").?); // the last
    try testing.expectEqual(null, timeOfToken("no time here"));
    try testing.expectEqual(null, timeOfToken("x_TIME"));
    try testing.expectEqual(null, timeOfToken("x_TIMEabc"));
    try testing.expectEqual(null, timeOfToken("x_TIME99999999999"));
}

test "x11: what the window manager supports and allows" {
    const a: TestAtoms = .{};
    const all = bytesOf(&.{ 13, 10, 11, 12, 14 });
    try testing.expectEqual(WindowFrame.Capabilities{}, capabilitiesOf(true, all, null, a));
    try testing.expectEqual(WindowFrame.Capabilities{ .window_menu = false, .maximize = false, .fullscreen = false, .minimize = false }, capabilitiesOf(false, all, null, a));
    try testing.expectEqual(WindowFrame.Capabilities{ .window_menu = false, .maximize = false, .fullscreen = false }, capabilitiesOf(true, bytesOf(&.{10}), null, a));
    // Allowed actions narrow it.
    try testing.expectEqual(WindowFrame.Capabilities{ .maximize = false, .minimize = false }, capabilitiesOf(true, all, bytesOf(&.{ 15, 17 }), a));
    try testing.expectEqual(WindowFrame.Capabilities{ .fullscreen = false }, capabilitiesOf(true, all, bytesOf(&.{ 15, 16, 18 }), a));
}

test "x11: startup notification: the remove message in 20-byte pieces, escaped, NUL-ended; ids refused" {
    var buf: [max_startup_bytes]u8 = undefined;
    // "remove: ID=" and 8 bytes and the NUL: one piece.
    const one = startupChunks(&buf, "abcdefgh").?;
    try testing.expectEqual(1, one.len);
    try testing.expectEqualSlices(u8, "remove: ID=abcdefgh\x00", &one[0]);
    // 9: the NUL in a second piece, zero after it.
    const two = startupChunks(&buf, "launcher1").?;
    try testing.expectEqual(2, two.len);
    try testing.expectEqualSlices(u8, "remove: ID=launcher1", &two[0]);
    try testing.expectEqualSlices(u8, &@as([20]u8, @splat(0)), &two[1]);
    const id = "gnome-shell-1234-host-app-0_TIME42";
    const long = startupChunks(&buf, id).?;
    try testing.expectEqual(3, long.len);
    const flat = std.mem.sliceAsBytes(long);
    try testing.expectEqualStrings("remove: ID=" ++ id, std.mem.sliceTo(flat, 0));
    for (flat[11 + id.len ..]) |c| try testing.expectEqual(0, c);
    // '"' and '\\' escaped.
    try testing.expectEqualStrings("remove: ID=a\\\"b\\\\c", std.mem.sliceTo(std.mem.sliceAsBytes(startupChunks(&buf, "a\"b\\c").?), 0));
    // The longest, all escaped, fits.
    const most: [max_startup_id]u8 = @splat('\\');
    try testing.expectEqual(max_startup_bytes / 20, startupChunks(&buf, &most).?.len);
    for ([_][]const u8{ "", "a b", "tab\tx", "\x00", "caf\xc3\xa9", "del\x7f", &(most ++ [1]u8{'x'}) }) |bad| {
        try testing.expect(!validStartupId(bad));
        try testing.expectEqual(null, startupChunks(&buf, bad));
    }
    try testing.expect(validStartupId("x_TIME5"));

    var ev: [44]u8 = undefined;
    const m = startupEvent(&ev, 0x100, 0x400001, 99, &one[0]);
    try testing.expectEqual(44, m.len);
    try testing.expectEqualSlices(u8, &.{ 25, 0, 11, 0, 0, 1, 0, 0, 0, 0, 0x40, 0, 33, 8, 0, 0, 1, 0, 0x40, 0, 99, 0, 0, 0 }, m[0..24]);
    try testing.expectEqualSlices(u8, &one[0], m[24..44]);
}
