// SPDX-License-Identifier: MIT

//! `zui.Window` on Linux: the system's window, Wayland's or X11's,
//! picked as it opens (`Window.openFromEnv`). Wayland is tried first;
//! when there is none (no compositor, a socket the app may not open, one
//! lacking a global zui needs) and `$DISPLAY` is set, an X server. An
//! X session, or Xwayland where Wayland won't do, runs the same app.
//! `ZUI_BACKEND=wayland` or `x11` forces one (any other value is warned
//! of and ignored).
//!
//! `Ui.run` takes the union and drives the backend inside (it unwraps it
//! once, so each backend's own methods are what it sees). What apps call
//! on their window themselves is forwarded here, to the backend that has
//! it: `close`, `setAppId`, `setTitle`, `setSize`, `setLimits`,
//! `request`, `activate`, `setComposeEnv`. Code reaching for a backend's
//! own fields or methods switches on the union (`.wayland`, `.x11`).
//!
//! Several windows (#929 on X11) are the backend's own: `Ui.run` opens
//! them with the backend's `openWindow` (another window on the same
//! connection), makes dialogs with its `setDialog` and, when the main
//! window closes first, keeps the connection for the others with its
//! `retire`; `Ui.platformWindow` gives one as a `Ref`. An app of layer
//! or lock surfaces alone (#925) connects with `connectFromEnv`:
//! Wayland only.
//!
//! Linux only: elsewhere `zui.Window` is another type (root.zig).

const std = @import("std");
const Wayland = @import("wayland/Window.zig");
const X11 = @import("x11/Window.zig");
const WindowFrame = @import("frame.zig");
const log = std.log.scoped(.x11);

