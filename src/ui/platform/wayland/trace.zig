// SPDX-License-Identifier: MIT

//! Wire trace: Wayland messages decoded into readable lines, like
//! libwayland's WAYLAND_DEBUG=1:
//!
//!     -> wl_surface@3.attach(wl_buffer@7, 0, 0)
//!     <- xdg_toplevel@9.configure(800, 600, [0 bytes])
//!
//! Each interface we use has its requests and events listed with an
//! argument signature, one letter per argument as in libwayland: `i` int,
//! `u` uint, `f` fixed, `s` string, `o` object, `n` new_id, `a` array,
//! `h` fd (sent out of band, no bytes). Names and signatures come from
//! the protocol XML:
//! https://gitlab.freedesktop.org/wayland/wayland/-/blob/main/protocol/wayland.xml
//! and wayland-protocols (xdg-shell, xdg-decoration, viewporter,
//! fractional-scale-v1, primary-selection-unstable-v1).
//!
//! `Objects` remembers which interface each live object id has, so a
//! message can be named. `Fmt` decodes only when printed, so a trace
//! line that the log filter drops costs nothing but the level check.

const std = @import("std");
const wire = @import("wire.zig");

/// The interfaces zui speaks.
pub const Interface = enum {
    wl_display,
    wl_registry,
    wl_callback,
    wl_compositor,
    wl_surface,
    wl_shm,
    wl_shm_pool,
    wl_buffer,
    xdg_wm_base,
    xdg_surface,
    xdg_toplevel,
    xdg_positioner,
    xdg_popup,
    wp_viewporter,
    wp_viewport,
    wp_fractional_scale_manager_v1,
    wp_fractional_scale_v1,
    wl_seat,
    wl_pointer,
    wl_keyboard,
    wp_cursor_shape_manager_v1,
    wp_cursor_shape_device_v1,
    wl_data_device_manager,
    wl_data_source,
    wl_data_device,
    wl_data_offer,
    zwp_primary_selection_device_manager_v1,
    zwp_primary_selection_device_v1,
    zwp_primary_selection_source_v1,
    zwp_primary_selection_offer_v1,
    zwp_text_input_manager_v3,
    zwp_text_input_v3,
    zxdg_decoration_manager_v1,
    zxdg_toplevel_decoration_v1,
    xdg_activation_v1,
    xdg_activation_token_v1,
    zxdg_exporter_v2,
    zxdg_exported_v2,
    xdg_wm_dialog_v1,
    xdg_dialog_v1,
    wl_touch,
    zwp_pointer_gestures_v1,
    zwp_pointer_gesture_swipe_v1,
    zwp_pointer_gesture_pinch_v1,
    zwp_tablet_manager_v2,
    zwp_tablet_seat_v2,
    zwp_tablet_v2,
    zwp_tablet_tool_v2,
    zwp_tablet_pad_v2,
    ext_foreign_toplevel_list_v1,
    ext_foreign_toplevel_handle_v1,
    zwlr_foreign_toplevel_manager_v1,
    zwlr_foreign_toplevel_handle_v1,
    wl_output,
    zwlr_layer_shell_v1,
    zwlr_layer_surface_v1,
    ext_session_lock_manager_v1,
    ext_session_lock_v1,
    ext_session_lock_surface_v1,
};

/// One request or event: its name and argument signature.
pub const Message = struct { name: []const u8, sig: []const u8 };

fn m(name: []const u8, sig: []const u8) Message {
    return .{ .name = name, .sig = sig };
}

