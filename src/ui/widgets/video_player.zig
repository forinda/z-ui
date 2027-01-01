//! A video player (#994): a `media.Video`'s frames drawn fitted in a rect, as the HTML video element's controls and
//! GNOME's video players behave (https://html.spec.whatwg.org/multipage/media.html#attr-media-controls).
//!
//! The poster shows until playback starts (`Options.autoplay`, never under reduced motion). A bar of controls over the
//! bottom: play/pause, the time ("0:12 / 1:30"), a seek bar (a `slider` in seconds), a captions menu when there are
//! caption tracks, fullscreen (the window's, through `Frame.window_request`). It shows while paused, while the pointer
//! is over the video or the focus is inside it, and for `controls_ms` after the pointer or a key last moved there.
//! Keys to the focused video: Space and K play or pause, J and L go 10 s back and on, Left and Right 5 s, Home and End
//! the start and the end, F fullscreen, C captions on or off; with a sound (#993, `VideoView.withSound`) M mutes and
//! Up and Down move its volume. A click on the picture plays or pauses. Captions show
//! over the picture (`captions.zig`), above the bar while it shows.
//!
//! #993: a video's sound (`withSound`) plays through `zui.audio` beside it, and its heard time (`Audio.position`) is
//! the clock: each frame the player is drawn toward it (`media.video.Player.steer`), frames held or dropped to keep
//! within one, a jump a seek. Pause, seek and the end go to both; once the sound is over the wall clock goes on.
//!
//! For screen readers the video is one focusable `image` node named by `Options.label`, its value its state and time
//! ("Playing, 0:12 of 1:30"), the controls inside it. ponytail: AT-SPI's ROLE_VIDEO isn't used (its number unchecked
//! here); no volume slider (keys and a mute button); no buffering spinner (#982: under `run` frames
//! decode in a task on `Frame.io`, the last frame held while it catches up; without an Io in `Player.update`).
const std = @import("std");
const Ui = @import("../core/Ui.zig");
const DrawList = @import("../render/DrawList.zig");
const path = @import("../render/path.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const video = @import("../media/video.zig");
const subtitles = @import("../media/subtitles.zig");
const lucide = @import("../icons/lucide.zig");
const common = @import("common.zig");
const image = @import("image.zig");
const button = @import("button.zig");
const slider = @import("slider.zig");
const label = @import("label.zig");
const menu = @import("menu.zig");
const menu_button = @import("menu_button.zig");
const captions = @import("captions.zig");
const preview = @import("preview.zig");
const audio = @import("../audio/audio.zig");
const audio_player = @import("audio_player.zig");

/// How long the controls stay after the pointer or a key last moved over a playing video.
pub const controls_ms = 3000;
/// What J and L, and Left and Right, move by.
pub const jump_ns = 10 * std.time.ns_per_s;
/// What Left and Right move by.
pub const step_ns = 5 * std.time.ns_per_s;

/// A video being played: the app keeps it beside the `Video` it plays (which must outlive it).
pub const VideoView = struct {
    player: video.Player,
    /// Playback asked for once: the poster gives way to the frames.
    started: bool = false,
    /// The caption track shown, an index into `Options.captions`; null none.
    caption: ?usize = null,
    /// The one C turns back on.
    last_caption: usize = 0,
    /// The frame clock's time until which the controls show.
    active_until_ms: i64 = 0,
    /// Where the pointer was last frame (pixels), so a move keeps the controls.
    last_pointer: ?[2]f32 = null,
    /// #993: the video's sound, played through an `Audio`; its heard time the player's clock (`withSound`).
    sound: ?audio_player.AudioView = null,
    /// Where the sound's first sample falls on the player's clock.
    sound_start_ns: i64 = 0,

    /// A view of `v` (borrowed: it outlives the view) with a player of its own; nothing playing.
    pub fn init(gpa: std.mem.Allocator, v: *const video.Video, opts: video.PlayerOptions) error{OutOfMemory}!VideoView {
        return .{ .player = try .init(gpa, v, opts) };
    }

    /// Frees the player (and its sound).
    pub fn deinit(v: *VideoView) void {
        if (v.sound) |*s| s.deinit();
        v.player.deinit();
    }

    /// #993: decodes the video's sound (`media.video.Video.sound`) and plays it through `a` beside the picture, its
    /// heard time the clock the frames follow. False when the video has none zui decodes.
    pub fn withSound(v: *VideoView, gpa: std.mem.Allocator, a: *audio.Audio) !bool {
        const s = (try v.player.video.sound(gpa)) orelse return false;
        defer gpa.free(s.pcm.samples);
        if (v.sound) |*old| old.deinit();
        v.sound = null;
        v.sound = try audio_player.AudioView.init(a, s.pcm);
        v.sound_start_ns = s.start_ns;
        // A sound attached mid-play joins it at the next frame, from where the picture is then (`syncSound`).
        return true;
    }

    /// #993: plays at `rate` (held to `media.video.Clock`'s 1/16..16), the sound read as fast (its pitch with it).
    pub fn setRate(v: *VideoView, rate: f64, wall_ns: i64) void {
        v.player.setRate(rate, wall_ns);
        if (v.sound) |*s| s.setSpeed(@floatCast(v.player.clock.rate));
    }

    /// Whether the clock runs.
    pub fn playing(v: *const VideoView) bool {
        return v.player.clock.playing;
    }
};

/// A caption track and what the captions menu calls it.
pub const CaptionTrack = struct {
    label: []const u8,
    track: *const subtitles.Track,
};

/// How a player shows: its label, fit, the caption tracks offered, autoplay, its key.
pub const Options = struct {
    /// Tells apart videos built by the same call.
    key: u64 = 0,
    /// What it is, for screen readers.
    label: []const u8 = "Video",
    fit: image.Fit = .contain,
    captions: []const CaptionTrack = &.{},
    /// Starts playing at its first frame, unless motion is reduced.
    autoplay: bool = false,
};

/// What a frame of the player asked of the app.
pub const Result = struct {
    /// Fullscreen asked for (true) or left (false) this frame: the window's request is made; the app lays the
    /// video out over the window while it's fullscreen.
    fullscreen: ?bool = null,
};

/// The video in `rect`, its controls and captions over it.
pub fn videoPlayer(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, view: *VideoView, opts: Options) !Result {
    var result: Result = .{};
    const id = f.id(src, opts.key);
    // Review of #1083: its controls and captions under its own id, so two players at one place never share one.
    try f.pushId(id);
    defer f.popId();
    const wall = f.time_ms * std.time.ns_per_ms;
    const p = &view.player;
    const length = p.video.duration_ns;
    if (opts.autoplay and !view.started and !f.reduceMotion()) start(view, wall);
    if (view.caption) |c| if (c >= opts.captions.len) {
        view.caption = null;
    };

    // The video's region first: the controls built after it take their own clicks.
    const within = try f.beginWithin(id, rect);
    const i = try f.interact(id, rect, .{ .click = true, .focus = true });
    if (i.clicked) toggle(view, wall);
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const k = e.key;
        if (k.mods.ctrl or k.mods.alt or k.mods.super) continue;
        view.active_until_ms = f.time_ms + controls_ms;
        switch (k.sym) {
            .space, .k => if (!k.repeat) toggle(view, wall),
            .j => seekBy(view, -jump_ns, wall),
            .l => seekBy(view, jump_ns, wall),
            .left => seekBy(view, -step_ns, wall),
            .right => seekBy(view, step_ns, wall),
            .home => seekTo(view, 0, wall),
            .end => seekTo(view, length, wall),
            .f => if (!k.repeat) {
                result.fullscreen = !f.window.state.fullscreen;
            },
            // #993: the sound's volume and mute.
            .m => if (!k.repeat) if (view.sound) |*snd| snd.setVolume(snd.volume, !snd.muted),
            .up => if (view.sound) |*snd| snd.setVolume(snd.volume + audio_player.volume_step, false),
            .down => if (view.sound) |*snd| snd.setVolume(snd.volume - audio_player.volume_step, snd.muted),
            .c => if (!k.repeat and opts.captions.len > 0) {
                view.caption = if (view.caption) |c| blk: {
                    view.last_caption = c;
                    break :blk null;
                } else @min(view.last_caption, opts.captions.len - 1);
            },
            else => {},
        }
    };
    if (f.pointer) |pt| if (contains(rect, pt.x, pt.y)) {
        const moved = if (view.last_pointer) |l| l[0] != pt.x or l[1] != pt.y else true;
        if (moved) view.active_until_ms = f.time_ms + controls_ms;
        view.last_pointer = .{ pt.x, pt.y };
    } else {
        view.last_pointer = null;
    };

    // The picture: the poster until playback starts, then the frame due.
    const shown: *const @import("../media/load.zig").Image = if (view.started) blk: {
        // #982: under `run`, frames decode in a task on its Io; its waker asks a frame as each lands.
        if (f.io) |io| if (f.waker) |w| p.useIo(io, w);
        // #993: the frames follow what's heard while the sound plays; else the wall.
        syncSound(view, wall, true);
        const s = p.update(wall);
        // A seek landed, the end reached: the sound started or stopped with it in this frame.
        syncSound(view, wall, false);
        // A wait past a u32 of ms (a hostile time, a slow rate) asks at the limit; `update` works it out again then.
        if (s.next_wall_ns) |due| f.redrawIn(@intCast(std.math.clamp(@divFloor((due -| wall) +| (std.time.ns_per_ms - 1), std.time.ns_per_ms), 1, std.math.maxInt(u32))));
        break :blk s.image;
    } else &p.video.poster;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = Color.hex(0x000000) } });
    // Review of #1083: a track's turn (an MP4's matrix) fitted and drawn turned.
    const turn = p.video.tracks[p.video.video_track].rotation % 360;
    const sideways = turn == 90 or turn == 270;
    const sw: f32 = @floatFromInt(if (sideways) shown.height else shown.width);
    const sh: f32 = @floatFromInt(if (sideways) shown.width else shown.height);
    const pic = image.fitted(rect, sw, sh, opts.fit);
    try f.draw(.{ .push_clip = rect });
    if (shown.width > 0 and shown.height > 0) try f.draw(.{ .image = .{
        .bounds = pic,
        .pixel_width = shown.width,
        .pixel_height = shown.height,
        .pixels = shown.pixels,
        .transform = turnInto(pic, turn),
    } });
    try f.draw(.{ .pop_clip = {} });

    const now = p.clock.at(wall);
    const state_text: []const u8 = switch (p.status()) {
        .failed => "Can't play",
        .ended => "Ended",
        .ready => if (view.playing()) "Playing" else "Paused",
    };
    try f.beginNode(.{ .id = id, .role = .image, .label = opts.label, .value = try std.fmt.allocPrint(f.arena, "{s}, {f} of {f}", .{ state_text, preview.Length{ .ns = now }, preview.Length{ .ns = length } }), .bounds = rect });
    defer f.endNode();

    const s = f.scale;
    const t = f.theme;
    const ch = common.controlHeight(f);
    const pad = @round(t.spacing.sm * s);
    const bar_h = ch + 2 * pad;
    var bar: Rect = .{ .x = rect.x, .y = rect.y + rect.h - bar_h, .w = rect.w, .h = bar_h };
    // A pointer resting over the picture lets them go, as the HTML element's; over the bar it keeps them.
    const over_bar = if (f.pointer) |pt| within.hovered and contains(bar, pt.x, pt.y) else false;
    const show = !view.playing() or over_bar or f.input.?.holdsFocus(id) or i.focused or f.time_ms < view.active_until_ms;
    if (view.playing() and view.active_until_ms > f.time_ms) f.redrawIn(@intCast(view.active_until_ms - f.time_ms));
    const fits = show and rect.h >= bar_h and rect.w >= 4 * ch;
    if (view.caption) |c| {
        // Review of #1083: what shows of the picture (cover's spills past the rect), above the bar when it shows.
        const x0 = @max(pic.x, rect.x);
        const y0 = @max(pic.y, rect.y);
        const x1 = @min(pic.x + pic.w, rect.x + rect.w);
        const y1 = @min(pic.y + pic.h, if (fits) bar.y else rect.y + rect.h);
        const under: Rect = .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
        // Review of #1083: a cue showing or going is a change of its own, however far the next picture is.
        if (opts.captions[c].track.nextChange(now)) |t_ns| if (p.clock.wallAt(t_ns)) |due| {
            f.redrawIn(@intCast(std.math.clamp(@divFloor((due -| wall) +| (std.time.ns_per_ms - 1), std.time.ns_per_ms), 1, std.math.maxInt(u32))));
        };
        // Review of #1083: a scope of their own, so a line's key never meets a control's.
        try f.pushId(f.id(src, 5));
        defer f.popId();
        try captions.captions(f, src, under, opts.captions[c].track, now, .{ .key = opts.key });
    }
    if (fits) {
        const back = if (t.level == .aaa) t.colors.background else t.colors.background.fade(0.9);
        try f.draw(.{ .rect = .{ .bounds = bar, .color = back } });
        bar = .{ .x = bar.x + pad, .y = bar.y + pad, .w = bar.w - 2 * pad, .h = ch };
        var x = bar.x;
        var end = bar.x + bar.w;
        const play_icon = if (p.status() == .ended) lucide.rotate_ccw else if (view.playing()) lucide.pause else lucide.play;
        const play_text: []const u8 = if (p.status() == .ended) "Replay" else if (view.playing()) "Pause" else "Play";
        if (try button.iconButton(f, src, .{ .x = x, .y = bar.y, .w = ch, .h = ch }, play_icon, play_text, .{ .key = 1, .variant = .flat })) {
            toggle(view, wall);
            f.redraw = true; // review of #1083: this frame was drawn before it: one more shows it
        }
        x += ch + pad;
        end -= ch;
        const full_icon = if (f.window.state.fullscreen) lucide.minimize else lucide.maximize;
        const full_text: []const u8 = if (f.window.state.fullscreen) "Exit Fullscreen" else "Fullscreen";
        if (try button.iconButton(f, src, .{ .x = end, .y = bar.y, .w = ch, .h = ch }, full_icon, full_text, .{ .key = 2, .variant = .flat }))
            result.fullscreen = !f.window.state.fullscreen;
        end -= pad;
        if (view.sound) |*snd| {
            end -= ch;
            const mute_icon = if (snd.muted or snd.volume == 0) lucide.volume_x else lucide.volume_2;
            const mute_text: []const u8 = if (snd.muted) "Unmute" else "Mute";
            if (try button.iconButton(f, src, .{ .x = end, .y = bar.y, .w = ch, .h = ch }, mute_icon, mute_text, .{ .key = 6, .variant = .flat })) {
                snd.setVolume(snd.volume, !snd.muted);
                f.redraw = true;
            }
            end -= pad;
        }
        if (opts.captions.len > 0) {
            const cw = @round(ch * 1.5); // the icon and the menu's chevron
            end -= cw;
            const items = try f.arena.alloc(menu.Item, opts.captions.len + 1);
            items[0] = .{ .label = "Off", .checked = view.caption == null };
            for (opts.captions, items[1..], 0..) |c, *it, k| it.* = .{ .label = c.label, .checked = view.caption == k };
            if (try menu_button.menuButton(f, src, .{ .x = end, .y = bar.y, .w = cw, .h = ch }, "", items, .{ .key = 3, .icon = lucide.captions, .label = "Captions", .variant = .flat })) |pick| {
                if (view.caption) |c| view.last_caption = c;
                view.caption = if (pick.item == 0) null else pick.item - 1;
                f.redraw = true;
            }
            end -= pad;
        }
        const time = try std.fmt.allocPrint(f.arena, "{f} / {f}", .{ preview.Length{ .ns = now }, preview.Length{ .ns = length } });
        const time_w = @ceil(@import("../text/measure.zig").width(f.faces, time, t.text_sizes.body * s));
        if (x + time_w <= end) {
            try label.label(f, .{ .x = x, .y = bar.y, .w = time_w, .h = ch }, time, .{});
            x += time_w + pad;
        }
        if (end - x >= ch) {
            var at: f32 = @floatCast(@as(f64, @floatFromInt(now)) / std.time.ns_per_s);
            const total: f32 = @floatCast(@as(f64, @floatFromInt(length)) / std.time.ns_per_s);
            if (try slider.slider(f, src, .{ .x = x, .y = bar.y, .w = end - x, .h = ch }, "Seek", &at, 0, total, .{ .key = 4, .step = 5, .value_text = seekText })) {
                seekTo(view, @intFromFloat(@as(f64, at) * std.time.ns_per_s), wall);
                f.redraw = true;
            }
        }
    }
    if (result.fullscreen) |on| f.window_request = if (on) .fullscreen else .unfullscreen;
    if (i.focused) try common.focusRing(f, rect, 0);
    f.endWithin();
    return result;
}