/// The window `Ui.run` draws into: a Wayland toplevel or an X11 window.
pub const Window = union(enum) {
    wayland: Wayland,
    x11: X11,

    /// Marks the union for `Ui.run`, which unwraps it.
    pub const system_window = {};

    /// A backend's window, as `Ui.platformWindow(zui.Window, id)` gives
    /// another window `run` opened.
    pub const Ref = union(enum) {
        wayland: *Wayland,
        x11: *X11,
    };

    /// What `openFromEnv` says about a Wayland failure beyond its error.
    pub const Diagnostics = Wayland.Diagnostics;

    /// What `openFromEnv` fails with: Wayland's errors and X11's.
    pub const OpenError = Wayland.Error || X11.OpenError || error{ NoDisplay, NameTooLong, ConnectionRefused, AccessDenied };

    /// A backend `ZUI_BACKEND` may name.
    pub const Backend = enum { wayland, x11 };

    /// Opens a window titled `title` on the system the environment
    /// names: Wayland's compositor (`Wayland.openFromEnv`), else, when
    /// that finds none and `$DISPLAY` is set, the X server
    /// (`X11.openFromEnv`). The error is Wayland's unless Wayland had no
    /// display at all (`NoDisplay`): then X11's. `diag` as Wayland's.
    pub fn openFromEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, diag: ?*Diagnostics) OpenError!Window {
        return openIn(gpa, env, title, diag, @import("x11/Connection.zig").socket_dir);
    }

    /// A connection with no main window (#925: an app of layer
    /// surfaces or a session lock alone, `Wayland.connectFromEnv`):
    /// Wayland's only, as X11 has neither; no fallback to `$DISPLAY`.
    /// `ZUI_BACKEND=x11` is `Unsupported` (logged at info).
    pub fn connectFromEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, diag: ?*Diagnostics) OpenError!Window {
        if (forced(env) == .x11) {
            log.info("ZUI_BACKEND=x11: X11 has no layer or lock surfaces", .{});
            return error.Unsupported;
        }
        return .{ .wayland = try Wayland.connectFromEnv(gpa, env, diag) };
    }

    /// `openFromEnv` with the X server's sockets in `x11_dir` (tests).
    fn openIn(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, diag: ?*Diagnostics, x11_dir: []const u8) OpenError!Window {
        switch (forced(env)) {
            .wayland => return .{ .wayland = try Wayland.openFromEnv(gpa, env, title, diag) },
            .x11 => return .{ .x11 = try X11.openFromEnvIn(gpa, env, title, x11_dir) },
            .either => {},
        }
        const first = Wayland.openFromEnv(gpa, env, title, diag);
        if (first) |w| return .{ .wayland = w } else |e| {
            const display = env.get("DISPLAY") orelse "";
            if (!fallsBack(e) or display.len == 0) return e;
            if (X11.openFromEnvIn(gpa, env, title, x11_dir)) |w| {
                log.info("no Wayland ({t}): on the X server at {s}", .{ e, display });
                return .{ .x11 = w };
            } else |x| {
                if (e == error.NoDisplay) return x;
                log.info("no X11 either: {t}", .{x});
                return e;
            }
        }
    }

    /// The Wayland failures after which X11 is tried: no compositor
    /// answering, one the app may not use, or one lacking what zui needs.
    pub fn fallsBack(e: anyerror) bool {
        return e == error.NoDisplay or e == error.ConnectionRefused or e == error.AccessDenied or e == error.MissingGlobal;
    }

    /// The backend `ZUI_BACKEND` forces, `.either` when it's unset or
    /// names none (warned of).
    pub fn forced(env: *const std.process.Environ.Map) enum { wayland, x11, either } {
        const v = env.get("ZUI_BACKEND") orelse return .either;
        if (v.len == 0) return .either;
        const b = std.meta.stringToEnum(Backend, v) orelse {
            log.warn("ZUI_BACKEND={s} is neither wayland nor x11: ignored", .{v});
            return .either;
        };
        return switch (b) {
            .wayland => .wayland,
            .x11 => .x11,
        };
    }

    /// Which backend it is.
    pub fn backend(w: *const Window) Backend {
        return switch (w.*) {
            .wayland => .wayland,
            .x11 => .x11,
        };
    }

    /// Closes the window and its connection.
    pub fn close(w: *Window) void {
        switch (w.*) {
            inline else => |*b| b.close(),
        }
    }

    /// The app's id (`setAppId` of the backend).
    pub fn setAppId(w: *Window, id: []const u8) !void {
        switch (w.*) {
            inline else => |*b| try b.setAppId(id),
        }
    }

    /// The window's title.
    pub fn setTitle(w: *Window, title: []const u8) !void {
        switch (w.*) {
            inline else => |*b| try b.setTitle(title),
        }
    }

    /// The size asked for (before `Ui.run`: the size it opens at).
    pub fn setSize(w: *Window, width: i32, height: i32) !void {
        switch (w.*) {
            inline else => |*b| try b.setSize(width, height),
        }
    }

    /// The smallest and largest size allowed.
    pub fn setLimits(w: *Window, limits: WindowFrame.Limits) !void {
        switch (w.*) {
            inline else => |*b| try b.setLimits(limits),
        }
    }

    /// A window request (maximize, fullscreen...); nothing on X11 yet
    /// (#791).
    pub fn request(w: *Window, r: WindowFrame.Request) !void {
        switch (w.*) {
            inline else => |*b| if (@hasDecl(@TypeOf(b.*), "request")) try b.request(r),
        }
    }

    /// To the front with a launcher's activation token; nothing on X11
    /// yet (#791: _NET_ACTIVE_WINDOW).
    pub fn activate(w: *Window, token: []const u8) !void {
        switch (w.*) {
            inline else => |*b| if (@hasDecl(@TypeOf(b.*), "activate")) try b.activate(token),
        }
    }

    /// #931: to the front for another launch: a backend telling a
    /// startup id from a token picks (X11: the startup id, its time and
    /// "remove:"), else `activate` with the token.
    pub fn activateLaunch(w: *Window, token: []const u8, startup_id: []const u8) !void {
        switch (w.*) {
            inline else => |*b| if (@hasDecl(@TypeOf(b.*), "activateLaunch"))
                try b.activateLaunch(token, startup_id)
            else if (token.len > 0 and @hasDecl(@TypeOf(b.*), "activate"))
                try b.activate(token),
        }
    }

    /// Where Compose sequences are read from; nothing on X11 yet (#790).
    pub fn setComposeEnv(w: *Window, env: @import("wayland/compose.zig").Env) void {
        switch (w.*) {
            inline else => |*b| if (@hasDecl(@TypeOf(b.*), "setComposeEnv")) b.setComposeEnv(env),
        }
    }
};