/// Requests of `i`, indexed by opcode.
pub fn requests(i: Interface) []const Message {
    return switch (i) {
        .wl_display => comptime &.{ m("sync", "n"), m("get_registry", "n") },
        // bind's new_id has no fixed interface, so the wire carries the
        // interface name and version before the id.
        .wl_registry => comptime &.{m("bind", "usun")},
        .wl_callback => comptime &.{},
        .wl_compositor => comptime &.{ m("create_surface", "n"), m("create_region", "n") },
        .wl_surface => comptime &.{
            m("destroy", ""),           m("attach", "oii"),             m("damage", "iiii"),
            m("frame", "n"),            m("set_opaque_region", "o"),    m("set_input_region", "o"),
            m("commit", ""),            m("set_buffer_transform", "i"), m("set_buffer_scale", "i"),
            m("damage_buffer", "iiii"), m("offset", "ii"),
        },
        .wl_shm => comptime &.{ m("create_pool", "nhi"), m("release", "") },
        .wl_shm_pool => comptime &.{ m("create_buffer", "niiiiu"), m("destroy", ""), m("resize", "i") },
        .wl_buffer => comptime &.{m("destroy", "")},
        .xdg_wm_base => comptime &.{ m("destroy", ""), m("create_positioner", "n"), m("get_xdg_surface", "no"), m("pong", "u") },
        .xdg_surface => comptime &.{ m("destroy", ""), m("get_toplevel", "n"), m("get_popup", "noo"), m("set_window_geometry", "iiii"), m("ack_configure", "u") },
        .xdg_toplevel => comptime &.{
            m("destroy", ""),          m("set_parent", "o"),          m("set_title", "s"),
            m("set_app_id", "s"),      m("show_window_menu", "ouii"), m("move", "ou"),
            m("resize", "ouu"),        m("set_max_size", "ii"),       m("set_min_size", "ii"),
            m("set_maximized", ""),    m("unset_maximized", ""),      m("set_fullscreen", "o"),
            m("unset_fullscreen", ""), m("set_minimized", ""),
        },
        .xdg_positioner => comptime &.{
            m("destroy", ""),               m("set_size", "ii"),   m("set_anchor_rect", "iiii"),
            m("set_anchor", "u"),           m("set_gravity", "u"), m("set_constraint_adjustment", "u"),
            m("set_offset", "ii"),          m("set_reactive", ""), m("set_parent_size", "ii"),
            m("set_parent_configure", "u"),
        },
        .xdg_popup => comptime &.{ m("destroy", ""), m("grab", "ou"), m("reposition", "ou") },
        .wp_viewporter => comptime &.{ m("destroy", ""), m("get_viewport", "no") },
        .wp_viewport => comptime &.{ m("destroy", ""), m("set_source", "ffff"), m("set_destination", "ii") },
        .wp_fractional_scale_manager_v1 => comptime &.{ m("destroy", ""), m("get_fractional_scale", "no") },
        .wp_fractional_scale_v1 => comptime &.{m("destroy", "")},
        .wl_seat => comptime &.{ m("get_pointer", "n"), m("get_keyboard", "n"), m("get_touch", "n"), m("release", "") },
        .wl_pointer => comptime &.{ m("set_cursor", "uoii"), m("release", "") },
        .wl_keyboard => comptime &.{m("release", "")},
        .wp_cursor_shape_manager_v1 => comptime &.{ m("destroy", ""), m("get_pointer", "no"), m("get_tablet_tool_v2", "no") },
        .wp_cursor_shape_device_v1 => comptime &.{ m("destroy", ""), m("set_shape", "uu") },
        .wl_data_device_manager => comptime &.{ m("create_data_source", "n"), m("get_data_device", "no") },
        .wl_data_source => comptime &.{ m("offer", "s"), m("destroy", ""), m("set_actions", "u") },
        .wl_data_device => comptime &.{ m("start_drag", "ooou"), m("set_selection", "ou"), m("release", "") },
        .wl_data_offer => comptime &.{ m("accept", "us"), m("receive", "sh"), m("destroy", ""), m("finish", ""), m("set_actions", "uu") },
        .zwp_primary_selection_device_manager_v1 => comptime &.{ m("create_source", "n"), m("get_device", "no"), m("destroy", "") },
        .zwp_primary_selection_device_v1 => comptime &.{ m("set_selection", "ou"), m("destroy", "") },
        .zwp_primary_selection_source_v1 => comptime &.{ m("offer", "s"), m("destroy", "") },
        .zwp_primary_selection_offer_v1 => comptime &.{ m("receive", "sh"), m("destroy", "") },
        .zwp_text_input_manager_v3 => comptime &.{ m("destroy", ""), m("get_text_input", "no") },
        .zxdg_decoration_manager_v1 => comptime &.{ m("destroy", ""), m("get_toplevel_decoration", "no") },
        .zxdg_toplevel_decoration_v1 => comptime &.{ m("destroy", ""), m("set_mode", "u"), m("unset_mode", "") },
        .xdg_activation_v1 => comptime &.{ m("destroy", ""), m("get_activation_token", "n"), m("activate", "so") },
        .xdg_activation_token_v1 => comptime &.{ m("set_serial", "uo"), m("set_app_id", "s"), m("set_surface", "o"), m("commit", ""), m("destroy", "") },
        .zxdg_exporter_v2 => comptime &.{ m("destroy", ""), m("export_toplevel", "no") },
        .zxdg_exported_v2 => comptime &.{m("destroy", "")},
        .xdg_wm_dialog_v1 => comptime &.{ m("destroy", ""), m("get_xdg_dialog", "no") },
        .xdg_dialog_v1 => comptime &.{ m("destroy", ""), m("set_modal", ""), m("unset_modal", "") },
        .wl_touch => comptime &.{m("release", "")},
        .zwp_pointer_gestures_v1 => comptime &.{ m("get_swipe_gesture", "no"), m("get_pinch_gesture", "no"), m("release", "") },
        .zwp_pointer_gesture_swipe_v1, .zwp_pointer_gesture_pinch_v1 => comptime &.{m("destroy", "")},
        .zwp_tablet_manager_v2 => comptime &.{ m("get_tablet_seat", "no"), m("destroy", "") },
        .zwp_tablet_seat_v2, .zwp_tablet_v2 => comptime &.{m("destroy", "")},
        .zwp_tablet_tool_v2 => comptime &.{ m("set_cursor", "uoii"), m("destroy", "") },
        .zwp_tablet_pad_v2 => comptime &.{ m("set_feedback", "usu"), m("destroy", "") },
        .ext_foreign_toplevel_list_v1 => comptime &.{ m("stop", ""), m("destroy", "") },
        .ext_foreign_toplevel_handle_v1 => comptime &.{m("destroy", "")},
        .zwlr_foreign_toplevel_manager_v1 => comptime &.{m("stop", "")},
        .wl_output => comptime &.{m("release", "")},
        .zwlr_layer_shell_v1 => comptime &.{ m("get_layer_surface", "noous"), m("destroy", "") },
        .zwlr_layer_surface_v1 => comptime &.{
            m("set_size", "uu"),                  m("set_anchor", "u"),         m("set_exclusive_zone", "i"), m("set_margin", "iiii"),
            m("set_keyboard_interactivity", "u"), m("get_popup", "o"),          m("ack_configure", "u"),      m("destroy", ""),
            m("set_layer", "u"),                  m("set_exclusive_edge", "u"),
        },
        .ext_session_lock_manager_v1 => comptime &.{ m("destroy", ""), m("lock", "n") },
        .ext_session_lock_v1 => comptime &.{ m("destroy", ""), m("get_lock_surface", "noo"), m("unlock_and_destroy", "") },
        .ext_session_lock_surface_v1 => comptime &.{ m("destroy", ""), m("ack_configure", "u") },
        .zwlr_foreign_toplevel_handle_v1 => comptime &.{
            m("set_maximized", ""),   m("unset_maximized", ""),  m("set_minimized", ""),      m("unset_minimized", ""),
            m("activate", "o"),       m("close", ""),            m("set_rectangle", "oiiii"), m("destroy", ""),
            m("set_fullscreen", "o"), m("unset_fullscreen", ""),
        },
        .zwp_text_input_v3 => comptime &.{
            m("destroy", ""),                  m("enable", ""),                 m("disable", ""),
            m("set_surrounding_text", "sii"),  m("set_text_change_cause", "u"), m("set_content_type", "uu"),
            m("set_cursor_rectangle", "iiii"), m("commit", ""),
        },
    };
}

