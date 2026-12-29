// SPDX-License-Identifier: MIT

//! A focus timer with sound (#1006): a Pomodoro (25 minutes' focus, 5 minutes' break, round again) or a yoga session
//! (six poses, a minute each), soft rain looping while it runs, a chime at the end of each part. The sound pauses and
//! stops with the session; a switch turns it off, a slider sets its volume. With no sound server the session runs
//! silently, its sound controls disabled and saying why.
//!
//! The sounds are `examples/sounds/` (made by tools/sounds/make_sounds.py), embedded by `zui.assetSet` and played by
//! `zui.Audio`. `zig build focus` runs it (Linux).

const std = @import("std");
const zui = @import("zui");
const sounds = @import("sounds");

pub const std_options: std.Options = .{ .log_level = .info };

/// A part of a session: what it's called and how long it lasts.
const Part = struct { name: []const u8, minutes: u32 };

const pomodoro = [_]Part{ .{ .name = "Focus", .minutes = 25 }, .{ .name = "Break", .minutes = 5 } };
const yoga = [_]Part{
    .{ .name = "Mountain", .minutes = 1 },     .{ .name = "Tree", .minutes = 1 },
    .{ .name = "Warrior", .minutes = 1 },      .{ .name = "Triangle", .minutes = 1 },
    .{ .name = "Child's pose", .minutes = 1 }, .{ .name = "Rest", .minutes = 1 },
};

pub const App = struct {
    audio: *zui.Audio,
    rain: zui.audio.Sound,
    chime: zui.audio.Sound,

    /// 0 Pomodoro, 1 Yoga.
    mode: usize = 0,
    part: usize = 0,
    /// What's left of the part.
    left_ms: i64 = 25 * 60 * 1000,
    running: bool = false,
    /// The frame time the last frame counted to.
    last_ms: ?i64 = null,
    sound: bool = true,
    volume: f32 = 0.6,
    /// The rain while a session runs or is paused.
    loop: ?zui.audio.Voice = null,
    /// The last chime, while it rings: the controls act on it too.
    bell: ?zui.audio.Voice = null,

    pub const Msg = enum { start, pause, stop, mode, sound, volume };

    fn plan(app: *const App) []const Part {
        return if (app.mode == 0) &pomodoro else &yoga;
    }

    fn audible(app: *const App) bool {
        return app.audio.status() != .unavailable;
    }

    pub fn update(app: *App, msg: Msg) void {
        switch (msg) {
            .start => {
                app.running = true;
                app.last_ms = null;
                app.loopOn();
                if (app.bell) |v| app.audio.pause(v, false);
            },
            .pause => {
                app.running = false;
                if (app.loop) |v| app.audio.pause(v, true);
                if (app.bell) |v| app.audio.pause(v, true);
            },
            .stop, .mode => {
                app.reset();
                app.bellOff();
            },
            .sound => if (app.sound) {
                if (app.running) app.loopOn();
            } else {
                app.loopOff();
                app.bellOff();
            },
            .volume => for ([_]?zui.audio.Voice{ app.loop, app.bell }) |voice| if (voice) |v| app.audio.setVolume(v, app.volume),
        }
    }

    /// The rain playing (again), if sound is on and there's a server.
    fn loopOn(app: *App) void {
        if (!app.sound) return;
        if (app.loop) |v| if (app.audio.playing(v)) return app.audio.pause(v, false);
        app.loop = app.audio.play(app.rain, .{ .loop = true, .volume = app.volume }) catch null;
    }

    fn loopOff(app: *App) void {
        if (app.loop) |v| app.audio.stop(v);
        app.loop = null;
    }

    fn bellOff(app: *App) void {
        if (app.bell) |v| app.audio.stop(v);
        app.bell = null;
    }

    /// Back to the start of the session; a chime ringing as it ends rings on.
    fn reset(app: *App) void {
        app.running = false;
        app.part = 0;
        app.left_ms = @as(i64, app.plan()[0].minutes) * 60_000;
        app.loopOff();
    }

    /// Time passes while it runs: the part counts down; at its end a chime and the next part (a Pomodoro goes round,
    /// a yoga session ends after its last pose).
    fn tick(app: *App, now: i64) void {
        defer app.last_ms = now;
        if (!app.running) return;
        app.left_ms -= now - (app.last_ms orelse now);
        while (app.left_ms <= 0) {
            if (app.sound) {
                app.bellOff();
                app.bell = app.audio.play(app.chime, .{ .volume = app.volume }) catch null;
            }
            const p = app.plan();
            if (app.part + 1 == p.len and app.mode == 1) return app.reset();
            app.part = (app.part + 1) % p.len;
            app.left_ms += @as(i64, p[app.part].minutes) * 60_000;
        }
    }

    fn screen(app: *const App, ui: *Ui) void {
        const secs: u64 = @intCast(@divTrunc(@max(app.left_ms, 0) + 999, 1000));
        const quiet = !app.audible();
        _ = ui.root().set(.padding, .all(.xl)).set(.gap, .lg).mount(.{
            ui.label("Focus").set(.role, .title),
            ui.segmented(&.{ "Pomodoro", "Yoga" }, .mode).set(.label, "Session").on(.change, .mode),
            ui.label(app.plan()[app.part].name).set(.role, .heading),
            ui.label(ui.fmt("{d:0>2}:{d:0>2}", .{ secs / 60, secs % 60 })).set(.role, .title),
            ui.row().set(.gap, .md).mount(.{
                if (app.running)
                    ui.button("Pause").on(.click, .pause)
                else
                    ui.button("Start").set(.kind, .primary).on(.click, .start),
                ui.button("Stop").on(.click, .stop),
            }),
            ui.switch_("Sound", .sound).set(.disabled, quiet).on(.change, .sound),
            ui.slider("Volume", .volume).set(.min, 0).set(.max, 1).set(.disabled, quiet or !app.sound).on(.change, .volume),
            ui.label(if (quiet) "No sound server: the session runs silently." else "Rain while it runs, a chime between parts.").set(.role, .caption),
        });
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "Focus";
        app.tick(f.time_ms);
        // Once a second while it runs, for the countdown.
        if (app.running) f.redrawIn(@intCast(@mod(app.left_ms, 1000) + 1));
        try zui.builder.render(f, app, screen);
    }
};

