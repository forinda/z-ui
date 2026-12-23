// SPDX-License-Identifier: MIT

//! Other clients' windows, for docks and task bars: the compositor's
//! list of toplevels through wlr-foreign-toplevel-management-unstable-v1
//! where it's offered (wlroots compositors: sway, Hyprland, labwc, niri;
//! titles, app ids, state, and activation), else
//! ext-foreign-toplevel-list-v1 (KWin, COSMIC; titles and app ids only).
//! GNOME offers neither.
//!
//! Each toplevel is a handle the compositor makes; its properties come
//! as events and take effect at its `done` (double-buffered), it goes
//! at `closed`, when we destroy it. The two protocols' handles share no
//! key, so only one list is used.
//!
//! Untrusted: strings cut at `ForeignWindow.max_title`/`max_app_id` on
//! a character and refused when not UTF-8, state arrays read to their
//! last whole value, at most `ForeignWindow.max_listed` handles (more
//! destroyed), events for handles we don't know ignored.
//!
//! Spec: https://wayland.app/protocols/ext-foreign-toplevel-list-v1;
//! https://wayland.app/protocols/wlr-foreign-toplevel-management-unstable-v1
// ponytail: one protocol at a time: wlr's when offered, else ext's (no
// activation). Upgrade: ext's list with ext's own management protocol
// once that is merged. ext's `identifier`, wlr's outputs, parent and
// set_rectangle unread; minimize, maximize, fullscreen and close not
// asked for (a request each when a task bar needs them). A handle past
// `max_listed` is destroyed, and neither protocol lists it again: that
// window stays out even once others close (keep such handles alive,
// unlisted, if a desktop ever has that many).

const std = @import("std");
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");
const ForeignWindow = @import("../frame.zig").ForeignWindow;
const log = std.log.scoped(.wayland);

pub const Error = Connection.Error || wire.Reader.Error;

/// Ids from here up are the compositor's to make (wl_display's spec).
const first_server_id = 0xff000000;

/// Which list is bound.
pub const Kind = enum { none, ext, wlr };

const op = struct {
    // ext_foreign_toplevel_list_v1
    const list_destroy = 1;
    const list_toplevel = 0; // events
    const list_finished = 1;
    // ext_foreign_toplevel_handle_v1
    const ext_destroy = 0;
    const ext_closed = 0; // events
    const ext_done = 1;
    const ext_title = 2;
    const ext_app_id = 3;
    // zwlr_foreign_toplevel_manager_v1: the same events as ext's list
    // zwlr_foreign_toplevel_handle_v1
    const wlr_activate = 4;
    const wlr_destroy = 7;
    const wlr_title = 0; // events
    const wlr_app_id = 1;
    const wlr_state = 4;
    const wlr_done = 5;
    const wlr_closed = 6;
};

/// A toplevel's properties: those shown, or those still to come at its
/// next `done`.
const Props = struct {
    title: [ForeignWindow.max_title]u8 = undefined,
    title_len: u16 = 0,
    app_id: [ForeignWindow.max_app_id]u8 = undefined,
    app_id_len: u8 = 0,
    state: ForeignWindow.Flags = .{},
};

const Entry = struct {
    /// The handle's object id.
    object: u32,
    id: ForeignWindow.Id,
    /// Its first `done` came: it is listed.
    ready: bool = false,
    shown: Props = .{},
    pending: Props = .{},
};