/// Events of `i`, indexed by opcode.
pub fn events(i: Interface) []const Message {
    return switch (i) {
        .wl_display => comptime &.{ m("error", "ous"), m("delete_id", "u") },
        .wl_registry => comptime &.{ m("global", "usu"), m("global_remove", "u") },
        .wl_callback => comptime &.{m("done", "u")},
        .wl_compositor, .wl_shm_pool => comptime &.{},
        .wl_surface => comptime &.{ m("enter", "o"), m("leave", "o"), m("preferred_buffer_scale", "i"), m("preferred_buffer_transform", "u") },
        .wl_shm => comptime &.{m("format", "u")},
        .wl_buffer => comptime &.{m("release", "")},
        .xdg_wm_base => comptime &.{m("ping", "u")},
        .xdg_surface => comptime &.{m("configure", "u")},
        .xdg_toplevel => comptime &.{ m("configure", "iia"), m("close", ""), m("configure_bounds", "ii"), m("wm_capabilities", "a") },
        .xdg_positioner => &.{},
        .xdg_popup => comptime &.{ m("configure", "iiii"), m("popup_done", ""), m("repositioned", "u") },
        .wp_viewporter, .wp_viewport, .wp_fractional_scale_manager_v1 => comptime &.{},
        .wp_fractional_scale_v1 => comptime &.{m("preferred_scale", "u")},
        .wl_seat => comptime &.{ m("capabilities", "u"), m("name", "s") },
        .wp_cursor_shape_manager_v1, .wp_cursor_shape_device_v1, .wl_data_device_manager, .zwp_primary_selection_device_manager_v1, .zwp_text_input_manager_v3, .zxdg_decoration_manager_v1, .xdg_activation_v1, .zxdg_exporter_v2, .xdg_wm_dialog_v1, .xdg_dialog_v1, .zwp_pointer_gestures_v1, .zwp_tablet_manager_v2 => &.{},
        .zwp_tablet_seat_v2 => comptime &.{ m("tablet_added", "n"), m("tool_added", "n"), m("pad_added", "n") },
        .zwp_tablet_v2 => comptime &.{ m("name", "s"), m("id", "uu"), m("path", "s"), m("done", ""), m("removed", ""), m("bustype", "u") },
        .zwp_tablet_tool_v2 => comptime &.{
            m("type", "u"),     m("hardware_serial", "uu"), m("hardware_id_wacom", "uu"), m("capability", "u"),
            m("done", ""),      m("removed", ""),           m("proximity_in", "uoo"),     m("proximity_out", ""),
            m("down", "u"),     m("up", ""),                m("motion", "ff"),            m("pressure", "u"),
            m("distance", "u"), m("tilt", "ff"),            m("rotation", "f"),           m("slider", "i"),
            m("wheel", "fi"),   m("button", "uuu"),         m("frame", "u"),
        },
        .ext_foreign_toplevel_list_v1, .zwlr_foreign_toplevel_manager_v1 => comptime &.{ m("toplevel", "n"), m("finished", "") },
        .wl_output => comptime &.{
            m("geometry", "iiiiissi"), m("mode", "uiii"), m("done", ""), m("scale", "i"), m("name", "s"), m("description", "s"),
        },
        .zwlr_layer_shell_v1, .ext_session_lock_manager_v1 => comptime &.{},
        .zwlr_layer_surface_v1 => comptime &.{ m("configure", "uuu"), m("closed", "") },
        .ext_session_lock_v1 => comptime &.{ m("locked", ""), m("finished", "") },
        .ext_session_lock_surface_v1 => comptime &.{m("configure", "uuu")},
        .ext_foreign_toplevel_handle_v1 => comptime &.{ m("closed", ""), m("done", ""), m("title", "s"), m("app_id", "s"), m("identifier", "s") },
        .zwlr_foreign_toplevel_handle_v1 => comptime &.{
            m("title", "s"), m("app_id", "s"), m("output_enter", "o"), m("output_leave", "o"),
            m("state", "a"), m("done", ""),    m("closed", ""),        m("parent", "o"),
        },
        .zwp_tablet_pad_v2 => comptime &.{
            m("group", "n"),    m("path", "s"),    m("buttons", "u"), m("done", ""),
            m("button", "uuu"), m("enter", "uoo"), m("leave", "uo"),  m("removed", ""),
        },
        .wl_touch => comptime &.{
            m("down", "uuoiff"), m("up", "uui"),    m("motion", "uiff"),    m("frame", ""),
            m("cancel", ""),     m("shape", "iff"), m("orientation", "if"),
        },
        .zwp_pointer_gesture_swipe_v1 => comptime &.{ m("begin", "uuou"), m("update", "uff"), m("end", "uui") },
        .zwp_pointer_gesture_pinch_v1 => comptime &.{ m("begin", "uuou"), m("update", "uffff"), m("end", "uui") },
        .zxdg_exported_v2 => comptime &.{m("handle", "s")},
        .xdg_activation_token_v1 => comptime &.{m("done", "s")},
        .zxdg_toplevel_decoration_v1 => comptime &.{m("configure", "u")},
        .zwp_text_input_v3 => comptime &.{
            m("enter", "o"),         m("leave", "o"),                    m("preedit_string", "sii"),
            m("commit_string", "s"), m("delete_surrounding_text", "uu"), m("done", "u"),
        },
        .wl_data_source => comptime &.{
            m("target", "s"),            m("send", "sh"),       m("cancelled", ""),
            m("dnd_drop_performed", ""), m("dnd_finished", ""), m("action", "u"),
        },
        .wl_data_device => comptime &.{
            m("data_offer", "n"), m("enter", "uoffo"), m("leave", ""),
            m("motion", "uff"),   m("drop", ""),       m("selection", "o"),
        },
        .wl_data_offer => comptime &.{ m("offer", "s"), m("source_actions", "u"), m("action", "u") },
        .zwp_primary_selection_device_v1 => comptime &.{ m("data_offer", "n"), m("selection", "o") },
        .zwp_primary_selection_source_v1 => comptime &.{ m("send", "sh"), m("cancelled", "") },
        .zwp_primary_selection_offer_v1 => comptime &.{m("offer", "s")},
        .wl_pointer => comptime &.{
            m("enter", "uoff"),       m("leave", "uo"),                   m("motion", "uff"),
            m("button", "uuuu"),      m("axis", "uuf"),                   m("frame", ""),
            m("axis_source", "u"),    m("axis_stop", "uu"),               m("axis_discrete", "ui"),
            m("axis_value120", "ui"), m("axis_relative_direction", "uu"),
        },
        .wl_keyboard => comptime &.{
            m("keymap", "uhu"), m("enter", "uoa"),       m("leave", "uo"),
            m("key", "uuuu"),   m("modifiers", "uuuuu"), m("repeat_info", "ii"),
        },
    };
}