const testing = std.testing;

test "x11: the backend: ZUI_BACKEND forces one, an unknown one is ignored" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(.either, Window.forced(&env));
    try env.put("ZUI_BACKEND", "x11");
    try testing.expectEqual(.x11, Window.forced(&env));
    try env.put("ZUI_BACKEND", "wayland");
    try testing.expectEqual(.wayland, Window.forced(&env));
    try env.put("ZUI_BACKEND", "");
    try testing.expectEqual(.either, Window.forced(&env));
    try env.put("ZUI_BACKEND", "windows");
    try testing.expectEqual(.either, Window.forced(&env));
    for ([_]anyerror{ error.NoDisplay, error.ConnectionRefused, error.AccessDenied, error.MissingGlobal }) |e| try testing.expect(Window.fallsBack(e));
    for ([_]anyerror{ error.OutOfMemory, error.ProtocolError, error.NameTooLong }) |e| try testing.expect(!Window.fallsBack(e));
}

test "x11: no Wayland, then X11 when $DISPLAY is set; its error when Wayland had no display" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    // Neither: Wayland's NoDisplay.
    try testing.expectError(error.NoDisplay, Window.openFromEnv(testing.allocator, &env, "t", null));
    // A display number nothing serves: X11's answer.
    try env.put("DISPLAY", ":98765");
    try testing.expectError(error.ConnectionRefused, Window.openFromEnv(testing.allocator, &env, "t", null));
    try env.put("DISPLAY", "box:0");
    try testing.expectError(error.RemoteDisplay, Window.openFromEnv(testing.allocator, &env, "t", null));
    // #928: a TCP display nothing listens at (a port bound, not listening).
    {
        const T = @import("x11/test_server.zig");
        const closed = try T.tcpListener(.{ .ip4 = .{ 127, 0, 0, 1 } }, 0, false);
        defer _ = std.os.linux.close(closed);
        const port = try T.localPort(closed);
        if (port >= 6000) {
            var buf: [32]u8 = undefined;
            try env.put("DISPLAY", try std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{port - 6000}));
            try testing.expectError(error.ConnectionRefused, Window.openFromEnv(testing.allocator, &env, "t", null));
        }
    }
    // Forced to Wayland: X11 never tried.
    try env.put("ZUI_BACKEND", "wayland");
    try testing.expectError(error.NoDisplay, Window.openFromEnv(testing.allocator, &env, "t", null));
    // Forced to X11 with no $DISPLAY.
    try env.put("ZUI_BACKEND", "x11");
    _ = env.swapRemove("DISPLAY");
    try testing.expectError(error.NoDisplay, Window.openFromEnv(testing.allocator, &env, "t", null));
    // A Wayland failure that isn't "none there" is Wayland's, X11 untried:
    // a socket path too long.
    _ = env.swapRemove("ZUI_BACKEND");
    try env.put("DISPLAY", ":98765");
    const long: [200]u8 = @splat('a');
    try env.put("XDG_RUNTIME_DIR", &long);
    try testing.expectError(error.NameTooLong, Window.openFromEnv(testing.allocator, &env, "t", null));
    // Forced to X11: Wayland never tried.
    try env.put("ZUI_BACKEND", "x11");
    try testing.expectError(error.ConnectionRefused, Window.openFromEnv(testing.allocator, &env, "t", null));
}