/// The image's unit square onto `pic` turned `turn` degrees counter-clockwise; null unturned (or not a right angle).
fn turnInto(pic: Rect, turn: u16) ?path.Transform {
    return switch (turn) {
        90 => .{ .a = 0, .b = -pic.h, .c = pic.w, .d = 0, .e = pic.x, .f = pic.y + pic.h },
        180 => .{ .a = -pic.w, .b = 0, .c = 0, .d = -pic.h, .e = pic.x + pic.w, .f = pic.y + pic.h },
        270 => .{ .a = 0, .b = pic.h, .c = -pic.w, .d = 0, .e = pic.x + pic.w, .f = pic.y },
        else => null,
    };
}

/// #1094: the seek bar's value said as a time.
fn seekText(arena: std.mem.Allocator, seconds: f32) error{OutOfMemory}![]const u8 {
    const ns = @as(f64, seconds) * std.time.ns_per_s;
    return std.fmt.allocPrint(arena, "{f}", .{preview.Length{ .ns = if (std.math.isFinite(ns)) @intFromFloat(std.math.clamp(ns, 0, 4e18)) else 0 }});
}

fn contains(r: Rect, x: f32, y: f32) bool {
    return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
}

fn start(view: *VideoView, wall: i64) void {
    view.started = true;
    view.player.play(wall);
    playSound(view, wall);
}