/// Which interface each live object id has. Ids not listed (table full,
/// or never told) print as `@id`.
pub const Objects = struct {
    slots: [capacity]Slot = @splat(.{ .id = 0, .interface = .wl_display }),

    const capacity = 64;
    const Slot = struct { id: u32, interface: Interface };

    /// Records that object `id` has interface `i`.
    pub fn put(o: *Objects, id: u32, i: Interface) void {
        if (id == 0) return;
        for (&o.slots) |*slot| {
            if (slot.id == 0 or slot.id == id) {
                slot.* = .{ .id = id, .interface = i };
                return;
            }
        }
        // ponytail: a full table forgets new objects (they trace as @id);
        // grow it if a trace shows that, 64 live objects is plenty today.
    }

    /// The interface of `id`, if known. wl_display (id 1) always is.
    pub fn get(o: *const Objects, id: u32) ?Interface {
        if (id == 1) return .wl_display;
        if (id == 0) return null;
        for (o.slots) |slot| if (slot.id == id) return slot.interface;
        return null;
    }

    /// Forgets `id` (after wl_display.delete_id).
    pub fn remove(o: *Objects, id: u32) void {
        if (id == 0) return;
        for (&o.slots) |*slot| if (slot.id == id) {
            slot.id = 0;
        };
    }
};