test "x11: no compositor in $XDG_RUNTIME_DIR: the X server at $DISPLAY, with the Xauthority cookie" {
    const linux = std.os.linux;
    const Fake = @import("x11/test_server.zig").Fake;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var host: linux.utsname = undefined;
    _ = linux.uname(&host);
    const name = std.mem.sliceTo(&host.nodename, 0);
    var xa: std.ArrayList(u8) = .empty;
    defer xa.deinit(testing.allocator);
    for ([_][]const u8{ "\x01\x00", name, "4", "MIT-MAGIC-COOKIE-1", "fedcba9876543210" }, 0..) |part, k| {
        if (k > 0) try xa.appendSlice(testing.allocator, &.{ @intCast(part.len >> 8), @truncate(part.len) });
        try xa.appendSlice(testing.allocator, part);
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "xauth", .data = xa.items });
    var path_buf: [128]u8 = undefined;
    const f = try Fake.startAt(.{}, dir, 4);
    defer f.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", dir); // no wayland-0 there
    try env.put("DISPLAY", ":4");
    try env.put("XAUTHORITY", try std.fmt.bufPrint(&path_buf, "{s}/xauth", .{dir}));
    var w = try Window.openIn(testing.allocator, &env, "t", null, dir);
    defer w.close();
    try testing.expectEqual(.x11, w.backend());
    try f.waitSetup();
    try testing.expectEqualStrings("fedcba9876543210", f.cookie());
}

test "#925: connectFromEnv is Wayland's alone: forced to X11 Unsupported, no fallback to $DISPLAY" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DISPLAY", ":98765");
    try testing.expectError(error.NoDisplay, Window.connectFromEnv(testing.allocator, &env, null));
    try env.put("ZUI_BACKEND", "x11");
    try testing.expectError(error.Unsupported, Window.connectFromEnv(testing.allocator, &env, null));
    try env.put("ZUI_BACKEND", "wayland");
    try testing.expectError(error.NoDisplay, Window.connectFromEnv(testing.allocator, &env, null));
}

test "x11: the union forwards what apps call, and WindowState reads through it" {
    const Fake = @import("x11/test_server.zig").Fake;
    const Connection = @import("x11/Connection.zig");
    const WindowState = @import("../core/WindowState.zig");
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w: Window = .{ .x11 = try X11.open(testing.allocator, c, "t") };
    defer w.close();
    f.flusher = w.x11.conn;
    try testing.expectEqual(.x11, w.backend());
    try w.setAppId("org.example.T");
    try w.setTitle("Two");
    try w.setLimits(.{ .min_width = 10 });
    try w.activate("token"); // no window manager: nothing
    try w.request(.maximize);
    w.setComposeEnv(.{});
    try WindowState.apply(.{ .width = 300, .height = 200, .maximized = true }, &w);
    try testing.expectEqual(300, w.x11.width);
    const ws = WindowState.of(&w);
    try testing.expectEqual(WindowState{ .width = 300, .height = 200, .maximized = false }, ws);
    try testing.expectError(error.InvalidAppId, w.setAppId("bad id"));
    try f.waitSeq(w.x11.conn.sent);
    try testing.expectEqual(1, f.count(12, null)); // the size, as ConfigureWindow
    try testing.expect(f.atom("_NET_WM_NAME") != 0);
}

