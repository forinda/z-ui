//! An audio player (#1094): a sound played through `zui.audio` in a rect, as `videoPlayer` (#994) plays a video and
//! as the HTML audio element's controls behave (https://html.spec.whatwg.org/multipage/media.html#attr-media-controls).
//!
//! One row: play/pause, the time ("0:12 / 3:30"), a seek bar (a `slider` in seconds, its value said as a time) over an
//! overview of the sound's levels, mute and a volume slider. Keys to the focused player as the video player's: Space
//! and K play or pause, J and L go 10 s back and on, Left and Right 5 s, Home and End the start and the end, Up and
//! Down the volume, M mute. Nothing plays until asked (`Options.autoplay`, never under reduced motion).
//!
//! The time shown is what's heard: `Audio.position`, the mixer's place less the server's queue, not the wall clock.
//! With no sound server (`Audio.status` `unavailable`) the play control is off and the player says why; the length
//! and overview still show.
//!
//! For screen readers the player is one focusable `group` node named by `Options.label`, its value its state and time
//! ("Playing, 0:12 of 3:30", "Ended" at its end), the controls inside it.
//!
//! ponytail: the overview is worked out once by `AudioView.init`, on the caller's thread, from at most
//! `overview_frames` frames spread over the sound (a peak between them can be missed); a task on `Frame.io` when
//! sounds outgrow `media.wav.Options.max_samples`. An end is seen when the mixer has mixed it, up to the server's
//! latency before it's heard.
const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const audio = @import("../audio/audio.zig");
const Streamed = @import("../audio/streamed.zig").Streamed;
const lucide = @import("../icons/lucide.zig");
const common = @import("common.zig");
const button = @import("button.zig");
const slider = @import("slider.zig");
const label = @import("label.zig");
const preview = @import("preview.zig");
const measure = @import("../text/measure.zig");

/// The overview's columns.
pub const bins = 128;
/// Frames looked at for the overview, spread over the sound.
pub const overview_frames = 1 << 20;
/// What J and L move by, in seconds.
pub const jump_s = 10;
/// What Left and Right move by, in seconds.
pub const step_s = 5;
/// What Up and Down move the volume by.
pub const volume_step = 0.1;