fn toggle(view: *VideoView, wall: i64) void {
    if (!view.started) return start(view, wall);
    if (view.playing() and view.player.status() != .ended) {
        view.player.pause(wall);
        if (view.sound) |*s| s.pause();
    } else {
        view.player.play(wall);
        playSound(view, wall);
    }
}

fn seekTo(view: *VideoView, t_ns: i64, wall: i64) void {
    view.started = true;
    view.player.seek(t_ns, wall);
    if (view.sound) |*s| s.seek(soundSeconds(view, view.player.clock.at(wall)));
}

/// #993: the sound from where the picture is.
fn playSound(view: *VideoView, wall: i64) void {
    syncSound(view, wall, false);
}

/// Review of #1109: the sound plays while the picture plays inside the sound's span, with the output ready and no
/// seek decoding: started there from where the picture is (a sound starting later than the picture, a seek back
/// after its end, one attached mid-play, the output come back), paused otherwise. The frames follow what's heard
/// only while it plays; else they keep to the wall (no output, a seek landing, outside its span).
fn syncSound(view: *VideoView, wall: i64, steer: bool) void {
    const snd = &(view.sound orelse return);
    snd.follow();
    const p = &view.player;
    const at_s = soundSeconds(view, p.clock.at(wall));
    const want = view.started and p.clock.playing and p.status() == .ready and !p.seekPending() and
        snd.audio.status() == .ready and at_s >= 0;
    if (snd.playing) {
        if (!want) return snd.pause();
        if (steer) p.steer(view.sound_start_ns +| @as(i64, @intFromFloat(std.math.clamp(snd.position() * std.time.ns_per_s, 0, 9e18))), wall);
    } else if (want and at_s < snd.length_s - sound_edge_s) {
        snd.seek(at_s);
        _ = snd.play();
    }
}