test "x11: Ui.run draws on the X server through zui.Window and ends at WM_DELETE_WINDOW" {
    const Fake = @import("x11/test_server.zig").Fake;
    const Connection = @import("x11/Connection.zig");
    const Ui = @import("../core/Ui.zig");
    const f = try Fake.start(.{});
    defer f.stop();
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w: Window = .{ .x11 = try X11.open(testing.allocator, c, "t") };
    defer w.close();
    f.flusher = w.x11.conn;
    try w.setAppId("org.example.Run");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fake: *Fake,
        window: u32,
        frames: u32 = 0,
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            try fr.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = fr.width, .h = fr.height }, .color = .hex(0x336699) } });
            app.frames += 1;
            if (app.frames != 1) return;
            // The user closes it from the window manager.
            var del: [32]u8 = @splat(0);
            del[0] = 33;
            del[1] = 32;
            std.mem.writeInt(u32, del[4..8], app.window, .little);
            std.mem.writeInt(u32, del[8..12], app.fake.atom("WM_PROTOCOLS"), .little);
            std.mem.writeInt(u32, del[12..16], app.fake.atom("WM_DELETE_WINDOW"), .little);
            app.fake.send(&del);
        }
    };
    var app: App = .{ .fake = f, .window = w.x11.window };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.frames >= 2); // the frame shown, and the close's
    try f.waitSeq(w.x11.conn.sent);
    try testing.expectEqual(1, f.count(8, null)); // mapped
    try testing.expectEqual(1, f.count(@import("x11/test_server.zig").shm_major, 3)); // one frame, in shared memory
    // The pixels the server was given.
    const shared = std.os.linux.mmap(null, 4, .{ .READ = true }, .{ .TYPE = .SHARED }, f.shm_fd, 0);
    defer _ = std.os.linux.munmap(@ptrFromInt(shared), 4);
    try testing.expectEqual(0xff336699, @as(*const u32, @ptrFromInt(shared)).*);
}

test "x11: Ui.run hears the X server's keys and focus through zui.Window" {
    const Fake = @import("x11/test_server.zig").Fake;
    const Connection = @import("x11/Connection.zig");
    const Ui = @import("../core/Ui.zig");
    const f = try Fake.start(.{ .shm = false });
    defer f.stop();
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w: Window = .{ .x11 = try X11.open(testing.allocator, c, "t") };
    defer w.close();
    f.flusher = w.x11.conn;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fake: *Fake,
        window: u32,
        frames: u32 = 0,
        typed: bool = false,
        focused: bool = false,
        unfocused_first: bool = false,
        fn x(app: *@This(), code: u8, detail: u8, at: usize) void {
            var b: [32]u8 = @splat(0);
            b[0] = code;
            b[1] = detail;
            std.mem.writeInt(u32, b[at..][0..4], app.window, .little);
            app.fake.send(&b);
        }
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            app.frames += 1;
            for (fr.events) |e| if (e == .text and e.text.len == 1 and e.text.bytes[0] == 'a') {
                app.typed = true;
            };
            if (app.frames == 1) {
                app.unfocused_first = !fr.focused;
                app.x(9, 3, 4); // FocusIn
                app.x(2, 38, 12); // the a key, down
                app.x(3, 38, 12); // and up
            } else if (app.typed and !app.focused) {
                app.focused = fr.focused;
                var del: [32]u8 = @splat(0);
                del[0] = 33;
                del[1] = 32;
                std.mem.writeInt(u32, del[4..8], app.window, .little);
                std.mem.writeInt(u32, del[8..12], app.fake.atom("WM_PROTOCOLS"), .little);
                std.mem.writeInt(u32, del[12..16], app.fake.atom("WM_DELETE_WINDOW"), .little);
                app.fake.send(&del);
            }
        }
    };
    var app: App = .{ .fake = f, .window = w.x11.window };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.typed);
    try testing.expect(app.unfocused_first and app.focused);
}

