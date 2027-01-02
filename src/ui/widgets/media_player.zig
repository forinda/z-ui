// SPDX-License-Identifier: MIT

//! `mediaPlayer` (#1131, #1132): plays whatever an asset turned out to
//! be, from a local file or an `http`/`https` URL alike
//! (`Frame.assetAt`): a video in `videoPlayer` (with its sound when
//! there's an output), a sound in `audioPlayer`. Loading shows a busy
//! spinner, a failure (or media that isn't video or sound) says why in
//! words. The app keeps a `MediaPlayer`; its view is made for the media
//! shown and made again when that media changes (`Media.id`: a reload,
//! another source).
//!
//! A video's view plays a copy of its own (`Video.open` of the asset's
//! bytes): its decode task runs between frames, when Assets may let a
//! reloaded or evicted asset's media go. A sound's samples are copied
//! into the `Audio` as it loads them.
// ponytail: a whole file is downloaded and decoded before it plays, and a
// video's bytes held twice (the asset's and the player's);
// large files and live streams play as they arrive with #1102's HTTP
// source (E59).

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Assets = @import("../core/Assets.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const audio = @import("../audio/audio.zig");
const video = @import("../media/video.zig");
const video_player = @import("video_player.zig");
const audio_player = @import("audio_player.zig");
const progress = @import("progress.zig");
const label = @import("label.zig");
const Id = @import("../core/id.zig").Id;

/// What the app keeps for a player: the view made for the media shown.
pub const MediaPlayer = struct {
    gpa: std.mem.Allocator,
    /// The sound output (`zui.Audio`); null: video plays silent, a sound
    /// can't play.
    output: ?*audio.Audio,
    view: View = .none,
    /// The video the view plays: its own copy, freed after the view.
    video: ?*video.Video = null,
    /// The media the view was made for (`Media.id`).
    media_id: ?u64 = null,
    /// The frame (`Frame.serial`) that last showed it: one player, one
    /// place a frame (a second would free what the first drew).
    shown_in: u64 = 0,

    pub const View = union(enum) {
        none,
        video: video_player.VideoView,
        sound: audio_player.AudioView,
    };

    pub fn init(gpa: std.mem.Allocator, output: ?*audio.Audio) MediaPlayer {
        return .{ .gpa = gpa, .output = output };
    }

    /// Lets the view go.
    pub fn deinit(p: *MediaPlayer) void {
        p.release();
    }

    fn release(p: *MediaPlayer) void {
        switch (p.view) {
            .none => {},
            .video => |*v| v.deinit(),
            .sound => |*s| s.deinit(),
        }
        p.view = .none;
        if (p.video) |v| {
            v.deinit();
            p.gpa.destroy(v);
        }
        p.video = null;
        p.media_id = null;
    }

    /// Its own copy of `v`, for the view to play.
    fn own(p: *MediaPlayer, v: *const video.Video) !*video.Video {
        const copy = try p.gpa.create(video.Video);
        errdefer p.gpa.destroy(copy);
        copy.* = try video.Video.open(p.gpa, v.bytes, .{});
        p.video = copy;
        return copy;
    }
};

pub const Options = struct {
    /// Tells apart players built by the same call.
    key: u64 = 0,
    /// What it is, for screen readers (the player's own when empty).
    label: []const u8 = "",
    autoplay: bool = false,
    video: video_player.Options = .{},
};

/// What it's showing.
pub const Shown = enum { loading, video, sound, nothing };

pub const Result = struct {
    shown: Shown,
    /// A video's fullscreen asked or left.
    fullscreen: ?bool = null,
};

/// `what` (`Frame.asset`, `Frame.assetAt`) played in `rect`.
pub fn mediaPlayer(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, what: Assets.Asset, p: *MediaPlayer, opts: Options) !Result {
    const id = f.id(src, opts.key);
    if (p.shown_in == f.serial and f.serial != 0) return error.MediaPlayerShared;
    p.shown_in = f.serial;
    switch (what) {
        .loading => {
            p.release();
            _ = try f.interact(id, rect, .{ .focus = true });
            try f.describe(.{ .id = id, .role = .group, .label = if (opts.label.len > 0) opts.label else "Loading", .bounds = rect, .busy = true });
            const d = @min(@round(24 * f.scale), @min(rect.w, rect.h));
            try progress.spinner(f, .{ .x = @round(rect.x + (rect.w - d) / 2), .y = @round(rect.y + (rect.h - d) / 2), .w = d, .h = d }, .{ .label = "Loading" });
            return .{ .shown = .loading };
        },
        .failed => |fl| {
            p.release();
            try empty(f, id, rect, opts, try std.fmt.allocPrint(f.arena, "Can't play: {f}", .{fl}));
            return .{ .shown = .nothing };
        },
        .ready => |m| {
            if (p.media_id == null or m.id != p.media_id.?) {
                p.release();
                switch (m.value) {
                    .video => |*v| {
                        const mine = p.own(v) catch |err| {
                            try empty(f, id, rect, opts, try std.fmt.allocPrint(f.arena, "Can't play: {t}", .{err}));
                            return .{ .shown = .nothing };
                        };
                        p.view = .{ .video = try video_player.VideoView.init(p.gpa, mine, .{}) };
                        if (p.output) |out| _ = p.view.video.withSound(p.gpa, out) catch false;
                    },
                    .sound => |pcm| if (p.output) |out| {
                        p.view = .{ .sound = audio_player.AudioView.init(out, pcm) catch |err| {
                            try empty(f, id, rect, opts, try std.fmt.allocPrint(f.arena, "Can't play: {t}", .{err}));
                            return .{ .shown = .nothing };
                        } };
                    },
                    else => {},
                }
                p.media_id = m.id;
            }
            switch (p.view) {
                .video => |*v| {
                    var o = opts.video;
                    o.key = opts.key;
                    o.autoplay = opts.autoplay or o.autoplay;
                    if (opts.label.len > 0) o.label = opts.label;
                    const r = try video_player.videoPlayer(f, src, rect, v, o);
                    return .{ .shown = .video, .fullscreen = r.fullscreen };
                },
                .sound => |*s| {
                    try audio_player.audioPlayer(f, src, rect, s, .{ .key = opts.key, .label = if (opts.label.len > 0) opts.label else "Audio", .autoplay = opts.autoplay });
                    return .{ .shown = .sound };
                },
                .none => {
                    const why = if (m.value == .sound) "Can't play: no sound output." else "Not a video or a sound.";
                    try empty(f, id, rect, opts, why);
                    return .{ .shown = .nothing };
                },
            }
        },
    }
}

/// The empty state: why, in words, centred (a label node), in a group
/// named by the player's label.
fn empty(f: *Ui.Frame, id: Id, rect: Rect, opts: Options, why: []const u8) !void {
    _ = try f.interact(id, rect, .{ .focus = true });
    try f.beginNode(.{ .id = id, .role = .group, .label = if (opts.label.len > 0) opts.label else "Media", .bounds = rect });
    defer f.endNode();
    try label.label(f, rect, why, .{ .@"align" = .center, .role = .caption, .wrap = true });
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const media_load = @import("../media/load.zig");
const test_video = @import("../media/test_video.zig");

const Scene = struct {
    t: t_ui.TestUi = undefined,
    mp: MediaPlayer = undefined,
    f: Ui.Frame = undefined,
    last: Result = .{ .shown = .nothing },

    fn init(s: *Scene, output: ?*audio.Audio) !void {
        s.* = .{};
        try s.t.init();
        s.mp = .init(testing.allocator, output);
    }

    fn deinit(s: *Scene) void {
        s.mp.deinit();
        s.t.deinit();
    }

    fn frame(s: *Scene, what: Assets.Asset) !void {
        s.f = try s.t.frame(320, 240, 1);
        s.last = try mediaPlayer(&s.f, @src(), .{ .x = 0, .y = 0, .w = 320, .h = 240 }, what, &s.mp, .{ .label = "Clip" });
        try s.f.end();
    }

    fn says(s: *Scene, words: []const u8) bool {
        for (s.f.semantics.nodes.items) |n| if (std.mem.indexOf(u8, n.label, words) != null) return true;
        return false;
    }
};

test "#1131: a video asset plays in the video player; loading is busy; a failure says why" {
    const bytes = try test_video.encode(testing.allocator, 4, 3, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 10, 20, 30 } },
        .{ .pts_ms = 40, .keyframe = false, .data = &.{ 1, 1, 1 } },
    });
    defer testing.allocator.free(bytes);
    var m = try media_load.load(testing.allocator, bytes, .{});
    defer m.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init(null);
    defer s.deinit();
    try s.frame(.loading);
    try testing.expectEqual(.loading, s.last.shown);
    try s.frame(.{ .ready = &m });
    try testing.expectEqual(.video, s.last.shown);
    try testing.expect(s.mp.view == .video);
    // The same media again: the same view.
    try s.frame(.{ .ready = &m });
    try testing.expectEqual(@as(?u64, m.id), s.mp.media_id);
    try s.frame(.{ .failed = .{ .err = error.HttpStatus, .status = 404 } });
    try testing.expectEqual(.nothing, s.last.shown);
    try testing.expect(s.mp.view == .none);
    try testing.expect(s.says("the server answered 404"));
}

test "#1132: a sound plays in the audio player; without an output it says so" {
    var samples = [_]f32{ 0, 0.5, -0.5, 0 };
    const m: media_load.Media = .{ .kind = .wav, .value = .{ .sound = .{ .rate = 8000, .channels = 1, .samples = &samples } } };
    var s: Scene = undefined;
    try s.init(null);
    defer s.deinit();
    try s.frame(.{ .ready = &m });
    try testing.expectEqual(.nothing, s.last.shown);
    try testing.expect(s.says("no sound output"));

    var a = audio.Audio.init(testing.allocator, .{ .backend = .manual });
    defer a.deinit();
    var s2: Scene = undefined;
    try s2.init(&a);
    defer s2.deinit();
    try s2.frame(.{ .ready = &m });
    try testing.expectEqual(.sound, s2.last.shown);
}
