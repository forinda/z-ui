// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A top-level Wayland window: finds the compositor's globals, creates a
//! wl_surface with the xdg_toplevel role and runs the configure handshake.
//!
//! Wayland shows a surface only once a buffer is attached and committed;
//! that happens in the shm presenter, not here.
//!
//! Protocols: wayland.xml (wl_display, wl_registry, wl_compositor,
//! wl_surface), xdg-shell.xml (xdg_wm_base, xdg_surface, xdg_toplevel).

const std = @import("std");
const Connection = @import("Connection.zig");
const wire = @import("wire.zig");

const Window = @This();

/// Highest versions we speak. We bind min(ours, advertised).
pub const compositor_version = 6;
pub const wm_base_version = 6;

// ponytail: opcodes written by hand for the handful of messages we use.
// Generate them from the protocol XML once the list gets long.
const display_id = 1;
const op = struct {
    const display_sync = 0;
    const display_get_registry = 1;
    const display_error = 0; // event
    const registry_bind = 0;
    const registry_global = 0; // event
    const callback_done = 0; // event
    const compositor_create_surface = 0;
    const surface_destroy = 0;
    const surface_commit = 6;
    const wm_base_destroy = 0;
    const wm_base_get_xdg_surface = 2;
    const wm_base_pong = 3;
    const wm_base_ping = 0; // event
    const xdg_surface_destroy = 0;
    const xdg_surface_get_toplevel = 1;
    const xdg_surface_ack_configure = 4;
    const xdg_surface_configure = 0; // event
    const toplevel_destroy = 0;
    const toplevel_set_title = 2;
    const toplevel_configure = 0; // event
    const toplevel_close = 1; // event
};

conn: Connection,
registry: u32,
compositor: u32 = 0,
wm_base: u32 = 0,
surface: u32 = 0,
xdg_surface: u32 = 0,
toplevel: u32 = 0,

/// Size the compositor asked for in the last configure. 0 means "you
/// choose"; `open` replaces 0 with a default size.
width: i32 = 0,
height: i32 = 0,
/// Set once the compositor sent xdg_surface.configure and we acked it.
configured: bool = false,
/// The user asked to close the window (xdg_toplevel.close).
should_close: bool = false,

/// Id of the wl_callback of an in-flight roundtrip, 0 if none.
sync_callback: u32 = 0,

pub const Error = Connection.Error || error{ MissingGlobal, ProtocolError, Truncated };

pub const default_width = 800;
pub const default_height = 600;

/// Creates a top-level window on `conn`, which it takes ownership of
/// (closed by `close`, or here on error). Returns after the first
/// configure has been acked, so `width`/`height` are known.
pub fn open(conn: Connection, title: []const u8) Error!Window {
    var w: Window = .{ .conn = conn, .registry = 0 };
    errdefer w.conn.close();
    const c = &w.conn;

    // Globals: the registry announces them, the roundtrip waits until it
    // has announced all of them (global events are handled in `handle`).
    var globals: Globals = .{};
    w.registry = c.newId();
    try c.request(display_id, op.display_get_registry, .{w.registry});
    try w.roundtrip(&globals);
    const comp = globals.compositor orelse return error.MissingGlobal;
    const wm = globals.wm_base orelse return error.MissingGlobal;

    w.compositor = try w.bind(comp, "wl_compositor", compositor_version);
    w.wm_base = try w.bind(wm, "xdg_wm_base", wm_base_version);

    // A wl_surface becomes a window by getting the xdg_toplevel role.
    w.surface = c.newId();
    try c.request(w.compositor, op.compositor_create_surface, .{w.surface});
    w.xdg_surface = c.newId();
    try c.request(w.wm_base, op.wm_base_get_xdg_surface, .{ w.xdg_surface, w.surface });
    w.toplevel = c.newId();
    try c.request(w.xdg_surface, op.xdg_surface_get_toplevel, .{w.toplevel});
    try c.request(w.toplevel, op.toplevel_set_title, .{title});
    // Committing without a buffer asks the compositor for a configure.
    try c.request(w.surface, op.surface_commit, .{});

    while (!w.configured) try w.dispatchWith(&globals);
    if (w.width == 0) w.width = default_width;
    if (w.height == 0) w.height = default_height;
    return w;
}

/// Destroys the window's objects and closes the connection.
pub fn close(w: *Window) void {
    const c = &w.conn;
    // Best effort: the compositor may already be gone.
    if (w.toplevel != 0) c.request(w.toplevel, op.toplevel_destroy, .{}) catch {};
    if (w.xdg_surface != 0) c.request(w.xdg_surface, op.xdg_surface_destroy, .{}) catch {};
    if (w.surface != 0) c.request(w.surface, op.surface_destroy, .{}) catch {};
    if (w.wm_base != 0) c.request(w.wm_base, op.wm_base_destroy, .{}) catch {};
    c.close();
}