/// Which way a message goes, which picks the request or event table.
pub const Direction = enum { request, event };

/// Formats one encoded message (header included) with `{f}`.
pub const Fmt = struct {
    objects: *const Objects,
    msg: []const u8,
    direction: Direction,

    pub fn format(f: Fmt, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const h = (wire.Header.parse(f.msg) catch null) orelse return w.writeAll("<malformed>");
        const msg = f.msg[0..h.size];
        const interface = f.objects.get(h.object);
        try f.object(w, h.object);
        const list = if (interface) |i| (if (f.direction == .request) requests(i) else events(i)) else &.{};
        if (h.opcode >= list.len) {
            return w.print(".{t} {d} ({d} bytes)", .{ f.direction, h.opcode, msg.len - wire.Header.len });
        }
        const message = list[h.opcode];
        try w.print(".{s}(", .{message.name});
        var r = wire.Reader.init(msg);
        for (message.sig, 0..) |c, n| {
            if (n > 0) try w.writeAll(", ");
            f.argument(w, &r, c) catch |err| switch (err) {
                error.Truncated => {
                    try w.writeAll("<truncated>");
                    break;
                },
                error.WriteFailed => return error.WriteFailed,
            };
        }
        try w.writeAll(")");
    }

    /// A compositor string in quotes, with quotes, backslashes and
    /// control bytes escaped so it can't drive the terminal.
    fn quoted(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
        try w.writeByte('"');
        for (s) |c| switch (c) {
            '"', '\\' => try w.print("\\{c}", .{c}),
            0...0x1f, 0x7f => try w.print("\\x{x:0>2}", .{c}),
            else => try w.writeByte(c),
        };
        try w.writeByte('"');
    }

    fn object(f: Fmt, w: *std.Io.Writer, id: u32) std.Io.Writer.Error!void {
        if (id == 0) return w.writeAll("null");
        if (f.objects.get(id)) |i| try w.writeAll(@tagName(i));
        try w.print("@{d}", .{id});
    }

    fn argument(f: Fmt, w: *std.Io.Writer, r: *wire.Reader, c: u8) (wire.Reader.Error || std.Io.Writer.Error)!void {
        switch (c) {
            'i' => try w.print("{d}", .{try r.int()}),
            'u' => try w.print("{d}", .{try r.uint()}),
            'f' => try w.print("{d}", .{(try r.fixed()).toFloat()}),
            's' => if (try r.string()) |s| try quoted(w, s) else try w.writeAll("null"),
            'o' => try f.object(w, try r.uint()),
            'n' => {
                try w.writeAll("new id ");
                try f.object(w, try r.uint());
            },
            'a' => try w.print("[{d} bytes]", .{(try r.array()).len}),
            'h' => try w.writeAll("fd"),
            else => unreachable, // signatures are ours; a test checks the letters
        }
    }
};