test "x11: Ui.run copies to CLIPBOARD and answers a paster, then pastes another client's text, through zui.Window" {
    const T = @import("x11/test_server.zig");
    const Connection = @import("x11/Connection.zig");
    const Ui = @import("../core/Ui.zig");
    const f = try T.Fake.start(.{ .shm = false, .offer = "from the owner" });
    defer f.stop();
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w: Window = .{ .x11 = try X11.open(testing.allocator, c, "t") };
    defer w.close();
    f.flusher = w.x11.conn;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fake: *T.Fake,
        x: *X11,
        frames: u32 = 0,
        copied: ?Ui.Clipboard.Copied = null,
        pasted: bool = false,
        started: std.Io.Timestamp = .zero,
        fn key(app: *@This(), code: u8, time: u32) void {
            var b: [32]u8 = @splat(0);
            b[0] = code;
            b[1] = 38; // a
            std.mem.writeInt(u32, b[4..8], time, .little);
            std.mem.writeInt(u32, b[12..16], app.x.window, .little);
            app.fake.send(&b);
        }
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            app.frames += 1;
            if (app.frames == 1) {
                app.key(2, 500);
                // A second's frames at most (a paste that never comes).
                app.started = std.Io.Clock.awake.now(testing.io);
                return;
            }
            if (app.started.untilNow(testing.io, .awake).toMilliseconds() > 2000) return app.close();
            fr.redrawIn(50);
            var typed = false;
            for (fr.events) |e| typed = typed or e == .text;
            if (typed and app.copied == null) {
                app.copied = try fr.copy("from zui");
                const a = app.x.atoms;
                const utf8 = app.fake.atom("UTF8_STRING");
                // A paster asks; then another client copies, and a key
                // asks the frame that pastes.
                // (After the server has our SetSelectionOwner, as a
                // paster's request comes.)
                try app.fake.waitSeq(app.x.conn.sent);
                app.fake.send(&T.selectionRequest(600, app.x.window, 0x777, a.clipboard, utf8, 0x500));
                app.fake.send(&T.selectionClear(700, app.x.window, a.clipboard));
                app.fake.setOwner(a.clipboard, 0x888);
                app.key(3, 750);
                app.key(2, 800);
                return;
            }
            if (app.copied == null or app.pasted) return;
            const got = try fr.paste() orelse return;
            if (!std.mem.eql(u8, got, "from the owner")) return;
            app.pasted = true;
            app.close();
        }
        fn close(app: *@This()) void {
            var del: [32]u8 = @splat(0);
            del[0] = 33;
            del[1] = 32;
            std.mem.writeInt(u32, del[4..8], app.x.window, .little);
            std.mem.writeInt(u32, del[8..12], app.fake.atom("WM_PROTOCOLS"), .little);
            std.mem.writeInt(u32, del[12..16], app.fake.atom("WM_DELETE_WINDOW"), .little);
            app.fake.send(&del);
        }
    };
    var app: App = .{ .fake = f, .x = &w.x11 };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqual(Ui.Clipboard.Copied.published, app.copied.?);
    try testing.expect(app.pasted);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("from zui", f.property(0x777, 0x500, &buf).?.data);
    // Frames built twice (input) start one read: TARGETS, UTF8_STRING.
    try testing.expectEqual(2, f.count(24, null));
}