const Ui = zui.builder.Ui(App);

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const env = init.environ_map;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    // The audio thread wakes the window when the sound server comes or goes, so the sound controls follow at once.
    const wake = struct {
        fn wake(ctx: *anyopaque) void {
            zui.Ui.wake(@ptrCast(@alignCast(ctx)));
        }
    }.wake;
    var audio: zui.Audio = .init(gpa, .{ .name = "Focus", .app_id = "org.forinda.zui.Focus", .on_status = .{ .ctx = &ui, .call = wake }, .env = .{
        .pulse_server = env.get("PULSE_SERVER"),
        .pulse_runtime_path = env.get("PULSE_RUNTIME_PATH"),
        .xdg_runtime_dir = env.get("XDG_RUNTIME_DIR"),
        .pulse_cookie = env.get("PULSE_COOKIE"),
        .xdg_config_home = env.get("XDG_CONFIG_HOME"),
        .home = env.get("HOME"),
    } });
    audio.start();
    defer audio.deinit(); // before `ui` goes: the thread stops waking it
    const rain = try loadSound(gpa, &audio, sounds.rain.bytes);
    const chime = try loadSound(gpa, &audio, sounds.chime.bytes);

    var window = try zui.Window.openFromEnv(gpa, env, "Focus", null);
    defer window.close();
    var app: App = .{ .audio = &audio, .rain = rain, .chime = chime };
    try ui.run(init.io, &window, &app, App.build);
}

/// A WAV decoded and handed to `audio`, which keeps its own copy.
fn loadSound(gpa: std.mem.Allocator, audio: *zui.Audio, bytes: []const u8) !zui.audio.Sound {
    var pcm = try zui.media.wav.decode(gpa, bytes, .{});
    defer pcm.deinit(gpa);
    return audio.load(pcm);
}

const testing = std.testing;

/// A test's app: the sounds decoded, audio on the manual backend (a sink the test pulls).
const Fixture = struct {
    audio: zui.Audio,
    app: App = undefined,

    fn init(f: *Fixture) !void {
        f.audio = .init(testing.allocator, .{ .backend = .manual });
        f.audio.start();
        f.app = .{
            .audio = &f.audio,
            .rain = try loadSound(testing.allocator, &f.audio, sounds.rain.bytes),
            .chime = try loadSound(testing.allocator, &f.audio, sounds.chime.bytes),
        };
    }

    fn deinit(f: *Fixture) void {
        f.audio.deinit();
    }

    /// The mix's loudest sample over 20 ms.
    fn loudness(f: *Fixture) f32 {
        var out: [960 * 2]f32 = undefined;
        f.audio.render(&out);
        var peak: f32 = 0;
        for (out) |x| peak = @max(peak, @abs(x));
        return peak;
    }
};

/// One frame of `app` on a headless window `ms` after the last.
fn frameAfter(ui: *zui.Ui, w: *zui.headless.Window, app: *App, ms: i64) !void {
    w.advance(ms);
    try ui.run(testing.io, w, app, App.build);
}