/// A sound being played: the app keeps it beside the `Audio` it plays through (which must outlive it).
pub const AudioView = struct {
    audio: *audio.Audio,
    /// The view's own copy of the samples, loaded into the `Audio`; null for a streamed one.
    sound: ?audio.Sound,
    /// #1100: a sound decoded as it plays (the app's, outliving the view); no overview.
    streamed: ?*Streamed = null,
    /// Playing or paused; null before the first play and after the end.
    voice: ?audio.Voice = null,
    length_s: f64,
    /// Each column's loudest sample, 0..255.
    peaks: [bins]u8,
    /// Where it is while no voice plays (paused, before, after a seek).
    at_s: f64 = 0,
    playing: bool = false,
    ended: bool = false,
    /// A streamed one stopped partway by an error (a read, a decode), not its end: `play` tries again from there.
    failed: bool = false,
    /// 0..1, as the volume slider shows it.
    volume: f32 = 1,
    /// #993: how fast it's read (a video's rate), its pitch with it.
    speed: f32 = 1,
    muted: bool = false,

    /// A view of `pcm` (copied: the caller's may go) on `a`; nothing playing. `error.TooManySounds` past
    /// `audio.max_sounds`.
    pub fn init(a: *audio.Audio, pcm: audio.Pcm) audio.Error!AudioView {
        const frames = pcm.frames();
        return .{
            .audio = a,
            .sound = try a.load(pcm),
            .length_s = if (pcm.rate == 0) 0 else @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(pcm.rate)),
            .peaks = overview(pcm),
        };
    }

    /// #1100: a view of a sound decoded as it plays (`Streamed`, the app's to free after the view): its length
    /// as the stream knows it (none: 0), no overview.
    pub fn initStreamed(a: *audio.Audio, st: *Streamed) AudioView {
        return .{ .audio = a, .sound = null, .streamed = st, .length_s = st.length() orelse 0, .peaks = @splat(0) };
    }

    /// Stops it and frees its samples.
    pub fn deinit(v: *AudioView) void {
        if (v.streamed) |st| st.pause() else if (v.voice) |x| v.audio.stop(x);
        if (v.sound) |snd| v.audio.unload(snd);
        v.* = undefined;
    }

    /// Where it's heard, in seconds.
    pub fn position(v: *AudioView) f64 {
        if (v.streamed) |st| return if (v.playing) @min(st.position(), if (v.length_s > 0) v.length_s else std.math.inf(f64)) else v.at_s;
        if (v.playing) if (v.voice) |x| if (v.audio.position(x)) |p| return @min(p, v.length_s);
        return v.at_s;
    }

    /// Plays from where it is (the start again once ended); false with no sound output.
    pub fn play(v: *AudioView) bool {
        if (v.playing) return true;
        v.failed = false;
        if (v.ended) {
            v.ended = false;
            v.at_s = 0;
        }
        if (v.streamed) |st| {
            if (st.voice == null) st.seek(v.at_s);
            if (!st.play(v.gain())) return false;
            v.voice = st.voice;
            v.playing = true;
            return true;
        }
        if (v.voice) |x| if (!v.audio.playing(x)) {
            v.voice = null;
        };
        if (v.voice == null) {
            v.voice = v.audio.play(v.sound.?, .{ .paused = true, .volume = v.gain() }) catch return false;
            v.audio.setSpeed(v.voice.?, v.speed);
        }
        v.audio.seek(v.voice.?, v.at_s);
        v.audio.pause(v.voice.?, false);
        v.playing = true;
        return true;
    }

    /// Pauses where it's heard: the mix set back there, so it goes on from what was last heard.
    pub fn pause(v: *AudioView) void {
        if (!v.playing) return;
        v.at_s = v.position();
        v.playing = false;
        if (v.streamed) |st| {
            // Its song and place as the pause took them (the mixer may have crossed into the next meanwhile).
            st.pause();
            v.at_s = st.position();
            return;
        }
        if (v.voice) |x| {
            v.audio.pause(x, true);
            v.audio.seek(x, v.at_s);
        }
    }

    /// Goes to `t` seconds (held to the sound; NaN the start), playing or not.
    pub fn seek(v: *AudioView, t: f64) void {
        v.at_s = if (std.math.isNan(t)) 0 else if (v.streamed != null and v.length_s == 0) @max(t, 0) else std.math.clamp(t, 0, v.length_s);
        v.ended = false;
        if (v.streamed) |st| return st.seek(v.at_s);
        if (v.voice) |x| v.audio.seek(x, v.at_s);
    }

    /// Sets the volume (held to 0..1) and mute.
    pub fn setVolume(v: *AudioView, volume: f32, muted: bool) void {
        v.volume = if (std.math.isNan(volume)) 1 else std.math.clamp(volume, 0, 1);
        v.muted = muted;
        if (v.voice) |x| v.audio.setVolume(x, v.gain());
    }

    /// #993: reads it `speed` times as fast (`Audio.setSpeed`: 1/16..16, NaN 1). ponytail: a streamed one plays at
    /// 1 (a stream's voice has no speed of its own).
    pub fn setSpeed(v: *AudioView, speed: f32) void {
        v.speed = if (std.math.isNan(speed)) 1 else std.math.clamp(speed, 1.0 / 16.0, 16);
        if (v.voice) |x| v.audio.setSpeed(x, v.speed);
    }

    fn gain(v: *const AudioView) f32 {
        return if (v.muted) 0 else v.volume;
    }

    /// A voice gone while it played: it reached the end (`ended`). Called by the player each frame; an app driving
    /// a view itself calls it before reading `playing`.
    pub fn follow(v: *AudioView) void {
        if (v.streamed) |st| {
            // Decoding kept ahead (#1100), its end seen once the ring's played; a chain's song heard its length.
            st.update();
            v.length_s = st.length() orelse 0;
            if (v.playing and st.ended()) {
                st.voice = null;
                v.voice = null;
                v.playing = false;
                if (st.failedPartway()) {
                    // Stopped where it was heard: not the end, and said so.
                    v.failed = true;
                    v.at_s = st.position();
                } else {
                    v.ended = true;
                    v.at_s = if (v.length_s > 0) v.length_s else st.position();
                }
            }
            return;
        }
        if (!v.playing) return;
        const x = v.voice orelse return;
        if (v.audio.playing(x)) return;
        v.voice = null;
        v.playing = false;
        v.ended = true;
        v.at_s = v.length_s;
    }
};

