// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala: the editor application, built on zui.
//!
//! `swala <file>` opens the file for editing in a window (`view.zig`):
//! line numbers, scrolling, carets and selections, keys and clicks;
//! Ctrl+S saves (`Document.zig`). The file is mapped, not
//! read (`rope.Rope.fromFile`), so any size opens at once; line numbers
//! show once its lines are counted in the background.

const std = @import("std");
const zui = @import("zui");
const build_options = @import("build_options");
const log = @import("log.zig");
const View = @import("view.zig").View;
const Document = @import("Document.zig");
const languages = @import("syntax/languages.zig");
const themeMod = @import("theme.zig");
const configMod = @import("config.zig");
const watchMod = @import("watch.zig");
const Watch = watchMod.Watch;
const Keymap = @import("keymap.zig").Keymap;
const remote = @import("remote.zig");
const commands = @import("commands.zig");
const Buffer = @import("Buffer.zig");
const Files = @import("files.zig").Files;

/// `swala --remote <command> [json]`: runs a command in the running
/// swala (`list_commands` lists them); the exit status says whether it ran.
fn remoteMain(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, rest: []const [*:0]const u8) u8 {
    if (rest.len < 1 or rest.len > 2) {
        std.debug.print("usage: swala --remote <command> [json arguments]\n       swala --remote list_commands\n", .{});
        return 2;
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = remote.socketPath(&buf, env.get("SWALA_SOCKET"), env.get("XDG_RUNTIME_DIR")) orelse {
        std.debug.print("swala: no socket: set XDG_RUNTIME_DIR or SWALA_SOCKET\n", .{});
        return 1;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = std.mem.span(rest[0]);
    const reply = blk: {
        if (std.mem.eql(u8, name, "list_commands")) break :blk remote.call(a, io, path, "list_commands", null);
        var params: std.json.ObjectMap = .empty;
        params.put(a, "name", .{ .string = name }) catch return 1;
        if (rest.len == 2) {
            const args = std.json.parseFromSliceLeaky(std.json.Value, a, std.mem.span(rest[1]), .{}) catch {
                std.debug.print("swala: the arguments aren't JSON: {s}\n", .{rest[1]});
                return 2;
            };
            params.put(a, "args", args) catch return 1;
        }
        break :blk remote.call(a, io, path, "run_command", .{ .object = params });
    } catch |e| {
        std.debug.print("swala: no swala answering at {s} ({t})\n", .{ path, e });
        return 1;
    };
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{}) catch {
        std.debug.print("swala: a reply that isn't JSON\n", .{});
        return 1;
    };
    if (value == .object) if (value.object.get("error")) |err| {
        const message = if (err == .object) err.object.get("message") else null;
        std.debug.print("swala: {s}\n", .{if (message != null and message.? == .string) message.?.string else "failed"});
        return 1;
    };
    if (value == .object) if (value.object.get("result")) |r| if (r != .null) {
        var out: [4096]u8 = undefined;
        var w = std.Io.File.stdout().writer(io, &out);
        w.interface.print("{f}\n", .{std.json.fmt(r, .{ .whitespace = .indent_2 })}) catch {};
        w.interface.flush() catch {};
    };
    return 0;
}
const crash = @import("syntax/crash.zig");
const highlight = @import("syntax/highlight.zig");
const Background = @import("syntax/Background.zig");

/// Every message is compiled in; `log.logFn` filters at run time.
pub const std_options: std.Options = .{ .log_level = .debug, .logFn = log.logFn };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    const args = init.minimal.args.vector;
    if (args.len >= 2 and std.mem.eql(u8, std.mem.span(args[1]), "--remote")) {
        std.process.exit(remoteMain(gpa, io, env, args[2..]));
    }
    log.init(io, env, if (args.len == 2) std.mem.span(args[1]) else null);
    defer log.deinit();
    if (args.len != 2) {
        std.debug.print("usage: swala <file>\n       swala --remote <command> [json arguments]\n       swala --remote list_commands\n", .{});
        std.process.exit(2);
    }
    const path = std.mem.span(args[1]);
    // Made before the document: its line counter wakes the frame loop
    // when done (the document goes first, its counter joined).
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const wake: @import("rope.zig").Rope.Done = .{ .ctx = &ui, .call = struct {
        fn call(ctx: *anyopaque) void {
            const u: *zui.Ui = @ptrCast(@alignCast(ctx));
            u.wake();
        }
    }.call };

    // Settings: config.json in ~/.config/swala (config.zig), watched for
    // changes while swala runs.
    var config_buf: [std.fs.max_path_bytes]u8 = undefined;
    var config_dir: ?std.Io.Dir = if (configMod.configDir(&config_buf, env.get("XDG_CONFIG_HOME"), env.get("HOME"))) |p|
        std.Io.Dir.cwd().openDir(io, p, .{}) catch null
    else
        null;
    defer if (config_dir) |*dir| dir.close(io);
    // Taken before loading: an edit made before the watches start is seen.
    const config_seen = if (config_dir) |dir| watchMod.stamp(io, dir, configMod.file_name) else null;
    const keys_seen = if (config_dir) |dir| watchMod.stamp(io, dir, Keymap.file_name) else null;
    var config = try configMod.Config.load(gpa, io, config_dir);
    defer config.deinit();

    // Fonts: `font` in config.json, or $SWALA_FONT for one run: tried
    // left to right per character, as family names, .ttf/.ttc paths or
    // `monospace`; the bundled mono font is always in the list (last
    // unless the setting names it earlier). SWALA_FONT_DISCOVERY=off
    // skips scanning system fonts.
    const d = zui.fonts.discovery;
    const setting = env.get("SWALA_FONT") orelse config.font;
    const discover = !std.mem.eql(u8, env.get("SWALA_FONT_DISCOVERY") orelse "on", "off") and d.wantsCatalog(setting);
    var catalog: ?d.Catalog = null;
    defer if (catalog) |*c| c.deinit();
    if (discover) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const dirs = try d.linuxDirs(arena.allocator(), .{
            .home = env.get("HOME"),
            .xdg_data_home = env.get("XDG_DATA_HOME"),
            .xdg_data_dirs = env.get("XDG_DATA_DIRS"),
        });
        catalog = try d.scan(gpa, io, dirs);
    }
    var sources: std.ArrayList(d.Source) = .empty;
    defer sources.deinit(gpa);
    try d.resolve(gpa, if (catalog) |*c| c else null, setting, .bundled_mono, &sources);
    var loaded = try d.load(gpa, io, sources.items, env.get("HOME"));
    defer loaded.deinit();

    // The theme: `theme` in config.json: dark (the default), light, or a
    // theme file's name (<name>.json in ~/.config/swala/themes; see
    // theme.zig).
    // ponytail: until zui follows the desktop's choice (see core/theme.zig).
    if (env.get("SWALA_THEME") != null) std.log.warn("SWALA_THEME is no longer read: set \"theme\" in config.json", .{});
    var themes_buf: [std.fs.max_path_bytes]u8 = undefined;
    var themes_dir: ?std.Io.Dir = if (themeMod.themesDir(&themes_buf, env.get("XDG_CONFIG_HOME"), env.get("HOME"))) |p|
        std.Io.Dir.cwd().openDir(io, p, .{}) catch null
    else
        null;
    var theme = themeMod.pick(gpa, io, themes_dir, config.theme);
    defer theme.deinit();
    if (themes_dir) |*dir| dir.close(io);
    themes_dir = null;
    ui.theme = theme.ui;
    const faces = try gpa.alloc(zui.text.Face, loaded.fonts.items.len);
    defer gpa.free(faces);
    for (faces, loaded.fonts.items) |*face, *font| face.* = .{ .font = font, .id = try ui.glyphs.addFont(font.*) };
    // The bundled sans for widgets (the find bar), then the text's
    // fonts for what it lacks.
    const sans = try zui.Font.parse(zui.fonts.sans);
    const ui_faces = try gpa.alloc(zui.text.Face, faces.len + 1);
    defer gpa.free(ui_faces);
    ui_faces[0] = .{ .font = &sans, .id = try ui.glyphs.addFont(sans) };
    @memcpy(ui_faces[1..], faces);
    ui.faces = ui_faces;

    // Syntax highlighting, for the languages swala has grammars for
    // (by the file's extension, else its first line): parsed on a worker
    // thread, which wakes the frame loop when a tree is in (files.zig).
    //
    // Safety limits (#259): files over $SWALA_SYNTAX_MAX_MB (16) and
    // parses over $SWALA_SYNTAX_BUDGET_MS (3000) are colored by a small
    // lexer instead; a grammar that crashed swala (its flag left in
    // ~/.local/state/swala) isn't run again until the flag is deleted.
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    var state_dir: ?std.Io.Dir = if (crash.stateDir(&state_buf, env.get("XDG_STATE_HOME"), env.get("HOME"))) |p|
        std.Io.Dir.cwd().createDirPathOpen(io, p, .{ .open_options = .{ .iterate = true } }) catch |e| blk: {
            std.log.warn("{s}: {t}; grammars' crash flags not kept", .{ p, e });
            break :blk null;
        }
    else
        null;
    defer if (state_dir) |*dir| dir.close(io);
    var flags: crash.Flags = .init(io, state_dir);
    // Ctrl-C mid-parse isn't a crash: the handler removes our flags.
    var flag_names: crash.Names = undefined;
    if (state_dir) |dir| {
        var names: [languages.all.len][]const u8 = undefined;
        for (&names, languages.all) |*n, l| n.* = l.names[0];
        flag_names.init(dir, flags.pid, &names);
        flag_names.install();
    }
    if (state_dir != null) flags.path = crash.stateDir(&state_buf, env.get("XDG_STATE_HOME"), env.get("HOME")).?;
    var set = highlight.Set.init(gpa, &theme);
    set.flags = &flags;
    defer set.deinit();

    // The files open: the one named, then those project search opens.
    // Documents go after the view and the frame loop (declared before).
    var files: Files = .{ .gpa = gpa, .io = io, .dir = std.Io.Dir.cwd(), .wake = wake, .config = &config, .set = &set, .parsing = .{
        .max_bytes = envNumber(env, "SWALA_SYNTAX_MAX_MB", Background.default_max_bytes >> 20) << 20,
        .budget_ms = envNumber(env, "SWALA_SYNTAX_BUDGET_MS", Background.default_budget_ms),
        .flags = &flags,
    } };
    defer files.deinit();
    const opened = files.open(path) catch |e| {
        std.debug.print("swala: cannot read {s}: {s}\n", .{ path, @errorName(e) });
        std.process.exit(1);
    };
    try files.parse(opened);
    var view = try View.init(gpa, faces, &opened.doc.editor);
    defer view.deinit();
    try view.show(&opened.doc.editor, &opened.doc, opened.syntax());
    // Project search (Ctrl+Shift+F) in the working folder, on threads.
    view.project.background = .{ .io = io, .wake = wake };
    view.files = &files;

    var socket_buf: [108]u8 = undefined;
    const socket = try zui.wayland.Connection.socketPath(&socket_buf, env.get("XDG_RUNTIME_DIR"), env.get("WAYLAND_DISPLAY"));
    var title_buf: [256]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s} - swala", .{std.fs.path.basename(path)}) catch "swala";
    var window = try zui.wayland.Window.open(gpa, try zui.wayland.Connection.connect(socket), title);
    window.setComposeEnv(.{
        .xcomposefile = env.get("XCOMPOSEFILE"),
        .xdg_config_home = env.get("XDG_CONFIG_HOME"),
        .home = env.get("HOME"),
        .lc_all = env.get("LC_ALL"),
        .lc_ctype = env.get("LC_CTYPE"),
        .lang = env.get("LANG"),
    });
    defer window.close();
    // Built with -Ddebug-server: tests and agents drive swala over a socket.
    var debug: zui.DebugServer = undefined;
    if (build_options.debug_server) {
        var debug_path: [108]u8 = undefined;
        const dir = env.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
        const p = try std.fmt.bufPrint(&debug_path, "{s}/swala-{d}.sock", .{ dir, std.os.linux.getpid() });
        debug = try zui.DebugServer.listen(gpa, p);
        ui.debug = &debug;
        std.log.info("debug server listening on {s}", .{p});
    }
    defer if (build_options.debug_server) debug.deinit();
    // keymap.json over the default keys (keymap.zig).
    const keys = try Keymap.load(gpa, io, config_dir);
    view.keymap.deinit();
    view.keymap = keys;
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .dir = config_dir, .language = opened.languageName(), .files = &files };
    view.open_file = .{ .ctx = &app, .call = App.openFile };
    try app.apply();
    const wake_ui: @import("watch.zig").Done = .{ .ctx = &ui, .call = struct {
        fn call(ctx: *anyopaque) void {
            const u: *zui.Ui = @ptrCast(@alignCast(ctx));
            u.wake();
        }
    }.call };
    const watch: ?*Watch = if (config_dir) |dir| try Watch.start(gpa, io, dir, configMod.file_name, 1000, config_seen, wake_ui) else null;
    defer if (watch) |w| w.stop(gpa);
    const watch_keys: ?*Watch = if (config_dir) |dir| try Watch.start(gpa, io, dir, Keymap.file_name, 1000, keys_seen, wake_ui) else null;
    defer if (watch_keys) |w| w.stop(gpa);
    app.watch = watch;
    app.watch_keys = watch_keys;

    // Commands from other programs (`swala --remote`, remote.zig): run on
    // the server's thread while no frame is being built.
    var remote_buf: [std.fs.max_path_bytes]u8 = undefined;
    const server: ?*remote.Server = if (remote.socketPath(&remote_buf, env.get("SWALA_SOCKET"), env.get("XDG_RUNTIME_DIR"))) |p|
        remote.Server.start(gpa, io, p, app.handler(&ui)) catch |e| switch (e) {
            error.InUse => blk: {
                std.log.info("remote: another swala serves {s}", .{p});
                break :blk null;
            },
            else => blk: {
                std.log.warn("remote: not serving {s}: {t}", .{ p, e });
                break :blk null;
            },
        }
    else
        null;
    defer if (server) |s| s.stop();
    try ui.run(io, &window, &app, App.build);
}