/// How near its end a sound isn't started again (it would end at once, and again the next frame): the drift a
/// player takes without a seek.
const sound_edge_s = @as(f64, @floatFromInt(video.Clock.max_drift_ns)) / std.time.ns_per_s;

/// Where the clock's `t_ns` falls in the sound, in its seconds.
fn soundSeconds(view: *const VideoView, t_ns: i64) f64 {
    return @as(f64, @floatFromInt(t_ns -| view.sound_start_ns)) / std.time.ns_per_s;
}

fn seekBy(view: *VideoView, by: i64, wall: i64) void {
    seekTo(view, view.player.clock.at(wall) +| by, wall);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Theme = @import("../core/theme.zig").Theme;
const test_video = @import("../media/test_video.zig");
const ms = std.time.ns_per_ms;

/// Test-only: a 160 × 90 test video of `n` frames 40 ms apart, a keyframe every 10, each frame's red one up.
fn testBytes(gpa: std.mem.Allocator, n: usize) ![]u8 {
    const packets = try gpa.alloc(test_video.Packet, n);
    defer gpa.free(packets);
    const datas = try gpa.alloc([3]u8, n);
    defer gpa.free(datas);
    for (packets, datas, 0..) |*pk, *d, k| {
        const key = k % 10 == 0;
        d.* = if (key) .{ @intCast(k * 4 % 256), 90, 160 } else .{ 4, 0, 0 };
        pk.* = .{ .pts_ms = @intCast(k * 40), .keyframe = key, .data = d };
    }
    return test_video.encode(gpa, 160, 90, packets);
}

const Fixture = struct {
    bytes: []u8,
    v: video.Video,
    view: VideoView,
    t: t_ui.TestUi,
    /// The last frame's nodes (its arena's, until the next frame).
    nodes: []const @import("../core/semantics.zig").Node = &.{},
    request: ?@import("../platform/frame.zig").Request = null,
    /// Whether the last frame asked for another.
    redraw: bool = false,

    fn init(s: *Fixture, n: usize) !void {
        s.bytes = try testBytes(testing.allocator, n);
        errdefer testing.allocator.free(s.bytes);
        s.v = try .open(testing.allocator, s.bytes, .{});
        errdefer s.v.deinit();
        s.view = try .init(testing.allocator, &s.v, .{});
        errdefer s.view.deinit();
        try s.t.init();
    }

    fn deinit(s: *Fixture) void {
        s.t.deinit();
        s.view.deinit();
        s.v.deinit();
        testing.allocator.free(s.bytes);
    }

    /// A frame at `at_ms` of the frame clock: the player in 320 × 180, its node's value.
    fn frame(s: *Fixture, at_ms: i64, opts: Options) !Result {
        s.t.ui.clock_ms = at_ms;
        var f = try s.t.frame(320, 180, 1);
        const r = try videoPlayer(&f, @src(), whole, &s.view, opts);
        try f.end();
        s.nodes = f.semantics.nodes.items;
        s.request = f.window_request;
        s.redraw = f.redraw;
        return r;
    }

    fn value(s: *Fixture) []const u8 {
        for (s.nodes) |n| if (n.role == .image and std.mem.eql(u8, n.label, "Video")) return n.value;
        return "";
    }

    fn red(s: *Fixture) u8 {
        return @truncate(s.view.player.shown.pixels[0] >> 16);
    }
};

const whole: Rect = .{ .x = 0, .y = 0, .w = 320, .h = 180 };

test "#994: the poster until a click plays; the frames then follow the clock; a click pauses" {
    var s: Fixture = undefined;
    try s.init(30);
    defer s.deinit();
    _ = try s.frame(0, .{});
    try testing.expect(!s.view.started);
    try testing.expectEqualStrings("Paused, 0:00 of 0:01", s.value());
    t_ui.click(&s.t.ui, 160, 40);
    _ = try s.frame(10, .{});
    try testing.expect(s.view.playing());
    _ = try s.frame(10 + 200, .{}); // five frames on
    try testing.expectEqual(@as(u8, 20), s.red());
    try testing.expectEqualStrings("Playing, 0:00 of 0:01", s.value());
    t_ui.click(&s.t.ui, 160, 40);
    _ = try s.frame(300, .{});
    try testing.expect(!s.view.playing());
    _ = try s.frame(900, .{});
    try testing.expectEqual(@as(i64, 290 * ms), s.view.player.clock.at(900 * ms));
}

test "#994: keys: Space and K play and pause, L and J 10 s, Right and Left 5 s, Home and End; Ctrl held none" {
    var s: Fixture = undefined;
    try s.init(30 * 25 * 2); // 60 s
    defer s.deinit();
    _ = try s.frame(0, .{});
    t_ui.click(&s.t.ui, 160, 40); // focus and play
    _ = try s.frame(0, .{});
    t_ui.key(&s.t.ui, .k);
    _ = try s.frame(0, .{});
    try testing.expect(!s.view.playing());
    const at = struct {
        fn at(x: *Fixture) i64 {
            return x.view.player.clock.at(0);
        }
    }.at;
    t_ui.key(&s.t.ui, .l);
    _ = try s.frame(0, .{});
    try testing.expectEqual(@as(i64, 10_000 * ms), at(&s));
    t_ui.key(&s.t.ui, .right);
    _ = try s.frame(0, .{});
    try testing.expectEqual(@as(i64, 15_000 * ms), at(&s));
    t_ui.key(&s.t.ui, .left);
    _ = try s.frame(0, .{});
    t_ui.key(&s.t.ui, .j);
    _ = try s.frame(0, .{});
    try testing.expectEqual(@as(i64, 0), at(&s));
    t_ui.key(&s.t.ui, .end);
    _ = try s.frame(0, .{});
    try testing.expectEqual(s.v.duration_ns, at(&s));
    t_ui.key(&s.t.ui, .home);
    _ = try s.frame(0, .{});
    try testing.expectEqual(@as(i64, 0), at(&s));
    t_ui.keyWith(&s.t.ui, .l, .{ .ctrl = true });
    _ = try s.frame(0, .{});
    try testing.expectEqual(@as(i64, 0), at(&s));
    t_ui.key(&s.t.ui, .space);
    _ = try s.frame(0, .{});
    try testing.expect(s.view.playing());
}

test "#994: F asks the window for fullscreen and back; C turns captions on and off" {
    var s: Fixture = undefined;
    try s.init(30);
    defer s.deinit();
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\nHello\n", .{});
    defer tr.deinit();
    const opts: Options = .{ .captions = &.{ .{ .label = "English", .track = &tr }, .{ .label = "Deutsch", .track = &tr } } };
    _ = try s.frame(0, opts);
    t_ui.click(&s.t.ui, 160, 40);
    _ = try s.frame(0, opts);
    t_ui.key(&s.t.ui, .f);
    try testing.expectEqual(@as(?bool, true), (try s.frame(0, opts)).fullscreen);
    try testing.expect(s.request.? == .fullscreen);
    try testing.expectEqual(@as(?usize, null), s.view.caption);
    t_ui.key(&s.t.ui, .c);
    _ = try s.frame(0, opts);
    try testing.expectEqual(@as(?usize, 0), s.view.caption);
    var said = false;
    for (s.nodes) |n| said = said or (n.role == .status and std.mem.eql(u8, n.label, "Hello"));
    try testing.expect(said);
    s.view.caption = 1; // the menu's pick
    t_ui.key(&s.t.ui, .c);
    _ = try s.frame(0, opts);
    try testing.expectEqual(@as(?usize, null), s.view.caption);
    t_ui.key(&s.t.ui, .c);
    _ = try s.frame(0, opts);
    try testing.expectEqual(@as(?usize, 1), s.view.caption); // the one turned off
}

test "#994: autoplay plays at once, but not under reduced motion" {
    var s: Fixture = undefined;
    try s.init(30);
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    _ = try s.frame(0, .{ .autoplay = true });
    try testing.expect(!s.view.started);
    s.t.ui.reduced_motion = false;
    _ = try s.frame(0, .{ .autoplay = true });
    try testing.expect(s.view.playing());
}

test "#994: the controls show while paused, go once a playing video is left alone, and come back on a move" {
    var s: Fixture = undefined;
    try s.init(30 * 25 * 10);
    defer s.deinit();
    const has = struct {
        fn has(x: *Fixture, name: []const u8) bool {
            for (x.nodes) |n| if (std.mem.eql(u8, n.label, name)) return true;
            return false;
        }
    }.has;
    _ = try s.frame(0, .{});
    try testing.expect(has(&s, "Play") and has(&s, "Seek") and has(&s, "Fullscreen"));
    try testing.expect(!has(&s, "Captions")); // no tracks
    for (s.nodes) |n| if (std.mem.eql(u8, n.label, "Seek")) try testing.expectEqualStrings("0:00", n.value); // #1094
    s.view.started = true;
    s.view.player.play(0);
    s.t.ui.addEvent(.{ .pointer_leave = {} });
    _ = try s.frame(0, .{});
    _ = try s.frame(controls_ms + 10, .{});
    try testing.expect(!has(&s, "Pause"));
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 60 } });
    _ = try s.frame(controls_ms + 20, .{});
    try testing.expect(has(&s, "Pause"));
    // Resting there, they go again; over the bar they stay.
    _ = try s.frame(2 * controls_ms + 40, .{});
    try testing.expect(!has(&s, "Pause"));
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 170 } });
    _ = try s.frame(2 * controls_ms + 50, .{});
    _ = try s.frame(4 * controls_ms, .{});
    try testing.expect(has(&s, "Pause"));
}