/// Each column's loudest sample, scaled to 0..255; a sample not finite counts as 0.
fn overview(pcm: audio.Pcm) [bins]u8 {
    var out: [bins]u8 = @splat(0);
    const frames = pcm.frames();
    if (frames == 0 or pcm.channels == 0) return out;
    const stride = @max(1, frames / overview_frames);
    var i: usize = 0;
    while (i < frames) : (i += stride) {
        const col = i * bins / frames;
        var peak: f32 = 0;
        for (pcm.samples[i * pcm.channels ..][0..pcm.channels]) |x| {
            if (std.math.isFinite(x)) peak = @max(peak, @abs(x));
        }
        const level: u8 = @intFromFloat(@min(peak, 1) * 255);
        out[col] = @max(out[col], level);
    }
    return out;
}

pub const Options = struct {
    /// Tells apart players built by the same call.
    key: u64 = 0,
    /// What it is, for screen readers.
    label: []const u8 = "Audio",
    /// Starts playing at its first frame, unless motion is reduced.
    autoplay: bool = false,
};

/// The player in `rect`: its controls in a row across it.
pub fn audioPlayer(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, view: *AudioView, opts: Options) error{OutOfMemory}!void {
    const id = f.id(src, opts.key);
    try f.pushId(id);
    defer f.popId();
    const no_output = view.audio.status() == .unavailable;
    // A streamed one decoded off the frame's thread where there's an Io (#1120 review).
    if (view.streamed) |st| if (f.io) |io| st.useIo(io);
    view.follow();
    if (opts.autoplay and !view.playing and !view.ended and view.voice == null and view.at_s == 0 and !f.reduceMotion() and !no_output) {
        // Once: a pause after it leaves a voice.
        _ = view.play();
    }

    const i = try f.interact(id, rect, .{ .focus = true });
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const k = e.key;
        if (k.mods.ctrl or k.mods.alt or k.mods.super) continue;
        switch (k.sym) {
            .space, .k => if (!k.repeat and !no_output) toggle(view),
            .j => view.seek(view.position() - jump_s),
            .l => view.seek(view.position() + jump_s),
            .left => view.seek(view.position() - step_s),
            .right => view.seek(view.position() + step_s),
            .home => view.seek(0),
            // A length not known (a chain's earlier song the stream couldn't measure): no end to go to.
            .end => if (view.length_s > 0) view.seek(view.length_s),
            .up => view.setVolume(view.volume + volume_step, false),
            .down => view.setVolume(view.volume - volume_step, view.muted),
            .m => if (!k.repeat) view.setVolume(view.volume, !view.muted),
            else => {},
        }
    };
    view.follow();

    const now = view.position();
    const state_text: []const u8 = if (no_output) "No sound output" else if (view.failed) "Can't play" else if (view.ended) "Ended" else if (view.playing) "Playing" else "Paused";
    try f.beginNode(.{
        .id = id,
        .role = .group,
        .label = opts.label,
        .value = try std.fmt.allocPrint(f.arena, "{s}, {f} of {f}", .{ state_text, lengthOf(now), lengthOf(view.length_s) }),
        .bounds = rect,
    });
    defer f.endNode();
    // The time moves while it plays: a frame each quarter second.
    // A streamed one refilled by `follow` a frame: asked often enough that a short ring never runs dry.
    if (view.playing) f.redrawIn(if (view.streamed) |st| @min(250, st.refillMs()) else 250);

    const s = f.scale;
    const t = f.theme;
    const ch = common.controlHeight(f);
    const pad = @round(t.spacing.sm * s);
    const row: Rect = .{ .x = rect.x + pad, .y = rect.y + @round((rect.h - ch) / 2), .w = rect.w - 2 * pad, .h = ch };
    var x = row.x;
    var end = row.x + row.w;

    const play_icon = if (view.ended) lucide.rotate_ccw else if (view.playing) lucide.pause else lucide.play;
    const play_text: []const u8 = if (view.ended) "Replay" else if (view.playing) "Pause" else "Play";
    if (try button.iconButton(f, src, .{ .x = x, .y = row.y, .w = ch, .h = ch }, play_icon, play_text, .{ .key = 1, .variant = .flat, .disabled = no_output })) {
        toggle(view);
        f.redraw = true;
    }
    x += ch + pad;

    // Volume at the end, when the row has room for it and a seek bar: mute, then its slider.
    const vol_w = 3 * ch;
    if (end - x >= ch + pad + vol_w + 4 * ch) {
        end -= vol_w;
        var vol = view.volume;
        if (try slider.slider(f, src, .{ .x = end, .y = row.y, .w = vol_w, .h = ch }, "Volume", &vol, 0, 1, .{ .key = 2, .step = volume_step, .value_text = percent })) {
            view.setVolume(vol, false);
            f.redraw = true;
        }
        end -= pad + ch;
        const mute_icon = if (view.muted or view.volume == 0) lucide.volume_x else lucide.volume_2;
        const mute_text: []const u8 = if (view.muted) "Unmute" else "Mute";
        if (try button.iconButton(f, src, .{ .x = end, .y = row.y, .w = ch, .h = ch }, mute_icon, mute_text, .{ .key = 3, .variant = .flat })) {
            view.setVolume(view.volume, !view.muted);
            f.redraw = true;
        }
        end -= pad;
    }

    const time = try std.fmt.allocPrint(f.arena, "{f} / {f}", .{ lengthOf(view.position()), lengthOf(view.length_s) });
    const time_w = @ceil(measure.width(f.faces, time, t.text_sizes.body * s));
    if (x + time_w <= end) {
        try label.label(f, .{ .x = x, .y = row.y, .w = time_w, .h = ch }, time, .{});
        x += time_w + pad;
    }
    if (end - x >= ch) {
        const bar: Rect = .{ .x = x, .y = row.y, .w = end - x, .h = ch };
        try drawOverview(f, bar, view);
        var at: f32 = @floatCast(view.position());
        if (try slider.slider(f, src, bar, "Seek", &at, 0, @floatCast(view.length_s), .{ .key = 4, .step = step_s, .value_text = timeText, .disabled = view.length_s <= 0 })) {
            view.seek(at);
            f.redraw = true;
        }
    }
    if (no_output) try f.describeBy(id, "No sound output: playback is off");
    if (i.focused) try common.focusRing(f, rect, 0);
}