const testing = std.testing;

fn expectTrace(objects: *const Objects, direction: Direction, msg: []const u8, want: []const u8) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{Fmt{ .objects = objects, .msg = msg, .direction = direction }});
    try testing.expectEqualStrings(want, w.buffered());
}

test "requests decode with names, object types and every argument kind" {
    var objects: Objects = .{};
    objects.put(3, .wl_surface);
    objects.put(7, .wl_buffer);
    objects.put(9, .xdg_toplevel);
    objects.put(2, .wl_registry);
    var buf: [128]u8 = undefined;

    var w = wire.Writer.begin(&buf, 3, 1); // wl_surface.attach(buffer, x, y)
    w.uint(7);
    w.int(-2);
    w.int(5);
    try expectTrace(&objects, .request, w.finish(), "wl_surface@3.attach(wl_buffer@7, -2, 5)");

    w = wire.Writer.begin(&buf, 9, 2); // xdg_toplevel.set_title(title)
    w.string("hi");
    try expectTrace(&objects, .request, w.finish(), "xdg_toplevel@9.set_title(\"hi\")");

    w = wire.Writer.begin(&buf, 2, 0); // wl_registry.bind(name, interface, version, id)
    w.uint(1);
    w.string("wl_compositor");
    w.uint(6);
    w.uint(4);
    try expectTrace(&objects, .request, w.finish(), "wl_registry@2.bind(1, \"wl_compositor\", 6, new id @4)");

    objects.put(10, .wl_callback);
    w = wire.Writer.begin(&buf, 3, 3); // wl_surface.frame(callback): interface known
    w.uint(10);
    try expectTrace(&objects, .request, w.finish(), "wl_surface@3.frame(new id wl_callback@10)");
}