test "x11: Ui.run with the app's title bar: the window manager's frame gone, a drag on the bar a move the window manager does" {
    const T = @import("x11/test_server.zig");
    const xinput = @import("x11/xinput.zig");
    const Connection = @import("x11/Connection.zig");
    const Ui = @import("../core/Ui.zig");
    const widgets = @import("../widgets/window.zig");
    const f = try T.Fake.start(.{ .shm = false, .wm = true, .supported = &.{ "_NET_WM_STATE", "_NET_WM_STATE_MAXIMIZED_VERT", "_NET_WM_STATE_MAXIMIZED_HORZ", "_NET_WM_MOVERESIZE", "_GTK_SHOW_WINDOW_MENU" } });
    defer f.stop();
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w: Window = .{ .x11 = try X11.open(testing.allocator, c, "t") };
    defer w.close();
    f.flusher = w.x11.conn;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.title_bar = .app;
    const App = struct {
        fake: *T.Fake,
        window: u32,
        frames: u32 = 0,
        client: bool = false,
        can_maximize: bool = false,
        closing: bool = false,
        fn pointer(app: *@This(), tp: xinput.TestPointer) void {
            var q = tp;
            q.window = app.window;
            var b: [512]u8 = undefined;
            app.fake.send(xinput.testPointer(&b, T.xi_major, q));
        }
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            app.frames += 1;
            try widgets.dragArea(fr, @src(), .{ .x = 0, .y = 0, .w = fr.width, .h = 40 }, .{});
            // The frame hearing the drag asks for the move after it's
            // built; the close then comes in a later read.
            for (fr.events) |e| if (e == .pointer_motion and e.pointer_motion.x == 130 and !app.closing) {
                app.closing = true;
                var del: [32]u8 = @splat(0);
                del[0] = 33;
                del[1] = 32;
                std.mem.writeInt(u32, del[4..8], app.window, .little);
                std.mem.writeInt(u32, del[8..12], app.fake.atom("WM_PROTOCOLS"), .little);
                std.mem.writeInt(u32, del[12..16], app.fake.atom("WM_DELETE_WINDOW"), .little);
                app.fake.send(&del);
            };
            if (app.frames != 1) return;
            app.client = fr.window.decorations == .client;
            app.can_maximize = fr.window.capabilities.maximize;
            var b: [128]u8 = undefined;
            app.fake.send(xinput.testCrossing(&b, T.xi_major, xinput.ev.enter, app.window, 100, 15, 0));
            app.pointer(.{ .evtype = xinput.ev.button_press, .detail = 1, .x = 100, .y = 15, .root = .{ 300, 215 }, .time = 9, .device = 2 });
            app.pointer(.{ .evtype = xinput.ev.motion, .x = 130, .y = 15, .root = .{ 330, 215 }, .device = 2 });
        }
    };
    var app: App = .{ .fake = f, .window = w.x11.window };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.client and app.can_maximize);
    try f.waitSeq(w.x11.conn.sent);
    const motif = f.atom("_MOTIF_WM_HINTS");
    var reqs: [1024]T.Request = undefined;
    var hints: ?T.Request = null;
    var moves: usize = 0;
    var move_at: [2]u32 = .{ 0, 0 };
    for (f.requests(&reqs)) |r| {
        if (r.opcode == 18 and r.card32(8) == motif) hints = r;
        if (r.opcode == 25 and r.card32(20) == f.atom("_NET_WM_MOVERESIZE")) {
            moves += 1;
            move_at = .{ r.card32(24), r.card32(28) };
        }
    }
    try testing.expect(hints != null);
    try testing.expectEqual(motif, hints.?.card32(12));
    try testing.expectEqual(1, moves);
    try testing.expectEqual([2]u32{ 300, 215 }, move_at);
    try testing.expectEqual(1, f.count(T.xi_major, 52)); // the press's grab let go
}

test "x11: WindowState through zui.Window at scale 2 with a window manager: the logical size, maximized as it maps" {
    const T = @import("x11/test_server.zig");
    const Connection = @import("x11/Connection.zig");
    const WindowState = @import("../core/WindowState.zig");
    const f = try T.Fake.start(.{ .shm = false, .wm = true, .resources = "Xft.dpi: 192\n", .supported = &.{ "_NET_WM_STATE", "_NET_WM_STATE_MAXIMIZED_VERT", "_NET_WM_STATE_MAXIMIZED_HORZ" } });
    defer f.stop();
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w: Window = .{ .x11 = try X11.open(testing.allocator, c, "t") };
    defer w.close();
    f.flusher = w.x11.conn;
    try WindowState.apply(.{ .width = 300, .height = 200, .maximized = true }, &w);
    try testing.expectEqual(WindowState{ .width = 300, .height = 200, .maximized = false }, WindowState.of(&w));
    try f.waitSeq(w.x11.conn.sent);
    const cfg = f.nth(12, null, -1).?;
    try testing.expectEqual([2]u32{ 600, 400 }, [2]u32{ cfg.card32(12), cfg.card32(16) });
    var reqs: [1024]T.Request = undefined;
    var state: ?T.Request = null;
    for (f.requests(&reqs)) |r| if (r.opcode == 18 and r.card32(8) == f.atom("_NET_WM_STATE")) {
        state = r;
    };
    try testing.expectEqual(2, state.?.card32(20)); // two atoms
    const data = state.?.bytes[24..];
    try testing.expectEqual(f.atom("_NET_WM_STATE_MAXIMIZED_VERT"), std.mem.readInt(u32, data[0..4], .little));
    try testing.expectEqual(f.atom("_NET_WM_STATE_MAXIMIZED_HORZ"), std.mem.readInt(u32, data[4..8], .little));
}