/// The sound's levels behind the seek bar: a column each, the part played in the accent.
fn drawOverview(f: *Ui.Frame, bar: Rect, view: *AudioView) !void {
    const c = f.theme.colors;
    const played = if (view.length_s > 0) view.position() / view.length_s else 0;
    const col_w = bar.w / bins;
    if (col_w <= 0) return;
    for (view.peaks, 0..) |p, k| {
        const h = @max(1, @round(bar.h * @as(f32, @floatFromInt(p)) / 255));
        const cx = bar.x + col_w * @as(f32, @floatFromInt(k));
        const done = @as(f64, @floatFromInt(k)) / bins < played;
        const color = (if (done) c.accent else c.text_muted).fade(0.35);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = @floor(cx), .y = @round(bar.y + (bar.h - h) / 2), .w = @max(1, @floor(col_w)), .h = h }, .color = color } });
    }
}

fn toggle(view: *AudioView) void {
    if (view.playing) view.pause() else _ = view.play();
}

fn lengthOf(seconds: f64) preview.Length {
    const ns = seconds * std.time.ns_per_s;
    return .{ .ns = if (std.math.isFinite(ns)) @intFromFloat(std.math.clamp(ns, 0, 4e18)) else 0 };
}

fn timeText(arena: std.mem.Allocator, seconds: f32) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{lengthOf(seconds)});
}

fn percent(arena: std.mem.Allocator, v: f32) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{d}%", .{@round(v * 100)});
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Theme = @import("../core/theme.zig").Theme;

/// Test-only: `seconds` of a sine at 48 kHz, mono, louder toward the end.
fn testSamples(gpa: std.mem.Allocator, seconds: usize) ![]f32 {
    const n = seconds * audio.rate;
    const s = try gpa.alloc(f32, n);
    for (s, 0..) |*x, k| {
        const ramp: f32 = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
        x.* = 0.8 * ramp * @sin(@as(f32, @floatFromInt(k)) * 0.05);
    }
    return s;
}