test "control bytes in strings are escaped" {
    var objects: Objects = .{};
    var buf: [64]u8 = undefined;
    var w = wire.Writer.begin(&buf, 1, 0); // wl_display.error with an escape sequence
    w.uint(0);
    w.uint(1);
    w.string("a\x1b[2Jb\"c\\");
    try expectTrace(&objects, .event, w.finish(), "wl_display@1.error(null, 1, \"a\\x1b[2Jb\\\"c\\\\\")");
}

test "events decode, including arrays, fixed and null objects" {
    var objects: Objects = .{};
    objects.put(9, .xdg_toplevel);
    objects.put(3, .wl_surface);
    var buf: [128]u8 = undefined;

    var w = wire.Writer.begin(&buf, 9, 0); // xdg_toplevel.configure(width, height, states)
    w.int(800);
    w.int(600);
    w.array(&.{ 1, 0, 0, 0 });
    try expectTrace(&objects, .event, w.finish(), "xdg_toplevel@9.configure(800, 600, [4 bytes])");

    w = wire.Writer.begin(&buf, 3, 0); // wl_surface.enter(output): unknown output object
    w.uint(12);
    try expectTrace(&objects, .event, w.finish(), "wl_surface@3.enter(@12)");

    w = wire.Writer.begin(&buf, 1, 0); // wl_display.error(object, code, message)
    w.uint(0);
    w.uint(2);
    w.string("bad");
    try expectTrace(&objects, .event, w.finish(), "wl_display@1.error(null, 2, \"bad\")");
}

test "seat and pointer events decode" {
    var objects: Objects = .{};
    objects.put(20, .wl_pointer);
    objects.put(21, .wl_seat);
    var buf: [64]u8 = undefined;
    var w = wire.Writer.begin(&buf, 20, 2); // wl_pointer.motion(time, x, y)
    w.uint(5);
    w.fixed(.fromFloat(1.5));
    w.fixed(.fromFloat(-2));
    try expectTrace(&objects, .event, w.finish(), "wl_pointer@20.motion(5, 1.5, -2)");
    w = wire.Writer.begin(&buf, 20, 9); // wl_pointer.axis_value120(axis, value120)
    w.uint(0);
    w.int(-120);
    try expectTrace(&objects, .event, w.finish(), "wl_pointer@20.axis_value120(0, -120)");
    w = wire.Writer.begin(&buf, 21, 0); // wl_seat.get_pointer(id)
    w.uint(20);
    try expectTrace(&objects, .request, w.finish(), "wl_seat@21.get_pointer(new id wl_pointer@20)");
}

test "unknown objects and opcodes, and malformed arguments, still print" {
    var objects: Objects = .{};
    objects.put(3, .wl_surface);
    var buf: [64]u8 = undefined;
    var w = wire.Writer.begin(&buf, 40, 5);
    w.uint(1);
    try expectTrace(&objects, .event, w.finish(), "@40.event 5 (4 bytes)");
    w = wire.Writer.begin(&buf, 3, 99);
    try expectTrace(&objects, .request, w.finish(), "wl_surface@3.request 99 (0 bytes)");
    w = wire.Writer.begin(&buf, 3, 1); // attach, but no arguments
    try expectTrace(&objects, .request, w.finish(), "wl_surface@3.attach(<truncated>)");
}

test "objects are remembered until removed" {
    var objects: Objects = .{};
    try testing.expectEqual(Interface.wl_display, objects.get(1).?);
    objects.put(5, .wl_callback);
    try testing.expectEqual(Interface.wl_callback, objects.get(5).?);
    objects.remove(5);
    try testing.expectEqual(null, objects.get(5));
    try testing.expectEqual(null, objects.get(0));
}

test "every signature uses only known argument letters" {
    for (std.enums.values(Interface)) |i| {
        for ([_][]const Message{ requests(i), events(i) }) |list| for (list) |message| {
            for (message.sig) |c| try testing.expect(std.mem.indexOfScalar(u8, "iufsonah", c) != null);
        };
    }
    try testing.expect(requests(.wl_surface).len == 11);
}