test "#994: a frame due ages away (a hostile packet time, a slow rate) asks a frame no later than the wait fits" {
    const bytes = try test_video.encode(testing.allocator, 4, 3, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 1, 2, 3 } },
        .{ .pts_ms = std.math.maxInt(u32), .keyframe = true, .data = &.{ 4, 5, 6 } },
    });
    defer testing.allocator.free(bytes);
    var v = try video.Video.open(testing.allocator, bytes, .{});
    defer v.deinit();
    var view = try VideoView.init(testing.allocator, &v, .{});
    defer view.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    start(&view, 0);
    view.player.setRate(video.Clock.min_rate, 0);
    var f = try t.frame(320, 180, 1);
    _ = try videoPlayer(&f, @src(), whole, &view, .{});
    try testing.expect(f.redraw_in != null);
    try f.end();
}

/// Test-only: the frame's video picture (the image command of the video's size).
fn pictureOf(f: *Ui.Frame, w: usize, h: usize) ?@FieldType(DrawList.Command, "image") {
    for (f.list.commands.items) |cmd| if (cmd == .image and cmd.image.pixel_width == w and cmd.image.pixel_height == h) return cmd.image;
    return null;
}

test "review of #1083: a track turned a quarter is fitted turned and drawn through its turn" {
    var s: Fixture = undefined;
    try s.init(3);
    defer s.deinit();
    s.v.tracks[s.v.video_track].rotation = 90;
    var f = try s.t.frame(320, 180, 1);
    _ = try videoPlayer(&f, @src(), whole, &s.view, .{});
    const pic = pictureOf(&f, 160, 90) orelse return error.TestUnexpectedResult;
    try f.end();
    // 90 × 160 shown: fitted 101.25 × 180, its top left the picture's bottom left (counter-clockwise).
    try testing.expectApproxEqAbs(@as(f32, 180), pic.bounds.h, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 101.25), pic.bounds.w, 0.01);
    const tr = pic.transform orelse return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(pic.bounds.x, tr.e, 0.01);
    try testing.expectApproxEqAbs(pic.bounds.y + pic.bounds.h, tr.f, 0.01);
    // Not turned: no transform.
    s.v.tracks[s.v.video_track].rotation = 0;
    var g = try s.t.frame(320, 180, 1);
    _ = try videoPlayer(&g, @src(), whole, &s.view, .{});
    try testing.expectEqual(null, (pictureOf(&g, 160, 90) orelse return error.TestUnexpectedResult).transform);
    try g.end();
}