const Fixture = struct {
    samples: []f32,
    a: audio.Audio,
    view: AudioView,
    t: t_ui.TestUi,
    nodes: []const @import("../core/semantics.zig").Node = &.{},

    fn init(s: *Fixture, seconds: usize) !void {
        s.samples = try testSamples(testing.allocator, seconds);
        errdefer testing.allocator.free(s.samples);
        s.a = .init(testing.allocator, .{ .backend = .manual });
        s.a.start();
        errdefer s.a.deinit();
        s.view = try .init(&s.a, .{ .rate = audio.rate, .channels = 1, .samples = s.samples });
        errdefer s.view.deinit();
        try s.t.init();
    }

    fn deinit(s: *Fixture) void {
        s.t.deinit();
        s.view.deinit();
        s.a.deinit();
        testing.allocator.free(s.samples);
    }

    fn frame(s: *Fixture, opts: Options) !void {
        var f = try s.t.frame(480, 48, 1);
        try audioPlayer(&f, @src(), whole, &s.view, opts);
        try f.end();
        s.nodes = f.semantics.nodes.items;
    }

    /// `seconds` of the mix pulled, as the server would.
    fn hear(s: *Fixture, seconds: f64) !void {
        const n: usize = @intFromFloat(seconds * audio.rate);
        const out = try testing.allocator.alloc(f32, n * audio.channels);
        defer testing.allocator.free(out);
        s.a.render(out);
    }

    fn value(s: *Fixture) []const u8 {
        for (s.nodes) |n| if (n.role == .group and std.mem.eql(u8, n.label, "Audio")) return n.value;
        return "";
    }

    fn node(s: *Fixture, role: @import("../core/semantics.zig").Role, name: []const u8) ?@import("../core/semantics.zig").Node {
        for (s.nodes) |n| if (n.role == role and std.mem.eql(u8, n.label, name)) return n;
        return null;
    }
};

const whole: Rect = .{ .x = 0, .y = 0, .w = 480, .h = 48 };

test "#1100: a streamed view plays through the mixer to its end; a replay starts it over" {
    const gpa = testing.allocator;
    const stream_mod = @import("../media/opus/stream.zig");
    const st = try stream_mod.Stream.open(gpa, .{ .memory = @embedFile("../media/testdata/opus_stream/mono.opus") });
    defer st.close();
    var a = audio.Audio.init(gpa, .{ .backend = .manual });
    defer a.deinit();
    a.start();
    const sd = try Streamed.init(gpa, &a, st, .{});
    defer sd.deinit();
    var v = AudioView.initStreamed(&a, sd);
    defer v.deinit();
    try testing.expectApproxEqAbs(@as(f64, 3), v.length_s, 0.001);
    try testing.expect(v.play());
    var out: [960 * 2]f32 = undefined;
    var rounds: usize = 0;
    while (!v.ended and rounds < 400) : (rounds += 1) {
        v.follow();
        a.render(&out);
    }
    try testing.expect(v.ended);
    try testing.expectApproxEqAbs(@as(f64, 3), v.position(), 0.001);
    // Again from the start.
    try testing.expect(v.play());
    a.render(&out);
    try testing.expect(v.position() < 0.1);
    v.seek(2);
    try testing.expectEqual(@as(f64, 2), v.at_s);
}

test "#1094: nothing plays until asked; a click on play plays, the time follows what's heard; pause holds it" {
    var s: Fixture = undefined;
    try s.init(30);
    defer s.deinit();
    try s.frame(.{});
    try testing.expect(!s.view.playing);
    try testing.expectEqualStrings("Paused, 0:00 of 0:30", s.value());
    const play = s.node(.button, "Play").?;
    t_ui.click(&s.t.ui, play.bounds.x + 4, play.bounds.y + 4);
    try s.frame(.{});
    try testing.expect(s.view.playing);
    try s.hear(12.5);
    try s.frame(.{});
    try testing.expectEqualStrings("Playing, 0:12 of 0:30", s.value());
    const pause = s.node(.button, "Pause").?;
    t_ui.click(&s.t.ui, pause.bounds.x + 4, pause.bounds.y + 4);
    try s.frame(.{});
    try testing.expect(!s.view.playing);
    try s.hear(5);
    try s.frame(.{});
    try testing.expectEqualStrings("Paused, 0:12 of 0:30", s.value());
    try testing.expectEqualStrings("0:12", s.node(.slider, "Seek").?.value);
}

