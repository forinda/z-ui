// SPDX-License-Identifier: MIT

//! A profile card and a media gallery (#1157): the styling of E60 in one
//! app, built with `zui.builder` and no draw code of its own. Pictures,
//! a sound and a video come from the web by URL (#1130: `.{ .src = ... }`
//! fetched, decoded off the frame's thread, kept); a test points them at
//! files instead. The look is `gallery_styles.zon`: OKLCH tokens, styles
//! composed by name ("card raised"), a default per widget kind, a card's
//! layered paint, a conic ring, a caption lit by its tile's hover
//! (`.group`), stats in equal columns (`.equal`), an avatar laid over
//! the cover (`.overlay`), a header that stacks when narrow
//! (`.switch_below`).
//!
//! `zig build gallery` runs it (Linux).

const std = @import("std");
const zui = @import("zui");

pub const std_options: std.Options = .{ .log_level = .info };

/// The styles file, built in.
pub const styles_file = @embedFile("gallery_styles.zon");

/// Where the media comes from: URLs by default (the website's pictures,
/// the repository's sound and video), files in tests.
pub const Sources = struct {
    cover: []const u8 = "https://zui.forinda.org/og.png",
    avatar: []const u8 = "https://zui.forinda.org/apple-touch-icon.png",
    tiles: [6][]const u8 = .{
        "https://zui.forinda.org/examples/showcase.png",
        "https://zui.forinda.org/examples/widgets.png",
        "https://zui.forinda.org/examples/tasks.png",
        "https://zui.forinda.org/reference/theme-dark.png",
        "https://zui.forinda.org/themes/styles.png",
        "https://zui.forinda.org/examples/custom.png",
    },
    sound: []const u8 = "https://raw.githubusercontent.com/forinda/z-ui/main/examples/sounds/rain.wav",
    video: []const u8 = "https://raw.githubusercontent.com/forinda/z-ui/main/src/ui/media/testdata/mkv/vp8_opus.webm",
};

/// A picture's width: all its room, however large the image (with no
/// `min` it would be no narrower than its pixels).
const shrinking: zui.layout.Size = .{ .kind = .grow, .min = 0 };

/// What each tile is called.
const tile_names = [6][]const u8{ "Showcase", "Widgets", "Tasks", "Dark theme", "Styles", "Custom" };

pub const App = struct {
    gpa: std.mem.Allocator,
    sources: Sources = .{},
    /// Gallery, Listen, Watch.
    tab: usize = 0,
    following: bool = false,
    /// Where the players' sound goes (`builder.mediaPlayer` reads it);
    /// none: they say so.
    audio: ?*zui.Audio = null,
    /// The media players' state (`builder.mediaPlayer`).
    sound: ?zui.widgets.MediaPlayer = null,
    video: ?zui.widgets.MediaPlayer = null,

    pub const Msg = enum { follow };

    pub fn update(app: *App, msg: Msg) void {
        switch (msg) {
            .follow => app.following = !app.following,
        }
    }

    pub fn deinit(app: *App) void {
        if (app.sound) |*p| p.deinit();
        if (app.video) |*p| p.deinit();
    }

    fn screen(app: *const App, ui: *Ui) void {
        _ = ui.root().set(.padding, .all(.xl)).set(.gap, .lg).mount(.{
            profile(app, ui),
            ui.segmented(&.{ "Gallery", "Listen", "Watch" }, .tab).set(.label, "Show"),
            switch (app.tab) {
                0 => gallery(app, ui),
                1 => ui.mediaPlayer(.{ .src = app.sources.sound }, .sound).set(.label, "Rain").set(.height, .fixed(64)).node(),
                else => ui.mediaPlayer(.{ .src = app.sources.video }, .video).set(.label, "Clip").set(.height, .fixed(240)).node(),
            },
        });
    }

    /// The card: the cover with the avatar over its corner, the name and
    /// Follow, then three stats of one width.
    fn profile(app: *const App, ui: *Ui) Ui.Node {
        return ui.panel("").set(.style_name, "card raised").set(.clip, true).set(.padding, .all(.px(0))).set(.gap, .px(0)).mount(.{
            ui.column().set(.width, .grow).mount(.{
                ui.picture(.{ .src = app.sources.cover }).set(.fit, .cover).set(.width, shrinking).set(.aspect, 4),
                ui.panel("").set(.style_name, "ring").set(.overlay, .{ .v = .end, .x = 16, .y = 36 }).mount(.{
                    ui.picture(.{ .src = app.sources.avatar }).set(.label, "Avatar").set(.fit, .cover).set(.radius, 33).set(.width, .fixed(66)).set(.height, .fixed(66)),
                }),
            }),
            ui.row().set(.padding, .{ .left = .px(104), .right = .lg, .top = .md }).set(.gap, .md).set(.cross_align, .center).set(.switch_below, 420).mount(.{
                ui.column().set(.width, .grow).mount(.{
                    ui.label("Ada Lovelace").set(.role, .title),
                    ui.label("@ada · Analytical engines").set(.role, .caption),
                }),
                ui.button(if (app.following) "Following" else "Follow").set(.style_name, "primary").on(.click, .follow),
            }),
            ui.row().set(.equal, true).set(.padding, .all(.lg)).mount(.{
                stat(ui, "128", "Posts"),
                stat(ui, "4.2k", "Followers"),
                stat(ui, "310", "Following"),
            }),
        }).node();
    }

    fn stat(ui: *Ui, value: []const u8, what: []const u8) Ui.Node {
        return ui.column().set(.cross_align, .center).mount(.{
            ui.label(value).set(.role, .subtitle).set(.tabular, true),
            ui.label(what).set(.role, .overline),
        }).node();
    }

    /// Three columns of tiles; a tile's caption lit while it's hovered.
    fn gallery(app: *const App, ui: *Ui) Ui.Node {
        var tiles: [6]Ui.Node = undefined;
        for (&tiles, app.sources.tiles, tile_names) |*t, src, name| {
            t.* = ui.panel("").set(.style_name, "tile").set(.clip, true).set(.group, true).set(.gap, .xs).mount(.{
                ui.picture(.{ .src = src }).set(.label, name).set(.fit, .cover).set(.width, shrinking).set(.aspect, 16.0 / 10.0),
                ui.panel("").set(.style_name, "caption").set(.padding, .{ .left = .sm, .right = .sm, .top = .xs, .bottom = .xs }).mount(.{
                    ui.label(name),
                }),
            }).node();
        }
        return ui.grid().set(.columns, &.{ .fr(1), .fr(1), .fr(1) }).set(.gap, .md).set(.row_gap, .md).mount(tiles).node();
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "gallery";
        try zui.builder.render(f, app, screen);
    }
};