/// Blocks until the compositor sends something, then handles every
/// complete message received.
pub fn dispatch(w: *Window) Error!void {
    var globals: Globals = .{};
    try w.dispatchWith(&globals);
}

/// Registry names of the globals we need, filled in by global events.
const Globals = struct {
    compositor: ?Global = null,
    wm_base: ?Global = null,
};

const Global = struct { name: u32, version: u32 };

fn bind(w: *Window, g: Global, interface: []const u8, max_version: u32) Error!u32 {
    const id = w.conn.newId();
    try w.conn.request(w.registry, op.registry_bind, .{ g.name, interface, @min(g.version, max_version), id });
    return id;
}

/// Sends wl_display.sync and handles events until its callback fires:
/// everything the compositor sent before that is then processed.
fn roundtrip(w: *Window, globals: *Globals) Error!void {
    w.sync_callback = w.conn.newId();
    try w.conn.request(display_id, op.display_sync, .{w.sync_callback});
    while (w.sync_callback != 0) try w.dispatchWith(globals);
}

fn dispatchWith(w: *Window, globals: *Globals) Error!void {
    try w.conn.receive();
    while (w.conn.nextMessage()) |m| try w.handle(m, globals);
}

fn handle(w: *Window, m: Connection.Message, globals: *Globals) Error!void {
    var r = wire.Reader.init(m.bytes);
    const obj = m.header.object;
    const opcode = m.header.opcode;

    if (obj == display_id and opcode == op.display_error) {
        const object = try r.uint();
        const code = try r.uint();
        const msg = (try r.string()) orelse "";
        // warn, not err: the caller gets error.ProtocolError and decides.
        std.log.scoped(.wayland).warn("protocol error on object {d}, code {d}: {s}", .{ object, code, msg });
        return error.ProtocolError;
    } else if (obj == w.registry and opcode == op.registry_global) {
        const name = try r.uint();
        const interface = (try r.string()) orelse return;
        const version = try r.uint();
        const g: Global = .{ .name = name, .version = version };
        if (std.mem.eql(u8, interface, "wl_compositor")) globals.compositor = g;
        if (std.mem.eql(u8, interface, "xdg_wm_base")) globals.wm_base = g;
    } else if (obj == w.sync_callback and opcode == op.callback_done) {
        w.sync_callback = 0;
    } else if (obj == w.wm_base and opcode == op.wm_base_ping) {
        // Unanswered pings make the compositor mark us "not responding".
        try w.conn.request(w.wm_base, op.wm_base_pong, .{try r.uint()});
    } else if (obj == w.toplevel and opcode == op.toplevel_configure) {
        // Applied when the matching xdg_surface.configure arrives.
        w.width = try r.int();
        w.height = try r.int();
    } else if (obj == w.toplevel and opcode == op.toplevel_close) {
        w.should_close = true;
    } else if (obj == w.xdg_surface and opcode == op.xdg_surface_configure) {
        try w.conn.request(w.xdg_surface, op.xdg_surface_ack_configure, .{try r.uint()});
        w.configured = true;
    }
    // Everything else (wl_display.delete_id, surface enter/leave, ...) is
    // not needed yet and ignored.
}

const testing = std.testing;
const linux = std.os.linux;