test "#1094: keys to the focused player: Space and K, L and J 10 s, Right and Left 5 s, Home and End, Up/Down, M" {
    var s: Fixture = undefined;
    try s.init(60);
    defer s.deinit();
    try s.frame(.{});
    t_ui.click(&s.t.ui, 470, 2); // the player's own region: focus
    try s.frame(.{});
    t_ui.key(&s.t.ui, .space);
    try s.frame(.{});
    try testing.expect(s.view.playing);
    t_ui.key(&s.t.ui, .k);
    try s.frame(.{});
    try testing.expect(!s.view.playing);
    t_ui.key(&s.t.ui, .l);
    try s.frame(.{});
    try testing.expectEqual(@as(f64, 10), s.view.position());
    t_ui.key(&s.t.ui, .right);
    try s.frame(.{});
    try testing.expectEqual(@as(f64, 15), s.view.position());
    t_ui.key(&s.t.ui, .left);
    try s.frame(.{});
    t_ui.key(&s.t.ui, .j);
    try s.frame(.{});
    try testing.expectEqual(@as(f64, 0), s.view.position());
    t_ui.key(&s.t.ui, .end);
    try s.frame(.{});
    try testing.expectEqual(@as(f64, 60), s.view.position());
    t_ui.key(&s.t.ui, .home);
    try s.frame(.{});
    try testing.expectEqual(@as(f64, 0), s.view.position());
    t_ui.key(&s.t.ui, .down);
    try s.frame(.{});
    try testing.expectApproxEqAbs(@as(f32, 0.9), s.view.volume, 1e-6);
    t_ui.key(&s.t.ui, .m);
    try s.frame(.{});
    try testing.expect(s.view.muted);
    try testing.expect(s.node(.button, "Unmute") != null);
    t_ui.key(&s.t.ui, .up); // the volume up unmutes
    try s.frame(.{});
    try testing.expect(!s.view.muted);
    t_ui.keyWith(&s.t.ui, .l, .{ .ctrl = true });
    try s.frame(.{});
    try testing.expectEqual(@as(f64, 0), s.view.position());
}

test "#1094: a seek while playing goes on from there; the end is said, play then starts again" {
    var s: Fixture = undefined;
    try s.init(10);
    defer s.deinit();
    try s.frame(.{});
    try testing.expect(s.view.play());
    s.view.seek(8);
    try s.hear(1);
    try s.frame(.{});
    try testing.expectEqualStrings("Playing, 0:09 of 0:10", s.value());
    try s.hear(1.5);
    try s.frame(.{});
    try testing.expect(s.view.ended);
    try testing.expectEqualStrings("Ended, 0:10 of 0:10", s.value());
    try testing.expect(s.node(.button, "Replay") != null);
    try testing.expect(s.view.play());
    try s.hear(2);
    try s.frame(.{});
    try testing.expectEqualStrings("Playing, 0:02 of 0:10", s.value());
}

test "#1094: muted, the voice is silent; its volume back as it was" {
    var s: Fixture = undefined;
    try s.init(5);
    defer s.deinit();
    try testing.expect(s.view.play());
    s.view.setVolume(0.5, true);
    var out: [8]f32 = undefined;
    s.a.render(&out);
    for (out) |x| try testing.expectEqual(@as(f32, 0), x);
    s.view.setVolume(std.math.nan(f32), false);
    try testing.expectEqual(@as(f32, 1), s.view.volume);
}

test "#1094: autoplay plays at once, but not under reduced motion" {
    var s: Fixture = undefined;
    try s.init(5);
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame(.{ .autoplay = true });
    try testing.expect(!s.view.playing);
    s.t.ui.reduced_motion = false;
    try s.frame(.{ .autoplay = true });
    try testing.expect(s.view.playing);
    s.view.pause();
    try s.frame(.{ .autoplay = true }); // once only
    try testing.expect(!s.view.playing);
}

test "#1094: no sound output: play off and said, the length and overview still shown" {
    var s: Fixture = undefined;
    try s.init(5);
    defer s.deinit();
    s.a.state.store(.unavailable, .release);
    try s.frame(.{});
    try testing.expect(s.node(.button, "Play").?.state.disabled);
    try testing.expectEqualStrings("No sound output, 0:00 of 0:05", s.value());
    t_ui.key(&s.t.ui, .space);
    try s.frame(.{});
    try testing.expect(!s.view.playing);
    try testing.expect(!s.view.play());
    var peaks: u32 = 0;
    for (s.view.peaks) |p| peaks += p;
    try testing.expect(peaks > 0);
}