/// The frame loop's app: the view, and config.json reloaded when it
/// changes.
const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    view: *View,
    config: *configMod.Config,
    dir: ?std.Io.Dir,
    /// The document's language, for its tab width.
    language: ?[]const u8,
    watch: ?*Watch = null,
    /// keymap.json's.
    watch_keys: ?*Watch = null,
    /// Held while a frame is built or a remote command runs.
    lock: std.Io.Mutex = .init,
    /// Wakes the frame loop after a remote command.
    ui: ?*zui.Ui = null,
    /// The files open (null in tests of the app's settings).
    files: ?*Files = null,

    /// Shows `path` (opened if it isn't): `View.open_file`.
    fn openFile(ctx: *anyopaque, path: []const u8) bool {
        const app: *App = @ptrCast(@alignCast(ctx));
        const fs = app.files orelse return false;
        const o = fs.open(path) catch |e| {
            std.log.warn("{s}: not opened: {t}", .{ path, e });
            return false;
        };
        fs.parse(o) catch |e| std.log.warn("{s}: not parsed: {t}", .{ path, e });
        app.view.show(&o.doc.editor, &o.doc, o.syntax()) catch |e| {
            std.log.warn("{s}: not shown: {t}", .{ path, e });
            return false;
        };
        app.language = o.languageName();
        app.apply() catch |e| std.log.warn("{s}: options not applied: {t}", .{ path, e });
        return true;
    }

    fn handler(app: *App, ui: *zui.Ui) remote.Handler {
        app.ui = ui;
        return .{ .ctx = app, .list = commands.list_json, .run = runRemote };
    }

    fn runRemote(ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) remote.Reply {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        defer if (app.ui) |u| u.wake();
        const result = commands.run(app.view, arena, author, name, args) catch |e| return .{ .failure = switch (e) {
            error.UnknownCommand => "no such command (list_commands lists them)",
            error.BadArguments => "arguments that don't fit the command (list_commands has their schema)",
            error.NotSaved => "not saved (see swala's log)",
            error.NotStarted => "the search or replace couldn't run (see swala's log)",
            error.Busy => "the search is still running (project_results says when it's done)",
            error.Conflict => "someone else changed that text since; skipped",
            error.OutOfMemory => "out of memory",
            else => "the command failed",
        } };
        return .{ .result = result };
    }

    /// Puts the config's options in the view.
    fn apply(app: *App) !void {
        var o = app.config.options;
        o.tab_width = app.config.tabWidthFor(app.language);
        try app.view.setOptions(o);
    }

    fn build(app: *App, f: *zui.Ui.Frame) !void {
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        if (app.watch) |w| if (w.take()) try app.reload();
        if (app.watch_keys) |w| if (w.take()) {
            var keys = try Keymap.load(app.gpa, app.io, app.dir);
            if (!keys.usable) {
                keys.deinit();
                std.log.warn("{s}: keeping the keys in use", .{Keymap.file_name});
                return app.view.build(f);
            }
            app.view.keymap.deinit();
            app.view.keymap = keys;
            std.log.info("{s}: reloaded", .{Keymap.file_name});
        };
        try app.view.build(f);
    }

    /// Reads config.json again: options apply now; a new font or theme
    /// from the next start.
    // ponytail: font and theme are set up once (glyph cache, highlight
    // styles resolved per theme); applying them live needs both rebuilt.
    fn reload(app: *App) !void {
        var fresh = try configMod.Config.load(app.gpa, app.io, app.dir);
        if (!fresh.usable) {
            fresh.deinit();
            std.log.warn("{s}: keeping the settings in use", .{configMod.file_name});
            return;
        }
        if (!std.mem.eql(u8, fresh.font, app.config.font) or !std.mem.eql(u8, fresh.theme, app.config.theme))
            std.log.info("{s}: the font and theme change when swala starts again", .{configMod.file_name});
        app.config.deinit();
        app.config.* = fresh;
        try app.apply();
        std.log.info("{s}: reloaded", .{configMod.file_name});
    }
};