test "review of #1083: a cue showing or going asks a frame for it when the next picture is later" {
    const bytes = try test_video.encode(testing.allocator, 4, 3, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 1, 2, 3 } },
        .{ .pts_ms = 10_000, .keyframe = true, .data = &.{ 4, 5, 6 } },
    });
    defer testing.allocator.free(bytes);
    var v = try video.Video.open(testing.allocator, bytes, .{});
    defer v.deinit();
    var view = try VideoView.init(testing.allocator, &v, .{});
    defer view.deinit();
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:01.000 --> 00:02.000\nHi\n", .{});
    defer tr.deinit();
    view.caption = 0;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    start(&view, 0);
    view.active_until_ms = 0; // the controls' own wait out of the way
    var f = try t.frame(320, 180, 1);
    _ = try videoPlayer(&f, @src(), whole, &view, .{ .captions = &.{.{ .label = "English", .track = &tr }} });
    try testing.expect(f.redraw_in.? <= 1000);
    try f.end();
}

test "review of #1083: cover's picture past the rect: captions within what shows" {
    var s: Fixture = undefined;
    try s.init(3);
    defer s.deinit();
    s.v.tracks[s.v.video_track].rotation = 90; // 90 × 160 covering 320 × 180: 568.9 tall
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\nBottom\n", .{});
    defer tr.deinit();
    s.view.caption = 0;
    start(&s.view, 0); // playing, the controls hidden: nothing cuts the picture's bottom off
    s.view.active_until_ms = 0;
    _ = try s.frame(0, .{ .fit = .cover, .captions = &.{.{ .label = "English", .track = &tr }} });
    var seen = false;
    for (s.nodes) |n| if (n.role == .status and std.mem.eql(u8, n.label, "Bottom")) {
        seen = true;
        try testing.expect(n.bounds.y >= 0 and n.bounds.y + n.bounds.h <= 180);
    };
    try testing.expect(seen);
}

test "review of #1083: two players built at one place, keys 0 and 1: no id of one is the other's" {
    var s: Fixture = undefined;
    try s.init(3);
    defer s.deinit();
    var other = try VideoView.init(testing.allocator, &s.v, .{});
    defer other.deinit();
    var f = try s.t.frame(640, 180, 1);
    for ([_]*VideoView{ &s.view, &other }, 0..) |v, k| {
        _ = try videoPlayer(&f, @src(), .{ .x = @floatFromInt(k * 320), .y = 0, .w = 320, .h = 180 }, v, .{ .key = k });
    }
    const nodes = f.semantics.nodes.items;
    for (nodes, 0..) |a, i| {
        if (a.id == .none) continue;
        for (nodes[i + 1 ..]) |b| try testing.expect(a.id != b.id);
    }
    try f.end();
}

test "review of #1083: a click on Play under reduced motion asks the frame that shows it playing" {
    var s: Fixture = undefined;
    try s.init(30);
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    _ = try s.frame(0, .{});
    const play = for (s.nodes) |n| {
        if (n.role == .button and std.mem.eql(u8, n.label, "Play")) break n.bounds;
    } else return error.TestUnexpectedResult;
    t_ui.click(&s.t.ui, play.x + play.w / 2, play.y + play.h / 2);
    _ = try s.frame(10, .{});
    try testing.expect(s.view.playing());
    try testing.expect(s.redraw);
}