test "#1094: the overview: each column's loudest sample; not finite counts as silence" {
    var samples: [4 * bins]f32 = undefined;
    for (&samples, 0..) |*x, k| x.* = ([_]f32{ 0, 0.5, -1, std.math.nan(f32) })[k % 4];
    const o = overview(.{ .rate = audio.rate, .channels = 2, .samples = &samples });
    // Two frames a column: |0|,|0.5| then |-1|,NaN.
    try testing.expectEqual(@as(u8, 255), o[0]);
    const none = overview(.{ .rate = audio.rate, .channels = 1, .samples = &.{} });
    try testing.expectEqual(@as(u8, 0), none[0]);
}

test "#1094: goldens dark, light and high contrast, partly played; audited" {
    const golden = @import("../render/golden.zig");
    inline for (.{ .{ "dark", Theme.dark }, .{ "light", Theme.light }, .{ "high_contrast", Theme.dark.highContrast() } }) |v| {
        var s: Fixture = undefined;
        try s.init(30);
        defer s.deinit();
        s.t.ui.theme = v[1];
        s.view.seek(12);
        var f = try s.t.frame(480, 48, 1);
        try audioPlayer(&f, @src(), whole, &s.view, .{});
        const b = try s.t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, "audio_player_" ++ v[0]);
        var found = try @import("../core/audit.zig").audit(testing.allocator, .fromFrame(&f, b));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}

test "#1094: out of memory building the player leaves nothing behind" {
    const samples = try testSamples(testing.allocator, 2);
    defer testing.allocator.free(samples);
    const Run = struct {
        fn run(gpa: std.mem.Allocator, data: []f32) !void {
            var a: audio.Audio = .init(gpa, .{ .backend = .manual });
            a.start();
            defer a.deinit();
            var view = try AudioView.init(&a, .{ .rate = audio.rate, .channels = 1, .samples = data });
            defer view.deinit();
            var ui = Ui.init(gpa);
            defer ui.deinit();
            for (0..2) |k| {
                var f = try ui.begin(480, 48, 1);
                if (k == 0) _ = view.play();
                try audioPlayer(&f, @src(), whole, &view, .{});
                try f.end();
            }
        }
    };
    try testing.checkAllAllocationFailures(t_ui.no_growth, Run.run, .{samples});
}

test "#1120 review: a streamed song whose file is cut short stops where it was heard, said so, not as ended" {
    const gpa = testing.allocator;
    const stream_mod = @import("../media/opus/stream.zig");
    const source = @import("../media/source.zig");
    const bytes = @embedFile("../media/testdata/opus_stream/long.opus");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.opus", .data = bytes });
    const file = try source.File.open(gpa, testing.io, tmp.dir, "f.opus", .{ .block_size = 4096, .budget = 8192 });
    defer file.close();
    const st = try stream_mod.Stream.open(gpa, .{ .file = file });
    defer st.close();
    var a = audio.Audio.init(gpa, .{ .backend = .manual });
    defer a.deinit();
    a.start();
    const sd = try Streamed.init(gpa, &a, st, .{});
    defer sd.deinit();
    var v = AudioView.initStreamed(&a, sd);
    defer v.deinit();
    try testing.expect(v.play());
    var out: [960 * 2]f32 = undefined;
    for (0..50) |_| {
        v.follow();
        a.render(&out);
    }
    // The file shrinks under it: what's decoded ahead plays, then it stops.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.opus", .data = bytes[0 .. bytes.len / 3] });
    var rounds: usize = 0;
    while (v.playing and rounds < 2000) : (rounds += 1) {
        v.follow();
        a.render(&out);
    }
    try testing.expect(!v.playing);
    try testing.expect(v.failed);
    try testing.expect(!v.ended);
    try testing.expect(v.at_s < v.length_s - 1);
}

test "#1120 review: with no length known the seek bar is off and End goes nowhere" {
    var s: Fixture = undefined;
    try s.init(5);
    defer s.deinit();
    // What a chain's song the stream couldn't measure looks like to the player.
    s.view.length_s = 0;
    s.view.at_s = 3;
    try s.frame(.{});
    try testing.expect(s.node(.slider, "Seek").?.state.disabled);
    t_ui.click(&s.t.ui, 470, 2); // the player's own region: focus
    try s.frame(.{});
    t_ui.key(&s.t.ui, .end);
    try s.frame(.{});
    try testing.expectEqual(@as(f64, 3), s.view.position());
}