test "the app applies config.json's options for the document's language" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var config = try configMod.Config.parse(gpa, "{ \"tab_width\": 8, \"line_numbers\": false, \"languages\": { \"zig\": { \"tab_width\": 3 } } }", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .dir = null, .language = "zig" };
    try app.apply();
    try std.testing.expectEqual(configMod.Options{ .tab_width = 3, .line_numbers = false }, view.options);
    try std.testing.expectEqual(3, @import("lines.zig").tabWidth());
    app.language = null;
    try app.apply();
    try std.testing.expectEqual(8, view.options.tab_width);
}

test "a reload of a broken config.json keeps the settings in use" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": 3 }" });
    var config = try configMod.Config.load(gpa, std.testing.io, tmp.dir);
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .dir = tmp.dir, .language = null };
    try app.apply();
    // Saved half-written: the 3 stays.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": " });
    try app.reload();
    try std.testing.expectEqual(3, view.options.tab_width);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": 5 }" });
    try app.reload();
    try std.testing.expectEqual(5, view.options.tab_width);
}

/// Environment variable `name` as a whole number, else `default` (with
/// a warning when it's set but not one).
fn envNumber(env: *const std.process.Environ.Map, name: []const u8, default: u64) u64 {
    const v = env.get(name) orelse return default;
    return std.fmt.parseInt(u64, v, 10) catch {
        std.log.warn("{s}={s}: not a whole number; using {d}", .{ name, v, default });
        return default;
    };
}