const Ui = zui.builder.Ui(App);

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var styles = try zui.Styles.load(gpa, styles_file, null);
    defer styles.deinit();
    ui.styles = &styles;
    const env = init.environ_map;
    var window = try zui.Window.openFromEnv(gpa, env, "gallery", null);
    defer window.close();
    // The sound server's thread wakes the window as it comes and goes.
    const wake = struct {
        fn wake(ctx: *anyopaque) void {
            zui.Ui.wake(@ptrCast(@alignCast(ctx)));
        }
    }.wake;
    var audio: zui.Audio = .init(gpa, .{ .name = "Gallery", .app_id = "org.forinda.zui.Gallery", .on_status = .{ .ctx = &ui, .call = wake }, .env = .{
        .pulse_server = env.get("PULSE_SERVER"),
        .pulse_runtime_path = env.get("PULSE_RUNTIME_PATH"),
        .xdg_runtime_dir = env.get("XDG_RUNTIME_DIR"),
        .pulse_cookie = env.get("PULSE_COOKIE"),
        .xdg_config_home = env.get("XDG_CONFIG_HOME"),
        .home = env.get("HOME"),
    } });
    audio.start();
    defer audio.deinit(); // after the players (deferred later, freed first)
    var app: App = .{ .gpa = gpa, .audio = &audio };
    defer app.deinit();
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

/// The media as files: what a test can reach without the network.
const local: Sources = .{
    .cover = "tools/bench/data/photo.jpg",
    .avatar = "tools/bench/data/photo.jpg",
    .tiles = .{ "tools/bench/data/photo.jpg", "tools/bench/data/photo.png", "tools/bench/data/photo.jpg", "tools/bench/data/photo.png", "tools/bench/data/photo.jpg", "tools/bench/data/photo.png" },
    .sound = "examples/sounds/chime.wav",
    .video = "src/ui/media/testdata/mkv/vp8_opus.webm",
};

const Setup = struct {
    ui: zui.Ui,
    styles: zui.Styles,

    fn init(s: *Setup) !void {
        s.ui = zui.Ui.init(testing.allocator);
        s.styles = try zui.Styles.load(testing.allocator, styles_file, null);
        s.ui.styles = &s.styles;
        s.ui.reduced_motion = true;
    }

    fn deinit(s: *Setup) void {
        s.ui.deinit();
        s.styles.deinit();
    }

    fn run(s: *Setup, w: *zui.headless.Window, app: *App) !void {
        try s.ui.run(testing.io, w, app, App.build);
    }

    /// A first run that starts the pictures loading, each a job on the
    /// Io: they've landed by the next.
    fn warm(s: *Setup, app: *App) !void {
        var w: zui.headless.Window = try .open(testing.allocator, 720, 760, 1);
        defer w.close();
        try s.run(&w, app);
    }
};