pub const Foreign = struct {
    kind: Kind = .none,
    /// The list (ext) or the manager (wlr); 0 before `watch`.
    id: u32 = 0,
    /// The compositor said the list is over: no new handles come.
    finished: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    /// The next `ForeignWindow.Id`.
    next_id: u32 = 1,
    /// Counts changes to what's listed: a frame shows each.
    changes: u32 = 0,
    /// Too many windows was logged.
    warned: bool = false,

    pub fn deinit(fo: *Foreign, gpa: std.mem.Allocator) void {
        fo.entries.deinit(gpa);
    }

    /// The list is bound: `id` of `kind`.
    pub fn watch(fo: *Foreign, kind: Kind, id: u32) void {
        fo.kind = kind;
        fo.id = id;
    }

    /// Takes the event if it is the list's or one of its handles'.
    pub fn handle(fo: *Foreign, c: *Connection, gpa: std.mem.Allocator, obj: u32, opcode: u16, r: *wire.Reader) (Error || error{OutOfMemory})!bool {
        if (fo.kind == .none or obj == 0) return false;
        if (obj == fo.id) {
            switch (opcode) {
                op.list_toplevel => try fo.add(c, gpa, try r.uint()),
                op.list_finished => if (!fo.finished) {
                    fo.finished = true;
                    // wlr's manager is destroyed by the compositor.
                    if (fo.kind == .ext) try c.request(fo.id, op.list_destroy, .{});
                },
                else => {},
            }
            return true;
        }
        const i = for (fo.entries.items, 0..) |e, k| {
            if (e.object == obj) break k;
        } else return false;
        const e = &fo.entries.items[i];
        const ext = fo.kind == .ext;
        if (opcode == @as(u16, if (ext) op.ext_closed else op.wlr_closed)) {
            try c.request(obj, @as(u16, if (ext) op.ext_destroy else op.wlr_destroy), .{});
            if (e.ready) fo.changes +%= 1;
            _ = fo.entries.orderedRemove(i);
        } else if (opcode == @as(u16, if (ext) op.ext_done else op.wlr_done)) {
            e.shown = e.pending;
            e.ready = true;
            fo.changes +%= 1;
        } else if (opcode == @as(u16, if (ext) op.ext_title else op.wlr_title)) {
            e.pending.title_len = @intCast(keep(&e.pending.title, try r.string()));
        } else if (opcode == @as(u16, if (ext) op.ext_app_id else op.wlr_app_id)) {
            e.pending.app_id_len = @intCast(keep(&e.pending.app_id, try r.string()));
        } else if (!ext and opcode == op.wlr_state) {
            const bytes = try r.array();
            var st: ForeignWindow.Flags = .{};
            var k: usize = 0;
            while (k + 4 <= bytes.len) : (k += 4) switch (std.mem.readInt(u32, bytes[k..][0..4], .native)) {
                0 => st.maximized = true,
                1 => st.minimized = true,
                2 => st.activated = true,
                3 => st.fullscreen = true,
                else => {},
            };
            e.pending.state = st;
        }
        return true;
    }

    /// A new handle: listed at its first `done`; past `max_listed`, or
    /// without memory for it, destroyed.
    fn add(fo: *Foreign, c: *Connection, gpa: std.mem.Allocator, object: u32) Error!void {
        const ext = fo.kind == .ext;
        // The compositor's own ids only, each once: else a handle could
        // name one of ours, or nothing.
        const listed = for (fo.entries.items) |e| {
            if (e.object == object) break true;
        } else false;
        if (object < first_server_id or listed) {
            log.info("a window list handle with id {d} refused", .{object});
            return;
        }
        c.objects.put(object, if (ext) .ext_foreign_toplevel_handle_v1 else .zwlr_foreign_toplevel_handle_v1);
        const room = fo.entries.items.len < ForeignWindow.max_listed;
        if (room) if (fo.entries.append(gpa, .{ .object = object, .id = @fromBackingInt(@intCast(fo.next_id)) })) {
            fo.next_id +%= 1;
            return;
        } else |_| {};
        if (!fo.warned) log.info("over {d} windows listed, or no memory for one: the rest aren't", .{ForeignWindow.max_listed});
        fo.warned = true;
        try c.request(object, @as(u16, if (ext) op.ext_destroy else op.wlr_destroy), .{});
    }

    /// The windows listed, in the order they came, copied into `arena`.
    pub fn list(fo: *const Foreign, arena: std.mem.Allocator) error{OutOfMemory}![]const ForeignWindow {
        var out: std.ArrayList(ForeignWindow) = .empty;
        for (fo.entries.items) |*e| if (e.ready) try out.append(arena, .{
            .id = e.id,
            .title = try arena.dupe(u8, e.shown.title[0..e.shown.title_len]),
            .app_id = try arena.dupe(u8, e.shown.app_id[0..e.shown.app_id_len]),
            .state = e.shown.state,
        });
        return out.items;
    }

    /// Asks the compositor to focus window `id` (wlr's activate, with
    /// `seat`): false when it can't (ext's list, no seat, not listed).
    pub fn activate(fo: *const Foreign, c: *Connection, id: ForeignWindow.Id, seat: u32) Connection.Error!bool {
        if (fo.kind != .wlr or seat == 0) return false;
        for (fo.entries.items) |e| if (e.id == id and e.ready) {
            try c.request(e.object, op.wlr_activate, .{seat});
            return true;
        };
        return false;
    }
};

/// `s` kept in `buf`: cut at a character when too long, nothing when it
/// isn't UTF-8 or there's none. Its length.
pub fn keep(buf: []u8, s: ?[]const u8) usize {
    const text = s orelse return 0;
    var n = @min(text.len, buf.len);
    if (n < text.len) {
        while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    }
    if (!std.unicode.utf8ValidateSlice(text[0..n])) return 0;
    @memcpy(buf[0..n], text[0..n]);
    return n;
}

test "#810: a string is cut at a character, and nothing when it isn't UTF-8" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(3, keep(&buf, "abc\xc3\xa9")); // é wouldn't fit whole
    try std.testing.expectEqualStrings("abc", buf[0..3]);
    try std.testing.expectEqual(4, keep(&buf, "abcdef"));
    try std.testing.expectEqual(0, keep(&buf, "a\xff"));
    try std.testing.expectEqual(0, keep(&buf, null));
}
