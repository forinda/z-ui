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
const Watch = @import("watch.zig").Watch;
const Keymap = @import("keymap.zig").Keymap;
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
    log.init(io, env, if (args.len == 2) std.mem.span(args[1]) else null);
    defer log.deinit();
    if (args.len != 2) {
        std.debug.print("usage: swala <file>\n", .{});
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
    var doc = Document.openCounted(gpa, io, std.Io.Dir.cwd(), path, wake) catch |e| {
        std.debug.print("swala: cannot read {s}: {s}\n", .{ path, @errorName(e) });
        std.process.exit(1);
    };
    defer doc.deinit();

    // Settings: config.json in ~/.config/swala (config.zig), watched for
    // changes while swala runs.
    var config_buf: [std.fs.max_path_bytes]u8 = undefined;
    var config_dir: ?std.Io.Dir = if (configMod.configDir(&config_buf, env.get("XDG_CONFIG_HOME"), env.get("HOME"))) |p|
        std.Io.Dir.cwd().openDir(io, p, .{}) catch null
    else
        null;
    defer if (config_dir) |*dir| dir.close(io);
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
    var view = try View.init(gpa, faces, &doc.editor);
    defer view.deinit();
    view.document = &doc;

    // Syntax highlighting, for the languages swala has grammars for
    // (by the file's extension, else its first line): parsed on a worker
    // thread, which wakes the frame loop when a tree is in. Stopped
    // before the document goes (it reads the buffer).
    const text = &doc.editor.buffer.text;
    const first = try text.dupe(gpa, 0, @min(text.len(), 256));
    const language = config.languageFor(path) orelse languages.detect(path, first);
    gpa.free(first);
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
    var highlights: ?highlight.Highlights = if (language) |l| .init(gpa, &set, l) else null;
    defer if (highlights) |*h| h.deinit();
    const parse = if (language) |l| !set.isCrashed(l) else false;
    if (language != null and !parse) highlights.?.useLexer();
    const background: ?*Background = if (parse) try Background.startOptions(gpa, io, language.?.grammar(), &doc.editor.buffer, .{ .ctx = &ui, .call = struct {
        fn call(ctx: *anyopaque) void {
            const u: *zui.Ui = @ptrCast(@alignCast(ctx));
            u.wake();
        }
    }.call }, .{
        .max_bytes = envNumber(env, "SWALA_SYNTAX_MAX_MB", Background.default_max_bytes >> 20) << 20,
        .budget_ms = envNumber(env, "SWALA_SYNTAX_BUDGET_MS", Background.default_budget_ms),
        .flags = &flags,
        .name = language.?.names[0],
    }) else null;
    defer if (background) |bg| bg.stop();
    if (highlights) |*h| view.syntax = .{ .highlights = h, .background = background };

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
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .dir = config_dir, .language = if (language) |l| l.names[0] else null };
    try app.apply();
    const wake_ui: @import("watch.zig").Done = .{ .ctx = &ui, .call = struct {
        fn call(ctx: *anyopaque) void {
            const u: *zui.Ui = @ptrCast(@alignCast(ctx));
            u.wake();
        }
    }.call };
    const watch: ?*Watch = if (config_dir) |dir| try Watch.start(gpa, io, dir, configMod.file_name, 1000, wake_ui) else null;
    defer if (watch) |w| w.stop(gpa);
    const watch_keys: ?*Watch = if (config_dir) |dir| try Watch.start(gpa, io, dir, Keymap.file_name, 1000, wake_ui) else null;
    defer if (watch_keys) |w| w.stop(gpa);
    app.watch = watch;
    app.watch_keys = watch_keys;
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

    /// Puts the config's options in the view.
    fn apply(app: *App) !void {
        var o = app.config.options;
        o.tab_width = app.config.tabWidthFor(app.language);
        try app.view.setOptions(o);
    }

    fn build(app: *App, f: *zui.Ui.Frame) !void {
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