fn tree(ui: *const zui.Ui) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try zui.semantics.write(ui.semantics, &out.writer);
    return out.toOwnedSlice();
}

test "gallery: its styles file loads, every style it names there, nothing under its contrast minimum" {
    var s = try zui.Styles.load(testing.allocator, styles_file, null);
    defer s.deinit();
    for ([_][]const u8{ "card", "raised", "ring", "tile", "caption", "primary", "card raised" }) |n| {
        if (s.get(n) == null) return error.TestMissingStyle;
    }
    try testing.expect(s.forKind("button") != null);
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectEqual(0, try s.audit(&w));
}

test "gallery: its window and tree, dark, light and high contrast, audited" {
    const gpa = testing.allocator;
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .sources = local };
    defer app.deinit();
    const themes = [_]zui.Theme{ .dark, .light, .dark };
    const hcs = [_]bool{ false, false, true };
    const names = [_][]const u8{ "gallery", "gallery_light", "gallery_hc" };
    try s.warm(&app);
    for (themes, hcs, names) |theme, hc, name| {
        s.ui.theme = theme;
        s.ui.high_contrast = hc;
        var w: zui.headless.Window = try .open(gpa, 720, 760, 1);
        defer w.close();
        try s.run(&w, &app);
        var path: [64]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(w.bitmap(), try std.fmt.bufPrint(&path, "examples/testdata/golden/{s}.png", .{name}));
        const t = try tree(&s.ui);
        defer gpa.free(t);
        try zui.testing.golden.expectTextMatchesFile(t, try std.fmt.bufPrint(&path, "examples/testdata/{s}.tree.txt", .{name}));
        var audit = try zui.testing.audit(gpa, .fromUi(&s.ui, w.bitmap()));
        defer audit.deinit();
        try audit.expectAccessible(.{});
    }
}

test "gallery: a tile hovered lights its caption; Follow toggles; Listen shows the sound's player" {
    const gpa = testing.allocator;
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    var audio: zui.Audio = .init(gpa, .{ .backend = .manual });
    defer audio.deinit();
    audio.start();
    var app: App = .{ .gpa = gpa, .sources = local, .audio = &audio };
    defer app.deinit();
    try s.warm(&app);
    var w1: zui.headless.Window = try .open(gpa, 720, 760, 1);
    defer w1.close();
    try s.run(&w1, &app);
    const find: zui.testing.Finder = .of(&s.ui);
    const tile = try find.one(.{ .role = .image, .label = "Tasks" });
    const caption = try find.one(.{ .role = .label, .label = "Tasks" });
    const follow = try find.one(.{ .role = .button, .label = "Follow" });
    const listen = try find.one(.{ .role = .radio, .label = "Listen" });
    const before = try gpa.dupe(u32, w1.bitmap().pixels);
    defer gpa.free(before);

    // The pointer on the picture, not the caption: the caption lights.
    var w2: zui.headless.Window = try .open(gpa, 720, 760, 1);
    defer w2.close();
    w2.inject(.{ .pointer_enter = .{ .x = tile.bounds.x + tile.bounds.w / 2, .y = tile.bounds.y + tile.bounds.h / 2 } });
    try s.run(&w2, &app);
    var lit: usize = 0;
    const width: usize = 720;
    const y_end: usize = @min(760, @as(usize, @intFromFloat(caption.bounds.y + caption.bounds.h)));
    const x_end: usize = @min(width, @as(usize, @intFromFloat(caption.bounds.x + caption.bounds.w)));
    for (@intFromFloat(@max(0, caption.bounds.y))..y_end) |y| for (@intFromFloat(@max(0, caption.bounds.x - 8))..x_end) |x| {
        lit += @intFromBool(before[y * width + x] != w2.bitmap().pixels[y * width + x]);
    };
    try testing.expect(lit > 20);

    var w3: zui.headless.Window = try .open(gpa, 720, 760, 1);
    defer w3.close();
    zui.testing.click(&w3, follow);
    try s.run(&w3, &app);
    try testing.expect(app.following);

    var w4: zui.headless.Window = try .open(gpa, 720, 760, 1);
    defer w4.close();
    zui.testing.click(&w4, listen);
    try s.run(&w4, &app);
    try testing.expectEqual(1, app.tab);
    var w5: zui.headless.Window = try .open(gpa, 720, 760, 1);
    defer w5.close();
    try s.run(&w5, &app);
    // Loaded and playable: the sound's own player, its Play button.
    try testing.expect(app.sound.?.view == .sound);
    _ = try zui.testing.Finder.of(&s.ui).one(.{ .role = .button, .label = "Play" });
}