test {
    _ = @import("log.zig");
    _ = @import("theme.zig");
    _ = @import("jsonc.zig");
    _ = @import("config.zig");
    _ = @import("watch.zig");
    _ = @import("commands.zig");
    _ = @import("remote.zig");
    _ = @import("files.zig");
    _ = @import("bench/stats.zig");
    _ = @import("bench/suite.zig");
    _ = @import("find.zig");
    _ = @import("find_bar.zig");
    _ = @import("syntax/lexer.zig");
    _ = @import("syntax/crash.zig");
    _ = @import("lines.zig");
    _ = @import("view.zig");
    _ = @import("rope.zig");
    if (@import("builtin").os.tag != .windows) _ = @import("mapped.zig"); // POSIX signals
    _ = @import("Buffer.zig");
    _ = @import("selection.zig");
    _ = @import("Editor.zig");
    _ = @import("Document.zig");
    _ = @import("keymap.zig");
    _ = @import("regex/class.zig");
    _ = @import("regex/syntax.zig");
    _ = @import("regex/compile.zig");
    _ = @import("regex/input.zig");
    _ = @import("regex/pike.zig");
    _ = @import("regex/literals.zig");
    _ = @import("regex/Regex.zig");
    _ = @import("project/glob.zig");
    _ = @import("project/ignore.zig");
    _ = @import("project/walk.zig");
    _ = @import("project/search.zig");
    _ = @import("project/replace.zig");
    _ = @import("syntax/tree_sitter.zig");
    _ = @import("syntax/Syntax.zig");
    _ = @import("syntax/Background.zig");
    _ = @import("syntax/highlight.zig");
    _ = @import("syntax/languages.zig");
}

test "envNumber: a whole number, else the default" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("A", "42");
    try env.put("B", "lots");
    try std.testing.expectEqual(42, envNumber(&env, "A", 7));
    try std.testing.expectEqual(7, envNumber(&env, "B", 7));
    try std.testing.expectEqual(7, envNumber(&env, "C", 7));
}