test "focus: the rain plays while the session runs, pauses with it, and stops with it" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(testing.allocator, 360, 520, 1);
    defer w.close();
    try ui.run(testing.io, &w, &fx.app, App.build);
    try testing.expectEqual(@as(f32, 0), fx.loudness());
    const find: zui.testing.Finder = .of(&ui);
    zui.testing.click(&w, try find.one(.{ .role = .button, .label = "Start" }));
    try ui.run(testing.io, &w, &fx.app, App.build);
    try testing.expect(fx.app.running);
    try testing.expect(fx.loudness() > 0.01);
    // Paused: silent, the voice kept; started again: the same voice plays on.
    const v = fx.app.loop.?;
    zui.testing.click(&w, try zui.testing.Finder.of(&ui).one(.{ .role = .button, .label = "Pause" }));
    try ui.run(testing.io, &w, &fx.app, App.build);
    try testing.expectEqual(@as(f32, 0), fx.loudness());
    try testing.expect(fx.audio.playing(v));
    fx.app.update(.start);
    try testing.expectEqual(v, fx.app.loop.?);
    try testing.expect(fx.loudness() > 0.01);
    // Stopped: no voice, silence, the time back to its start.
    fx.app.update(.stop);
    try testing.expect(!fx.audio.playing(v));
    try testing.expectEqual(@as(f32, 0), fx.loudness());
    try testing.expectEqual(@as(i64, 25 * 60_000), fx.app.left_ms);
}

test "focus: the rain loops past its length; the sound switch and the volume act on it" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.app.update(.start);
    // Far past the two seconds the file holds: still playing.
    for (0..200) |_| _ = fx.loudness();
    try testing.expect(fx.audio.playing(fx.app.loop.?));
    fx.app.volume = 0;
    fx.app.update(.volume);
    try testing.expectEqual(@as(f32, 0), fx.loudness());
    fx.app.sound = false;
    fx.app.update(.sound);
    try testing.expectEqual(@as(?zui.audio.Voice, null), fx.app.loop);
    fx.app.sound = true;
    fx.app.volume = 0.6;
    fx.app.update(.sound);
    try testing.expect(fx.loudness() > 0.01);
}

test "focus: a part's end chimes and moves on; a yoga session ends after its last pose" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(testing.allocator, 360, 520, 1);
    defer w.close();
    fx.app.update(.start);
    try frameAfter(&ui, &w, &fx.app, 0);
    fx.app.loopOff(); // the rain off: the chime alone
    try testing.expectEqual(@as(f32, 0), fx.loudness());
    try frameAfter(&ui, &w, &fx.app, 25 * 60_000);
    try testing.expectEqual(@as(usize, 1), fx.app.part); // the break
    try testing.expect(fx.loudness() > 0.01); // the chime
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .heading, .label = "Break" });
    // Yoga: six minutes in, it's over.
    fx.app.mode = 1;
    fx.app.update(.mode);
    fx.app.update(.start);
    try frameAfter(&ui, &w, &fx.app, 0);
    for (0..6) |_| try frameAfter(&ui, &w, &fx.app, 60_000);
    try testing.expect(!fx.app.running);
    try testing.expectEqual(@as(usize, 0), fx.app.part);
}

test "focus: with no sound server the session still runs; the sound controls are disabled, saying why" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.audio.state.store(.unavailable, .release); // as a missing server leaves it
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(testing.allocator, 360, 520, 1);
    defer w.close();
    try ui.run(testing.io, &w, &fx.app, App.build);
    const find: zui.testing.Finder = .of(&ui);
    try testing.expect((try find.one(.{ .role = .@"switch", .label = "Sound" })).state.disabled);
    try testing.expect((try find.one(.{ .role = .slider, .label = "Volume" })).state.disabled);
    _ = try find.one(.{ .label = "No sound server: the session runs silently." });
    fx.app.update(.start);
    try testing.expect(fx.app.running);
    try testing.expectEqual(@as(?zui.audio.Voice, null), fx.app.loop);
    var audit = try zui.testing.audit(testing.allocator, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}

test "#1074 review: the controls act on a chime ringing too: volume, pause and stop; a session's last chime rings on" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(testing.allocator, 360, 520, 1);
    defer w.close();
    fx.app.update(.start);
    try frameAfter(&ui, &w, &fx.app, 0);
    fx.app.loopOff(); // the chime alone
    try frameAfter(&ui, &w, &fx.app, 25 * 60_000);
    try testing.expect(fx.loudness() > 0.01);
    fx.app.volume = 0;
    fx.app.update(.volume);
    try testing.expectEqual(@as(f32, 0), fx.loudness());
    fx.app.volume = 0.6;
    fx.app.update(.volume);
    fx.app.update(.pause);
    try testing.expectEqual(@as(f32, 0), fx.loudness());
    fx.app.update(.start);
    fx.app.loopOff();
    try testing.expect(fx.loudness() > 0.01);
    fx.app.update(.stop);
    try testing.expectEqual(@as(f32, 0), fx.loudness());
    // Yoga's last pose: the session ends, its chime rings on.
    fx.app.mode = 1;
    fx.app.update(.mode);
    fx.app.update(.start);
    try frameAfter(&ui, &w, &fx.app, 0);
    fx.app.loopOff();
    for (0..6) |_| try frameAfter(&ui, &w, &fx.app, 60_000);
    try testing.expect(!fx.app.running);
    try testing.expect(fx.loudness() > 0.01);
}