test "review of #1083: a cue of many lines beside the captions menu: their widgets' state apart" {
    var s: Fixture = undefined;
    try s.init(30);
    defer s.deinit();
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\none\ntwo\nthree\nfour\nfive\n", .{});
    defer tr.deinit();
    s.view.caption = 0;
    const opts: Options = .{ .captions = &.{.{ .label = "English", .track = &tr }} };
    _ = try s.frame(0, opts);
    _ = try s.frame(10, opts);
}

test "#994: a caption track gone from the list turns captions off" {
    var s: Fixture = undefined;
    try s.init(30);
    defer s.deinit();
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\nHello\n", .{});
    defer tr.deinit();
    s.view.caption = 1;
    _ = try s.frame(0, .{ .captions = &.{.{ .label = "English", .track = &tr }} });
    try testing.expectEqual(@as(?usize, null), s.view.caption);
}

test "#994: the seek bar and the play button take the pointer over the picture" {
    var s: Fixture = undefined;
    try s.init(30 * 25 * 10);
    defer s.deinit();
    _ = try s.frame(0, .{});
    var play: ?Rect = null;
    for (s.nodes) |n| if (std.mem.eql(u8, n.label, "Play")) {
        play = n.bounds;
    };
    t_ui.click(&s.t.ui, play.?.x + play.?.w / 2, play.?.y + play.?.h / 2);
    _ = try s.frame(0, .{});
    try testing.expect(s.view.playing());
    var seek: ?Rect = null;
    for (s.nodes) |n| if (std.mem.eql(u8, n.label, "Seek")) {
        seek = n.bounds;
    };
    t_ui.click(&s.t.ui, seek.?.x + seek.?.w - 1, seek.?.y + seek.?.h / 2);
    _ = try s.frame(0, .{});
    try testing.expect(s.view.player.clock.at(0) > 9 * std.time.ns_per_s);
}

test "#994: every prefix of a video and byte flips: what opens plays without failing" {
    const bytes = try testBytes(testing.allocator, 12);
    defer testing.allocator.free(bytes);
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const copy = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(copy);
    for (0..bytes.len * 2) |k| {
        const b = if (k < bytes.len) bytes[0..k] else blk: {
            @memcpy(copy, bytes);
            copy[k - bytes.len] ^= 0x5A;
            break :blk copy;
        };
        var v = video.Video.open(testing.allocator, b, .{}) catch continue;
        defer v.deinit();
        var view = try VideoView.init(testing.allocator, &v, .{});
        defer view.deinit();
        for ([_]i64{ 0, 100, 400, 2000 }) |at| {
            t.ui.clock_ms = at;
            var f = try t.frame(320, 180, 1);
            if (at == 0) start(&view, 0);
            _ = try videoPlayer(&f, @src(), whole, &view, .{});
            try f.end();
        }
    }
}

test "#994: goldens dark, light and high contrast, paused with captions; audited" {
    const golden = @import("../render/golden.zig");
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\nThe fox <i>jumps</i>\n", .{});
    defer tr.deinit();
    inline for (.{ .{ "dark", Theme.dark }, .{ "light", Theme.light }, .{ "high_contrast", Theme.dark.highContrast() } }) |v| {
        var s: Fixture = undefined;
        try s.init(30);
        defer s.deinit();
        s.t.ui.theme = v[1];
        const opts: Options = .{ .captions = &.{.{ .label = "English", .track = &tr }} };
        s.view.caption = 0;
        _ = try s.frame(0, opts);
        s.t.ui.clock_ms = 0;
        var f = try s.t.frame(320, 180, 1);
        _ = try videoPlayer(&f, @src(), whole, &s.view, opts);
        const b = try s.t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, "video_player_" ++ v[0]);
        var found = try @import("../core/audit.zig").audit(testing.allocator, .fromFrame(&f, b));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}

test "#994: out of memory building the player leaves nothing behind" {
    const bytes = try testBytes(testing.allocator, 30);
    defer testing.allocator.free(bytes);
    var v = try video.Video.open(testing.allocator, bytes, .{});
    defer v.deinit();
    var tr = try subtitles.parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:05.000\nHi\n", .{});
    defer tr.deinit();
    const Run = struct {
        fn run(gpa: std.mem.Allocator, vid: *const video.Video, track: *const subtitles.Track) !void {
            var view = try VideoView.init(gpa, vid, .{});
            defer view.deinit();
            view.caption = 0;
            var ui = Ui.init(gpa);
            defer ui.deinit();
            for (0..2) |k| {
                ui.clock_ms = @intCast(k * 100);
                var f = try ui.begin(320, 180, 1);
                if (k == 0) start(&view, 0);
                _ = try videoPlayer(&f, @src(), whole, &view, .{ .captions = &.{.{ .label = "English", .track = track }} });
                try f.end();
            }
        }
    };
    try testing.checkAllAllocationFailures(t_ui.no_growth, Run.run, .{ &v, &tr });
}