/// Test helper: a scripted compositor on the other end of a socket pair,
/// running on its own thread. It answers like a real compositor (only
/// after the client's request) and records every request it receives.
const Fake = struct {
    server: Connection,
    client: Connection,
    thread: std.Thread = undefined,
    with_wm_base: bool = true,
    error_on_registry: bool = false,
    log: [64][64]u8 = undefined,
    log_len: usize = 0,

    fn init(f: *Fake) !void {
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
        f.client = .fromFd(sp[0]);
        f.server = .fromFd(sp[1]);
        f.thread = try std.Thread.spawn(.{}, run, .{f});
    }

    /// Waits for the client to disconnect, then closes the server end.
    fn join(f: *Fake) void {
        f.thread.join();
        f.server.close();
    }

    fn run(f: *Fake) void {
        f.serve() catch {};
    }

    fn serve(f: *Fake) !void {
        while (true) {
            const m = while (true) {
                if (f.server.nextMessage()) |m| break m;
                try f.server.receive(); // ends with error.Disconnected
            };
            @memcpy(f.log[f.log_len][0..@min(m.bytes.len, 64)], m.bytes[0..@min(m.bytes.len, 64)]);
            f.log_len += 1;
            var r = wire.Reader.init(m.bytes);
            const key = .{ m.header.object, m.header.opcode };
            if (key[0] == 1 and key[1] == 1) { // get_registry
                const registry = try r.uint();
                if (f.error_on_registry) {
                    try f.server.request(1, 0, .{ registry, @as(u32, 1), "bad thing" });
                    continue;
                }
                try f.server.request(registry, 0, .{ @as(u32, 1), "wl_compositor", 7 });
                try f.server.request(registry, 0, .{ @as(u32, 2), "wl_seat", 9 });
                if (f.with_wm_base) try f.server.request(registry, 0, .{ @as(u32, 3), "xdg_wm_base", 7 });
            } else if (key[0] == 1 and key[1] == 0) { // sync
                try f.server.request(try r.uint(), 0, .{@as(u32, 0)});
            } else if (key[1] == 6 and key[0] == 6) { // wl_surface(6).commit
                try f.server.request(8, 0, .{ @as(i32, 640), @as(i32, 480), "" }); // toplevel.configure
                try f.server.request(7, 0, .{@as(u32, 42)}); // xdg_surface.configure
            }
        }
    }

    /// Reader over the i-th recorded request, checking its target.
    fn logged(f: *Fake, i: usize, object: u32, opcode: u16) !wire.Reader {
        try testing.expect(i < f.log_len);
        const bytes: []const u8 = &f.log[i];
        const hdr: wire.Header = .{
            .object = std.mem.readInt(u32, bytes[0..4], .native),
            .opcode = @truncate(std.mem.readInt(u32, bytes[4..8], .native)),
            .size = @intCast(std.mem.readInt(u32, bytes[4..8], .native) >> 16),
        };
        try testing.expectEqual(object, hdr.object);
        try testing.expectEqual(opcode, hdr.opcode);
        return wire.Reader.init(bytes[0..@min(hdr.size, 64)]);
    }
};

test "open binds globals, assigns roles and acks the first configure" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(f.client, "hello");
    try testing.expectEqual(640, w.width);
    try testing.expectEqual(480, w.height);
    w.close();
    f.join();

    // Client ids: registry 2, sync callback 3, wl_compositor 4,
    // xdg_wm_base 5, wl_surface 6, xdg_surface 7, xdg_toplevel 8.
    _ = try f.logged(0, 1, 1); // wl_display.get_registry
    _ = try f.logged(1, 1, 0); // wl_display.sync
    var r = try f.logged(2, 2, 0); // wl_registry.bind compositor
    try testing.expectEqual(1, try r.uint());
    try testing.expectEqualStrings("wl_compositor", (try r.string()).?);
    try testing.expectEqual(Window.compositor_version, try r.uint());
    try testing.expectEqual(4, try r.uint());
    r = try f.logged(3, 2, 0); // wl_registry.bind xdg_wm_base
    try testing.expectEqual(3, try r.uint());
    try testing.expectEqualStrings("xdg_wm_base", (try r.string()).?);
    _ = try f.logged(4, 4, 0); // wl_compositor.create_surface
    _ = try f.logged(5, 5, 2); // xdg_wm_base.get_xdg_surface
    _ = try f.logged(6, 7, 1); // xdg_surface.get_toplevel
    r = try f.logged(7, 8, 2); // xdg_toplevel.set_title
    try testing.expectEqualStrings("hello", (try r.string()).?);
    _ = try f.logged(8, 6, 6); // wl_surface.commit (no buffer: asks for configure)
    r = try f.logged(9, 7, 4); // xdg_surface.ack_configure
    try testing.expectEqual(42, try r.uint());
}

test "ping is answered with pong" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(f.client, "t");
    try f.server.request(5, 0, .{@as(u32, 99)}); // xdg_wm_base.ping
    try w.dispatch();
    w.close();
    f.join();
    var r = try f.logged(10, 5, 3); // xdg_wm_base.pong, right after ack_configure
    try testing.expectEqual(99, try r.uint());
}

test "toplevel close sets should_close" {
    var f: Fake = .{ .server = undefined, .client = undefined };
    try f.init();
    var w = try Window.open(f.client, "t");
    try testing.expect(!w.should_close);
    try f.server.request(8, 1, .{}); // xdg_toplevel.close
    try w.dispatch();
    try testing.expect(w.should_close);
    w.close();
    f.join();
}

test "missing xdg_wm_base is an error" {
    var f: Fake = .{ .server = undefined, .client = undefined, .with_wm_base = false };
    try f.init();
    try testing.expectError(error.MissingGlobal, Window.open(f.client, "t"));
    f.join();
}

test "wl_display.error becomes ProtocolError" {
    var f: Fake = .{ .server = undefined, .client = undefined, .error_on_registry = true };
    try f.init();
    try testing.expectError(error.ProtocolError, Window.open(f.client, "t"));
    f.join();
}