test "x11: #929: Ui.run opens a modal dialog window on the connection; the main one closed first is withdrawn, its XID kept, while the dialog stays, transient for the root" {
    const Fake = @import("x11/test_server.zig").Fake;
    const Connection = @import("x11/Connection.zig");
    const Ui = @import("../core/Ui.zig");
    const f = try Fake.start(.{ .shm = false, .wm = true });
    defer f.stop();
    const c = try Connection.open(testing.allocator, f.takeClient(), null, 0, 1000);
    var w: Window = .{ .x11 = try X11.open(testing.allocator, c, "t") };
    defer w.close();
    f.flusher = w.x11.conn;
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        fake: *Fake,
        ui: *Ui,
        main: u32,
        dialog: ?Ui.WindowId = null,
        dialog_xid: u32 = 0,
        main_frames: u32 = 0,
        dialog_frames: u32 = 0,
        main_closed: bool = false,
        fn close(app: *@This(), xid: u32) void {
            var del: [32]u8 = @splat(0);
            del[0] = 33;
            del[1] = 32;
            std.mem.writeInt(u32, del[4..8], xid, .little);
            std.mem.writeInt(u32, del[8..12], app.fake.atom("WM_PROTOCOLS"), .little);
            std.mem.writeInt(u32, del[12..16], app.fake.atom("WM_DELETE_WINDOW"), .little);
            app.fake.send(&del);
        }
        fn build(app: *@This(), fr: *Ui.Frame) !void {
            try fr.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = fr.width, .h = fr.height }, .color = .hex(0x336699) } });
            if (fr.window_id == .main) {
                app.main_frames += 1;
                if (app.main_frames == 1) app.dialog = try fr.openWindow(.{ .title = "Dialog", .width = 40, .height = 30, .parent = .main, .modal = true });
                return;
            }
            app.dialog_frames += 1;
            if (app.dialog_frames < 3) fr.redrawIn(1);
            if (app.dialog_frames == 1) {
                app.dialog_xid = app.ui.platformWindow(Window, app.dialog.?).?.x11.window;
                app.close(app.main); // the main window first
            } else if (app.dialog_frames == 3) app.close(app.dialog_xid);
        }
    };
    var app: App = .{ .fake = f, .ui = &ui, .main = w.x11.window };
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expect(app.dialog_frames >= 3);
    try f.waitSeq(w.x11.conn.sent);
    const dialog = app.dialog_xid;
    try testing.expect(dialog != 0 and dialog != app.main);
    // The dialog: WM_TRANSIENT_FOR the main window, modal as it mapped.
    var reqs: [1024]@import("x11/test_server.zig").Request = undefined;
    var transient = false;
    var to_root = false;
    var unmapped = false;
    var withdrawn = false;
    var destroyed: [2]bool = .{ false, false };
    for (f.requests(&reqs)) |r| {
        if (r.opcode == 18 and r.card32(4) == dialog and r.card32(8) == 68) {
            transient = transient or r.card32(24) == app.main;
            // The main one withdrawn: transient for the root, the group.
            to_root = transient and r.card32(24) == w.x11.root;
        }
        if (r.opcode == 10 and r.card32(4) == app.main) unmapped = true;
        if (r.opcode == 25 and r.bytes[12] == 18 and r.card32(20) == app.main) withdrawn = true;
        if (r.opcode == 4 and r.card32(4) == app.main) destroyed[0] = true;
        if (r.opcode == 4 and r.card32(4) == dialog) destroyed[1] = true;
    }
    try testing.expect(transient and to_root and unmapped and withdrawn);
    // The dialog destroyed; the main window's XID kept till its close.
    try testing.expectEqual([2]bool{ false, true }, destroyed);
}