test "#993: a video's sound plays with it: the frames follow what's heard; pause, seek and the end together" {
    var a: audio.Audio = .init(testing.allocator, .{ .backend = .manual });
    a.start();
    defer a.deinit();
    var v = try video.Video.open(testing.allocator, @embedFile("../media/testdata/mkv/vp8_opus.webm"), .{});
    defer v.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var view = try VideoView.init(testing.allocator, &v, .{});
    defer view.deinit();
    try testing.expect(try view.withSound(testing.allocator, &a));
    const Frame = struct {
        fn at(tu: *t_ui.TestUi, vw: *VideoView, ms_at: i64) !void {
            tu.ui.clock_ms = ms_at;
            var f = try tu.frame(320, 180, 1);
            _ = try videoPlayer(&f, @src(), whole, vw, .{});
            try f.end();
        }
    };
    try Frame.at(&t, &view, 0);
    start(&view, 0);
    try testing.expect(view.sound.?.playing);
    // The sound heard 600 ms on while the wall stands still: the frames follow it.
    var out: [audio.rate * 6 / 10 * audio.channels]f32 = undefined;
    a.render(&out);
    try Frame.at(&t, &view, 0);
    try testing.expectApproxEqAbs(@as(f64, 0.6), @as(f64, @floatFromInt(view.player.clock.at(0) - view.sound_start_ns)) / std.time.ns_per_s, 0.001);
    toggle(&view, 0);
    try testing.expect(!view.sound.?.playing);
    seekTo(&view, 200 * ms, 0);
    try testing.expectApproxEqAbs(@as(f64, 0.2) - @as(f64, @floatFromInt(view.sound_start_ns)) / std.time.ns_per_s, view.sound.?.position(), 0.001);
    toggle(&view, 0);
    // Review of #1109: the sound waits for the seek to land, then goes from there.
    try Frame.at(&t, &view, 0);
    try testing.expect(view.sound.?.playing);
    // M mutes the sound; Up gives it back.
    t_ui.click(&t.ui, 160, 40);
    try Frame.at(&t, &view, 0);
    t_ui.key(&t.ui, .m);
    try Frame.at(&t, &view, 0);
    try testing.expect(view.sound.?.muted);
    t_ui.key(&t.ui, .up);
    try Frame.at(&t, &view, 0);
    try testing.expect(!view.sound.?.muted);
    view.setRate(2, 0);
    try testing.expectEqual(@as(f64, 2), view.player.clock.rate);
    try testing.expectEqual(@as(f32, 2), view.sound.?.speed);
    // The end: the sound stops with the picture.
    seekTo(&view, v.duration_ns, 0);
    toggle(&view, 0);
    _ = view.player.update(std.math.maxInt(i32));
    try Frame.at(&t, &view, std.math.maxInt(i32));
    try testing.expect(!view.sound.?.playing);
}

test "#993: out of memory attaching a video's sound leaves nothing behind" {
    var v = try video.Video.open(testing.allocator, @embedFile("../media/testdata/mkv/vp8_opus.webm"), .{});
    defer v.deinit();
    const Run = struct {
        fn run(gpa: std.mem.Allocator, vid: *const video.Video) !void {
            var a: audio.Audio = .init(gpa, .{ .backend = .manual });
            a.start();
            defer a.deinit();
            var view = try VideoView.init(gpa, vid, .{});
            defer view.deinit();
            _ = try view.withSound(gpa, &a);
            start(&view, 0);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{&v});
}

const SyncFrame = struct {
    fn at(tu: *t_ui.TestUi, vw: *VideoView, ms_at: i64) !void {
        tu.ui.clock_ms = ms_at;
        var f = try tu.frame(320, 180, 1);
        _ = try videoPlayer(&f, @src(), whole, vw, .{});
        try f.end();
    }
};

test "review of #1109: a sound starting after the picture waits for its time; the frames keep to the wall till then" {
    var a: audio.Audio = .init(testing.allocator, .{ .backend = .manual });
    a.start();
    defer a.deinit();
    var v = try video.Video.open(testing.allocator, @embedFile("../media/testdata/mkv/late_sound.webm"), .{});
    defer v.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var view = try VideoView.init(testing.allocator, &v, .{});
    defer view.deinit();
    try testing.expect(try view.withSound(testing.allocator, &a));
    try SyncFrame.at(&t, &view, 0);
    start(&view, 0);
    try SyncFrame.at(&t, &view, 0);
    try testing.expect(!view.sound.?.playing);
    try SyncFrame.at(&t, &view, 300);
    try testing.expect(!view.sound.?.playing);
    try testing.expectEqual(@as(i64, 300 * ms), view.player.clock.at(300 * ms));
    try SyncFrame.at(&t, &view, 600);
    try testing.expect(view.sound.?.playing);
    try testing.expectApproxEqAbs(@as(f64, 0.6) - @as(f64, @floatFromInt(view.sound_start_ns)) / std.time.ns_per_s, view.sound.?.position(), 0.001);
}

test "review of #1109: no sound output: the frames keep to the wall; output ready: the sound joins where the picture is" {
    var a: audio.Audio = .init(testing.allocator, .{ .backend = .manual });
    defer a.deinit();
    var v = try video.Video.open(testing.allocator, @embedFile("../media/testdata/mkv/vp8_opus.webm"), .{});
    defer v.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var view = try VideoView.init(testing.allocator, &v, .{});
    defer view.deinit();
    try testing.expect(try view.withSound(testing.allocator, &a));
    try SyncFrame.at(&t, &view, 0);
    start(&view, 0);
    try SyncFrame.at(&t, &view, 400);
    try testing.expect(!view.sound.?.playing);
    try testing.expectEqual(@as(i64, 400 * ms), view.player.clock.at(400 * ms));
    a.start();
    try SyncFrame.at(&t, &view, 500);
    try testing.expect(view.sound.?.playing);
    try testing.expectApproxEqAbs(@as(f64, 0.5) - @as(f64, @floatFromInt(view.sound_start_ns)) / std.time.ns_per_s, view.sound.?.position(), 0.001);
}

test "review of #1109: a sound over, the picture going on, a seek back plays it again from there" {
    var a: audio.Audio = .init(testing.allocator, .{ .backend = .manual });
    a.start();
    defer a.deinit();
    var v = try video.Video.open(testing.allocator, @embedFile("../media/testdata/mkv/vp8_opus.webm"), .{});
    defer v.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var view = try VideoView.init(testing.allocator, &v, .{});
    defer view.deinit();
    try testing.expect(try view.withSound(testing.allocator, &a));
    try SyncFrame.at(&t, &view, 0);
    start(&view, 0);
    try SyncFrame.at(&t, &view, 0);
    // The whole sound heard: it's over.
    var out: [audio.rate * 2 * audio.channels]f32 = undefined;
    a.render(&out);
    view.sound.?.follow();
    try testing.expect(view.sound.?.ended);
    seekTo(&view, 200 * ms, 0);
    try SyncFrame.at(&t, &view, 0);
    try testing.expect(view.sound.?.playing);
    try testing.expectApproxEqAbs(@as(f64, 0.2) - @as(f64, @floatFromInt(view.sound_start_ns)) / std.time.ns_per_s, view.sound.?.position(), 0.001);
}
