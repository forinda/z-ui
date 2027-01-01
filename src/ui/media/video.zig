// SPDX-License-Identifier: MIT

//! #982: video, `zui.media.Video`: a video file's tracks from its container, the first frame decoded as a poster,
//! and playback (`Player`): a clock (`play`, `pause`, `seek`, `rate`), frames decoded ahead into a bounded queue,
//! the frame due at a time shown and late ones dropped.
//!
//! Containers and codecs come as their own stories, each a variant of `Container` and `Decoder` here: Matroska and
//! WebM (#984, `mkv.zig`), MP4 and QuickTime (#983, `mp4.zig`), VP8 (#985, `vp8.zig`), VP9 (#986, `vp9/`), AV1
//! (#987, `av1/`), H.264 (#988, `h264/`), HEVC (#989, `hevc/`); in test builds zui's test video (`test_video.zig`) too. A codec's frames
//! that aren't shown (VP8's altref) are decoded and kept from the screen; one whose frames come out of order
//! (H.264's B-frames) gives each with its own time, later than its packet.
//!
//! A seek lands on the keyframe at or before the time asked and decodes forward to it, so the picture is the one at
//! that time whatever came before. Frames are premultiplied ARGB at the video's size.
//!
//! ponytail: frames decoded on the caller's thread by `Player.update`, a queue's worth at a time; off the frame
//! thread on `run`'s `Io` later. One video track, the first.

const std = @import("std");
const builtin = @import("builtin");
const png = @import("png.zig");
const test_video = @import("test_video.zig");
const test_mp4 = @import("test_mp4.zig");
const mkv = @import("mkv.zig");
const mp4 = @import("mp4.zig");
const subtitles_ = @import("subtitles.zig");
const vp8 = @import("vp8.zig");
const vp9 = @import("vp9/vp9.zig");
const av1 = @import("av1/av1.zig");
const h264 = @import("h264/h264.zig");
const hevc = @import("hevc/hevc.zig");
const load = @import("load.zig");
const wav = @import("wav.zig");

const Image = png.Image;
const Waker = @import("../core/wake.zig");

/// What a track carries.
pub const TrackKind = enum { video, audio, subtitle };

/// What a track's packets are, as decoders know them.
pub const Codec = enum {
    /// zui's test codec (`test_video.zig`).
    test_intra,
    vp8,
    vp9,
    av1,
    h264,
    hevc,
    opus,
    vorbis,
    aac,
    /// Plain UTF-8 subtitles (SubRip's text, Matroska's S_TEXT/UTF8).
    text,
    /// WebVTT cues as D_WEBVTT/SUBTITLES writes them (identifier, settings, text) and as S_TEXT/WEBVTT (text alone).
    webvtt,
    webvtt_text,
    other,

    /// A Matroska codec ID's codec (RFC 9559's codec mappings, WebM's).
    pub fn ofMatroska(codec_id: []const u8) Codec {
        const map = .{
            .{ "V_VP8", Codec.vp8 },                 .{ "V_VP9", Codec.vp9 },             .{ "V_AV1", Codec.av1 },
            .{ "V_MPEG4/ISO/AVC", Codec.h264 },      .{ "V_MPEGH/ISO/HEVC", Codec.hevc }, .{ "A_OPUS", Codec.opus },
            .{ "A_VORBIS", Codec.vorbis },           .{ "S_TEXT/UTF8", Codec.text },      .{ "S_TEXT/WEBVTT", Codec.webvtt_text },
            .{ "D_WEBVTT/SUBTITLES", Codec.webvtt },
        };
        inline for (map) |m| if (std.mem.eql(u8, codec_id, m[0])) return m[1];
        if (std.mem.startsWith(u8, codec_id, "A_AAC")) return .aac;
        return .other;
    }

    /// An MP4 sample entry's codec (ISO/IEC 14496-15, the AV1 and VP codec ISO mappings, Opus in ISOBMFF).
    pub fn ofMp4(format: [4]u8) Codec {
        const map = .{
            .{ "avc1", Codec.h264 }, .{ "avc3", Codec.h264 }, .{ "hvc1", Codec.hevc }, .{ "hev1", Codec.hevc },
            .{ "av01", Codec.av1 },  .{ "vp08", Codec.vp8 },  .{ "vp09", Codec.vp9 },  .{ "Opus", Codec.opus },
            // ponytail: mp4a taken as AAC, its esds' object type unread (MP3 in MP4 says so there).
            .{ "mp4a", Codec.aac },
        };
        inline for (map) |m| if (std.mem.eql(u8, &format, m[0])) return m[1];
        return .other;
    }

    /// Whether zui decodes it yet.
    pub fn decodable(c: Codec) bool {
        return c == .test_intra or c == .vp8 or c == .vp9 or c == .av1 or c == .h264 or c == .hevc;
    }
};

/// A track: its kind, codec, a video's size and turn.
pub const Track = struct {
    kind: TrackKind,
    codec: Codec,
    /// A video track's picture size in pixels.
    width: u32 = 0,
    height: u32 = 0,
    /// Degrees counter-clockwise its picture is turned to be shown (an MP4's track matrix): 0, 90, 180, 270.
    rotation: u16 = 0,
    /// #987: its decoder's configuration as the container gives it (Matroska's CodecPrivate, an MP4 sample entry's
    /// av1C/avcC...), borrowed from the video's bytes.
    config: []const u8 = "",
};

/// A packet: one frame's coded bytes, borrowed from the video's.
pub const Packet = struct { pts_ns: i64, keyframe: bool, data: []const u8 };

/// How `Video.open` reads: its limits and whether it borrows the bytes.
pub const Options = struct {
    /// A frame's pixels at most; past it `TooLarge`, before anything is decoded.
    max_pixels: u64 = 1 << 26,
    /// The bytes kept as the caller's, not copied (they must outlive the video).
    borrow: bool = false,
};

/// `open`'s errors: no codec or container known, a broken file, past the limits, out of memory.
pub const Error = error{ Unsupported, Malformed, TooLarge, OutOfMemory };

/// The containers read, one variant each: what the packets borrow from, freed with the video.
const Container = union(enum) {
    testing: test_video.Container,
    matroska: mkv.Demuxed,
    mp4: mp4.Demuxed,

    fn deinit(c: *Container, gpa: std.mem.Allocator) void {
        switch (c.*) {
            .testing => |*t| t.deinit(gpa),
            .matroska => |*m| m.deinit(gpa),
            .mp4 => |*m| m.deinit(gpa),
        }
    }
};

/// The decoders, one variant a codec.
const Decoder = union(enum) {
    test_intra: test_video.Decoder,
    /// #985: VP8 (`vp8.zig`), WebM's V_VP8.
    vp8: vp8.Decoder,
    /// #986: VP9 (`vp9/`), WebM's V_VP9, MP4's vp09.
    vp9: vp9.Decoder,
    /// #987: AV1 (`av1/stream.zig`), WebM's V_AV1, MP4's av01.
    av1: av1.stream.Decoder,
    /// #988: H.264 (`h264/`), WebM's V_MPEG4/ISO/AVC, MP4's avc1 and avc3: its frames in time order, later
    /// than their packets (B-frames), each with its own time.
    h264: h264.Decoder,
    /// #989: HEVC (`hevc/`), WebM's V_MPEGH/ISO/HEVC, MP4's hvc1 and hev1: reordered as H.264's.
    hevc: hevc.Decoder,

    /// The decoder of `codec`; only for one that's `decodable`. Frames past the track's `w` × `h` don't
    /// decode (#985 security review: a key frame bigger than the track would only be cut); H.264's by
    /// whole macroblocks.
    fn of(gpa: std.mem.Allocator, codec: Codec, w: u32, h: u32, config: []const u8) error{OutOfMemory}!Decoder {
        const max_pixels = @as(u64, w) * h;
        return switch (codec) {
            .test_intra => .{ .test_intra = .{} },
            .vp8 => .{ .vp8 = .{ .gpa = gpa, .max_pixels = max_pixels } },
            .vp9 => .{ .vp9 = .init(gpa, max_pixels) },
            .av1 => {
                var d: av1.stream.Decoder = .init(gpa, max_pixels);
                // av1C: four bytes, then the configuration OBUs (its sequence header). One that doesn't read
                // leaves the stream's own to come.
                if (config.len > 4) d.configure(config[4..]) catch {};
                return .{ .av1 = d };
            },
            .h264 => {
                var d = h264.Decoder.init(gpa, (@as(u64, w) + 15) * (@as(u64, h) + 15)) catch return error.OutOfMemory;
                // avcC: its NAL unit lengths and parameter sets; none, Annex B start codes. One that doesn't
                // read leaves the stream's own sets to come.
                if (config.len > 0) d.configure(config) catch {};
                return .{ .h264 = d };
            },
            .hevc => {
                // Coded sizes are whole minimum coding blocks (up to 64) past the shown ones.
                var d = try hevc.Decoder.init(gpa, (@as(u64, w) + 63) * (@as(u64, h) + 63));
                // hvcC: its NAL unit lengths and parameter sets, as avcC's.
                if (config.len > 0) d.configure(config) catch {};
                return .{ .hevc = d };
            },
            else => unreachable,
        };
    }

    fn deinit(d: *Decoder) void {
        switch (d.*) {
            .test_intra => {},
            .vp8 => |*v| v.deinit(),
            .vp9 => |*v| v.deinit(),
            .av1 => |*v| v.deinit(),
            .h264 => |*v| v.deinit(),
            .hevc => |*v| v.deinit(),
        }
    }

    fn reset(d: *Decoder) void {
        switch (d.*) {
            .test_intra => |*t| t.reset(),
            .vp8 => |*v| v.reset(),
            .vp9 => |*v| v.reset(),
            .av1 => |*v| v.reset(),
            .h264 => |*v| v.reset(),
            .hevc => |*v| v.reset(),
        }
    }

    /// Frames decoded and still to give out (H.264's reordering): `decode` with no packet takes the next.
    fn pending(d: *const Decoder) bool {
        return switch (d.*) {
            inline .h264, .hevc => |*v| v.ready.items.len > 0,
            else => false,
        };
    }

    /// Whether it holds a frame at or before `t_ns` not yet given out (a seek's to wait for).
    fn holds(d: *const Decoder, t_ns: i64) bool {
        return switch (d.*) {
            inline .h264, .hevc => |*v| v.holds(t_ns),
            else => false,
        };
    }

    /// `p` into `out`, `w` × `h`: the time of the picture shown, null when it holds none (a VP8 altref frame,
    /// an H.264 picture held for reordering); a frame that doesn't decode `Malformed` (skipped). `last`: the
    /// stream's last packet (H.264's held pictures given out); null `p`: the next held one; `until`: only one
    /// at or before it given (a seek's).
    // ponytail: out of memory while decoding is a frame that doesn't decode.
    fn decode(d: *Decoder, packet: ?Packet, last: bool, until: ?i64, out: []u32, w: u32, h: u32) error{Malformed}!?i64 {
        switch (d.*) {
            inline .h264, .hevc => |*v| return reordered(v, packet, last, until, out, w, h),
            else => {},
        }
        const p = packet orelse return null;
        switch (d.*) {
            .test_intra => |*t| try t.decode(p.keyframe, p.data, out),
            .vp8 => |*v| {
                const frame = (v.decodeFrame(p.data) catch return error.Malformed) orelse return null;
                vp8.toRgbInto(frame, out, w, h);
            },
            .vp9 => |*v| {
                // A superframe's frames in turn; its last shown one shown (a hidden alt-ref and its frame). Each
                // made pixels at once: a picture holds only until the next decode, which may take its buffer
                // (review of #1092).
                var buf: [vp9.max_frames][]const u8 = undefined;
                var shown = false;
                for (vp9.frames(p.data, &buf) catch return error.Malformed) |fr| {
                    const pic = (v.decode(fr) catch return error.Malformed) orelse continue;
                    vp9.toRgbInto(pic, out, w, h);
                    shown = true;
                }
                if (!shown) return null;
            },
            .av1 => |*v| {
                // A temporal unit shows one frame at most (a hidden one shows none).
                const pic = (v.decode(p.data) catch return error.Malformed) orelse return null;
                av1.toPixelsInto(pic, .of(pic), out, w, h);
            },
            .h264, .hevc => unreachable,
        }
        return p.pts_ns;
    }

    /// H.264's and HEVC's: pictures given out in time order from the decoder's buffer, each with its time.
    fn reordered(v: anytype, packet: ?Packet, last: bool, until: ?i64, out: []u32, w: u32, h: u32) error{Malformed}!?i64 {
        var bad = false;
        if (packet) |p| {
            v.decode(p.data, p.pts_ns) catch |e| {
                if (e == error.OutOfMemory) return error.Malformed;
                bad = true;
            };
            v.endPicture() catch return error.Malformed;
            if (last) v.flush() catch return error.Malformed;
        }
        if (until) |t| if (v.ready.items.len > 0 and v.ready.items[0].pts > t) return if (bad) error.Malformed else null;
        const f = v.next() orelse return if (bad) error.Malformed else null;
        f.toRgbInto(out, w, h);
        return f.pts;
    }
};

/// #993: a video's sound and where it starts on the player's clock.
pub const Sound = struct {
    pcm: wav.Pcm,
    start_ns: i64,
};

/// A video: its tracks, its length, its first frame.
pub const Video = struct {
    gpa: std.mem.Allocator,
    bytes: []const u8,
    owned: bool,
    container: Container,
    tracks: []Track,
    /// The video track's packets in time order (their bytes borrowed from the video's).
    packets: []Packet,
    /// The video track `Player` shows.
    video_track: usize,
    width: u32,
    height: u32,
    /// From the first packet's time to the last frame's end: worked out from the packets, never taken from a
    /// header that may lie.
    duration_ns: i64,
    /// The first frame that decodes: what a preview shows before playing.
    poster: Image,

    /// A Matroska or WebM file (#984), an MP4 or QuickTime one (#983), or zui's test video in test builds. One
    /// whose video track's codec zui doesn't decode yet is `Unsupported` (its tracks read, `mkv.parse` and
    /// `mp4.parse` give them).
    pub fn open(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Video {
        const testing_video = builtin.is_test and test_video.isTestVideo(bytes);
        const is_mp4 = !testing_video and mkv.sniff(bytes) == null and mp4.sniff(bytes) != null;
        if (!testing_video and !is_mp4 and mkv.sniff(bytes) == null) return error.Unsupported;
        const kept = if (opts.borrow) bytes else try gpa.dupe(u8, bytes);
        errdefer if (!opts.borrow) gpa.free(kept);
        var container: Container = if (testing_video) .{ .testing = test_video.Container.parse(gpa, kept, opts.max_pixels) catch |e| return switch (e) {
            error.Malformed => error.Malformed,
            error.TooLarge => error.TooLarge,
            error.OutOfMemory => error.OutOfMemory,
        } } else if (is_mp4) .{ .mp4 = try mp4.parse(gpa, kept, .{}) } else .{ .matroska = try mkv.parse(gpa, kept, .{}) };
        errdefer container.deinit(gpa);
        const tracks, const video_track = try tracksOf(gpa, &container);
        errdefer gpa.free(tracks);
        const vt = tracks[video_track];
        if (@as(u64, vt.width) * vt.height > opts.max_pixels) return error.TooLarge;
        if (vt.width == 0 or vt.height == 0) return error.Malformed;
        if (!vt.codec.decodable()) return error.Unsupported;
        const packets = try packetsOf(gpa, &container, video_track);
        errdefer gpa.free(packets);
        if (packets.len == 0) return error.Malformed;
        const poster = try posterOf(gpa, packets, vt.codec, vt.width, vt.height, vt.config);
        return .{
            .gpa = gpa,
            .bytes = kept,
            .owned = !opts.borrow,
            .container = container,
            .tracks = tracks,
            .packets = packets,
            .video_track = video_track,
            .width = vt.width,
            .height = vt.height,
            .duration_ns = durationOf(packets),
            .poster = poster,
        };
    }

    /// Frees its tracks, packets, poster and the bytes it copied.
    pub fn deinit(v: *Video) void {
        v.poster.deinit(v.gpa);
        v.gpa.free(v.packets);
        v.gpa.free(v.tracks);
        v.container.deinit(v.gpa);
        if (v.owned) v.gpa.free(v.bytes);
    }

    /// The packets' count, and one of them.
    pub fn packetCount(v: *const Video) usize {
        return v.packets.len;
    }
    /// The video track's `i`th packet in decode order.
    pub fn packet(v: *const Video, i: usize) Packet {
        return v.packets[i];
    }

    /// #995: a text track's cues (a Matroska S_TEXT/UTF8, S_TEXT/WEBVTT or D_WEBVTT/SUBTITLES track), as
    /// `subtitles.Track`; the caller's to free. `Unsupported` for any other track (MP4's text tracks too:
    /// ponytail, tx3g and wvtt unread).
    pub fn subtitles(v: *const Video, gpa: std.mem.Allocator, track: usize, limits: subtitles_.Limits) (Error || subtitles_.Error)!subtitles_.Track {
        if (track >= v.tracks.len) return error.Unsupported;
        const kind: subtitles_.PacketText = switch (v.tracks[track].codec) {
            .text => .srt,
            .webvtt => .webvtt,
            .webvtt_text => .webvtt_text,
            else => return error.Unsupported,
        };
        const m = switch (v.container) {
            .matroska => |m| m,
            else => return error.Unsupported,
        };
        const number = m.tracks[track].number;
        // Review of #1083: timed as the player's clock is, from the video's first packet.
        const origin = if (v.packetCount() > 0) v.packet(0).pts_ns else 0;
        var list: std.ArrayList(subtitles_.Packet) = .empty;
        defer list.deinit(gpa);
        for (m.packets) |pk| if (pk.track == number) {
            if (list.items.len >= limits.max_cues) return error.TooLarge;
            try list.append(gpa, .{ .pts_ns = pk.pts_ns -| origin, .duration_ns = pk.duration_ns, .data = pk.data });
        };
        return subtitles_.fromPackets(gpa, list.items, kind, limits);
    }

    /// #993: the video's sound, its first audio track zui decodes (Opus, FLAC, Vorbis, AAC) decoded whole, and where
    /// its first sample falls on the player's clock (which starts at the video's first packet); null when it has no
    /// sound zui decodes. The samples are the caller's to free. ponytail: decoded whole when asked (`max_samples` as
    /// a sound's). Review of #1109: its first sample at its track's first packet (`soundStart`), so a track starting
    /// later than the picture (an MP4's empty edit, Matroska's block times) starts as late.
    pub fn sound(v: *const Video, gpa: std.mem.Allocator) error{ OutOfMemory, TooLarge, Malformed }!?Sound {
        const pcm = load.soundIn(gpa, v.bytes, true) catch |e| return switch (e) {
            error.Unsupported => null,
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            else => error.Malformed,
        };
        const origin = if (v.packetCount() > 0) v.packet(0).pts_ns else 0;
        return .{ .pcm = pcm, .start_ns = v.soundStart() -| origin };
    }

    /// The container time of the first sample of the track `load.soundIn` decodes: the first audio track of the
    /// first of Opus, FLAC, Vorbis and AAC the file holds (the decoders' order), at its earliest packet; one primed
    /// (before 0) at 0, as the decoders drop what comes before it.
    fn soundStart(v: *const Video) i64 {
        const mkv_ids = [_][]const u8{ "A_OPUS", "A_FLAC", "A_VORBIS", "A_AAC" };
        const mp4_formats = [_]*const [4]u8{ "Opus", "fLaC", "\x00\x00\x00\x00", "mp4a" };
        for (mkv_ids, mp4_formats) |id, format| switch (v.container) {
            .testing => return 0,
            .matroska => |m| for (m.tracks) |t| {
                if (t.kind != .audio or !std.mem.startsWith(u8, t.codec_id, id)) continue;
                var first: ?i64 = null;
                for (m.packets) |pk| if (pk.track == t.number) {
                    first = @min(first orelse pk.pts_ns, pk.pts_ns);
                };
                return @max(0, first orelse 0);
            },
            .mp4 => |m| for (m.tracks) |t| {
                if (t.kind != .audio or !std.mem.eql(u8, &t.format, format)) continue;
                var first: ?i64 = null;
                for (m.packets) |pk| if (pk.track == t.id) {
                    first = @min(first orelse pk.pts_ns, pk.pts_ns);
                };
                return @max(0, first orelse 0);
            },
        };
        return 0;
    }

    /// The keyframe a seek to `t_ns` starts decoding from: the last at or before it, else the first.
    pub fn keyframeBefore(v: *const Video, t_ns: i64) usize {
        var found: ?usize = null;
        for (0..v.packetCount()) |i| {
            const p = v.packet(i);
            if (p.pts_ns > t_ns) break;
            if (p.keyframe) found = i;
        }
        if (found) |i| return i;
        for (0..v.packetCount()) |i| if (v.packet(i).keyframe) return i;
        return 0;
    }
};

/// The tracks as zui names them, and which one is the video's (the first).
fn tracksOf(gpa: std.mem.Allocator, c: *const Container) Error!struct { []Track, usize } {
    switch (c.*) {
        .testing => |t| {
            const tracks = try gpa.alloc(Track, 1);
            tracks[0] = .{ .kind = .video, .codec = .test_intra, .width = t.width, .height = t.height };
            return .{ tracks, 0 };
        },
        .matroska => |m| {
            const tracks = try gpa.alloc(Track, m.tracks.len);
            errdefer gpa.free(tracks);
            var video_track: ?usize = null;
            for (m.tracks, tracks, 0..) |mt, *t, i| {
                t.* = .{
                    .kind = switch (mt.kind) {
                        .video => .video,
                        .audio => .audio,
                        .subtitle => .subtitle,
                        // ponytail: other tracks (buttons, metadata) listed as subtitles; not played.
                        .other => .subtitle,
                    },
                    .codec = Codec.ofMatroska(mt.codec_id),
                    .width = mt.width,
                    .height = mt.height,
                    .config = mt.private,
                };
                if (mt.kind == .video and !mt.encoded and video_track == null) video_track = i;
            }
            return .{ tracks, video_track orelse return error.Unsupported };
        },
        .mp4 => |m| {
            const tracks = try gpa.alloc(Track, m.tracks.len);
            errdefer gpa.free(tracks);
            var video_track: ?usize = null;
            for (m.tracks, tracks, 0..) |mt, *t, i| {
                t.* = .{
                    .kind = switch (mt.kind) {
                        .video => .video,
                        .audio => .audio,
                        .subtitle, .other => .subtitle,
                    },
                    .codec = Codec.ofMp4(mt.format),
                    .width = mt.width,
                    .height = mt.height,
                    .rotation = mt.rotation,
                    .config = mt.config,
                };
                if (mt.kind == .video and video_track == null) video_track = i;
            }
            return .{ tracks, video_track orelse return error.Unsupported };
        },
    }
}

/// The video track's packets.
fn packetsOf(gpa: std.mem.Allocator, c: *const Container, track: usize) error{OutOfMemory}![]Packet {
    switch (c.*) {
        .testing => |t| {
            const out = try gpa.alloc(Packet, t.packets.len);
            for (t.packets, out) |p, *o| o.* = .{ .pts_ns = @as(i64, p.pts_ms) * std.time.ns_per_ms, .keyframe = p.keyframe, .data = p.data };
            return out;
        },
        .matroska => |m| {
            const number = m.tracks[track].number;
            var n: usize = 0;
            for (m.packets) |p| n += @intFromBool(p.track == number);
            const out = try gpa.alloc(Packet, n);
            var i: usize = 0;
            for (m.packets) |p| if (p.track == number) {
                out[i] = .{ .pts_ns = p.pts_ns, .keyframe = p.keyframe, .data = p.data };
                i += 1;
            };
            // ponytail: packets in file order; a stream with B-frames (decode order not time order) wants
            // reordering by its codec (#988).
            return out;
        },
        .mp4 => |m| {
            const id = m.tracks[track].id;
            var n: usize = 0;
            for (m.packets) |p| n += @intFromBool(p.track == id);
            const out = try gpa.alloc(Packet, n);
            var i: usize = 0;
            for (m.packets) |p| if (p.track == id) {
                out[i] = .{ .pts_ns = p.pts_ns, .keyframe = p.keyframe, .data = p.data };
                i += 1;
            };
            // ponytail: in decode order, as Matroska's (#988 reorders by time).
            return out;
        },
    }
}

/// The first frame that decodes (a black one when none does).
fn posterOf(gpa: std.mem.Allocator, packets: []const Packet, codec: Codec, w: u32, h: u32, config: []const u8) error{OutOfMemory}!Image {
    const px = try gpa.alloc(u32, @as(usize, w) * h);
    @memset(px, 0xFF000000);
    errdefer gpa.free(px);
    var d: Decoder = try .of(gpa, codec, w, h, config);
    defer d.deinit();
    // ponytail: the first `max_poster_tries` packets only; a video whose first picture comes later shows black.
    const tries = @min(packets.len, max_poster_tries);
    for (packets[0..tries], 0..) |p, i| {
        if ((d.decode(p, i + 1 == tries, null, px, w, h) catch null) != null) break;
    }
    return .{ .width = w, .height = h, .pixels = px };
}

const max_poster_tries = 64;

fn durationOf(packets: []const Packet) i64 {
    const first = packets[0].pts_ns;
    // #988: the latest time and the one before it, as packets in decode order (B-frames) needn't be in
    // time order. The last frame shows as long as the one before it did.
    var last: i64 = std.math.minInt(i64);
    var before: ?i64 = null;
    for (packets) |p| {
        if (p.pts_ns > last) {
            if (last != std.math.minInt(i64)) before = last;
            last = p.pts_ns;
        } else if (p.pts_ns < last and (before == null or p.pts_ns > before.?)) before = p.pts_ns;
    }
    const tail = if (before) |b| last -| b else 0;
    return @max(0, last -| first +| tail);
}

/// Media time against the wall clock: playing or paused, at a rate, moved by seeks. Times in nanoseconds.
pub const Clock = struct {
    playing: bool = false,
    rate: f64 = 1,
    /// Media time at `base_wall_ns`.
    base_ns: i64 = 0,
    base_wall_ns: i64 = 0,

    /// The slowest rate: 1/16.
    pub const min_rate = 0.0625;
    /// The fastest rate.
    pub const max_rate = 16;

    /// The media time at `wall_ns` (never before 0).
    pub fn at(c: Clock, wall_ns: i64) i64 {
        if (!c.playing) return c.base_ns;
        const run: f64 = @floatFromInt(wall_ns -| c.base_wall_ns);
        const moved: i64 = @intFromFloat(std.math.clamp(run * c.rate, -9e18, 9e18));
        return @max(0, c.base_ns +| moved);
    }

    /// The wall time media time reaches `t_ns` (null paused).
    pub fn wallAt(c: Clock, t_ns: i64) ?i64 {
        if (!c.playing) return null;
        const left: f64 = @floatFromInt(t_ns -| c.base_ns);
        return c.base_wall_ns +| @as(i64, @intFromFloat(std.math.clamp(@ceil(left / c.rate), -9e18, 9e18)));
    }

    fn rebase(c: *Clock, wall_ns: i64) void {
        c.base_ns = c.at(wall_ns);
        c.base_wall_ns = wall_ns;
    }

    /// Moves from `wall_ns` on.
    pub fn play(c: *Clock, wall_ns: i64) void {
        c.rebase(wall_ns);
        c.playing = true;
    }

    /// Stops where it is at `wall_ns`.
    pub fn pause(c: *Clock, wall_ns: i64) void {
        c.rebase(wall_ns);
        c.playing = false;
    }

    /// Is at `t_ns` (never before 0) from `wall_ns`.
    pub fn seek(c: *Clock, t_ns: i64, wall_ns: i64) void {
        c.base_ns = @max(0, t_ns);
        c.base_wall_ns = wall_ns;
    }

    /// #993: past this a master clock's time is taken at once (a seek, a stall); within it the clock is drawn
    /// toward it.
    pub const max_drift_ns = 250 * std.time.ns_per_ms;

    /// #993: follows a master clock (the sound's heard time at `wall_ns`): drawn an eighth of the way to it each call,
    /// so frames are held or dropped a little at a time; past `max_drift_ns` (a seek, or a sound's time that jumps or
    /// lies) taken at once. Nothing while paused.
    pub fn steer(c: *Clock, t_ns: i64, wall_ns: i64) void {
        if (!c.playing) return;
        const want = @max(0, t_ns);
        c.rebase(wall_ns);
        const diff = @as(i128, want) - c.base_ns;
        if (@abs(diff) > max_drift_ns) {
            c.base_ns = want;
        } else {
            c.base_ns = @max(0, c.base_ns + @as(i64, @intCast(@divTrunc(diff, 8))));
        }
    }

    /// A rate held to `min_rate`..`max_rate` (not finite: 1).
    pub fn setRate(c: *Clock, rate: f64, wall_ns: i64) void {
        c.rebase(wall_ns);
        c.rate = if (std.math.isFinite(rate)) std.math.clamp(rate, min_rate, max_rate) else 1;
    }
};

/// A player's frame queue: frames kept, bytes for them, packets decoded an `update`.
pub const PlayerOptions = struct {
    /// Frames decoded ahead at most.
    max_frames: u32 = 8,
    /// Their pixels together at most (at least one frame is kept whatever its size).
    max_bytes: usize = 64 << 20,
    /// Packets in a row that don't decode before playback fails (a stream with no picture in it).
    max_failures: u32 = 64,
    /// Packets one `update` decodes at most (review of #1083): a player behind catches up over several calls.
    max_decodes: u32 = 32,
};

/// Playing a video's frames: what shows now, and when the next is due.
pub const Player = struct {
    gpa: std.mem.Allocator,
    video: *const Video,
    clock: Clock = .{},
    decoder: Decoder,
    opts: PlayerOptions,
    /// The next packet to decode.
    next: usize = 0,
    /// Buffers of frames decoded ahead, in time order (`ahead` of them, from `head`), each `pts`'s.
    slots: [][]u32,
    pts: []i64,
    head: usize = 0,
    ahead: usize = 0,
    /// The frame on screen.
    shown: Image,
    shown_pts: i64 = 0,
    state: State = .ready,
    /// Frames decoded but never shown, late (counted; `Stats`).
    dropped: u64 = 0,
    failures: u32 = 0,
    /// Packets decoded so far (counted; `Stats`).
    decodes: u64 = 0,
    /// `max_failures` reached: nothing more decoded; `failed` once the frames queued have shown.
    failing: bool = false,
    /// A seek still decoding toward its time (review of #1083: `max_decodes` packets a call); null none.
    seeking: ?i64 = null,
    /// Whether that seek has decoded a picture yet.
    seek_got: bool = false,
    /// Review of #1107: a seek the task finished, its time, for the next `update` to put the clock at.
    seek_done: ?i64 = null,
    /// Moved by every seek and jump: a packet decoded for an older one is thrown away.
    gen: u64 = 0,
    /// The decoder starts over before its next packet (a seek, a jump): done by whoever decodes.
    reset_owed: bool = false,
    /// #988: the decoder holds frames to give out (reordered ones): the next job takes one, no packet.
    draining: bool = false,
    /// #988: a seek's: the decoder holds a frame at or before its time, so it goes on past it.
    seek_held: bool = false,
    /// #982: decoding off the caller's thread (`useIo`); null: `update` decodes, within `max_decodes`.
    sync: ?*Sync = null,

    /// Where a player is: playing or able to, at the end, or given up.
    pub const State = enum {
        ready,
        /// Its last frame shown, at its end: `play` again starts over.
        ended,
        /// Too many packets in a row didn't decode: the last frame stays.
        failed,
    };

    /// A player of `video` (borrowed), its frame buffers made now, at the start and paused.
    pub fn init(gpa: std.mem.Allocator, video: *const Video, opts: PlayerOptions) error{OutOfMemory}!Player {
        const frame = @as(usize, video.width) * video.height;
        const frames = std.math.clamp(opts.max_bytes / @max(1, frame * 4), 1, @max(1, opts.max_frames));
        const slots = try gpa.alloc([]u32, frames);
        var made: usize = 0;
        errdefer {
            for (slots[0..made]) |s| gpa.free(s);
            gpa.free(slots);
        }
        while (made < frames) : (made += 1) slots[made] = try gpa.alloc(u32, frame);
        const pts = try gpa.alloc(i64, frames);
        errdefer gpa.free(pts);
        const shown = try gpa.dupe(u32, video.poster.pixels);
        errdefer gpa.free(shown);
        const vt = video.tracks[video.video_track];
        var p: Player = .{
            .gpa = gpa,
            .video = video,
            .decoder = try .of(gpa, vt.codec, video.width, video.height, vt.config),
            .opts = opts,
            .slots = slots,
            .pts = pts,
            .shown = .{ .width = video.width, .height = video.height, .pixels = shown },
        };
        p.seekTo(0);
        return p;
    }

    /// What the player and its decoding task share (#982), under `mutex`: the task plans a packet under the
    /// lock, decodes it outside it (the decoder and the slot it writes are the task's meanwhile), and commits
    /// it under the lock unless a seek moved `gen` since.
    const Sync = struct {
        mutex: std.Io.Mutex = .init,
        io: std.Io,
        waker: *Waker,
        group: std.Io.Group = .init,
        running: bool = false,
        /// A task was started since the group was last awaited: its resources are the group's till then.
        launched: bool = false,
        stopping: bool = false,
        /// Tasks started (counted; tests).
        started: u32 = 0,

        fn lock(sy: *Sync) void {
            sy.mutex.lockUncancelable(sy.io);
        }
        /// A finished task's resources given back (`Io.Group`: `await` must follow every `concurrent`); one still
        /// running waited for.
        fn reap(sy: *Sync) void {
            if (!sy.launched) return;
            sy.group.await(sy.io) catch {};
            sy.launched = false;
        }
        fn unlock(sy: *Sync) void {
            sy.mutex.unlock(sy.io);
        }
    };

    /// #982: from now on packets decode in a task on `io` (`run`'s, `Frame.io`), `waker` asked for a frame as
    /// each lands; `update` only takes what's ready. Out of memory, or no `io` able to run a task: decoded by
    /// `update` as before. Another `io` or waker later (another `run`) is taken once no task is running; the
    /// first must outlive the player meanwhile, as a `pdf.Document`'s does.
    pub fn useIo(p: *Player, io: std.Io, waker: *Waker) void {
        if (p.sync) |sy| {
            sy.mutex.lockUncancelable(io);
            defer sy.mutex.unlock(io);
            const same = sy.io.userdata == io.userdata and sy.io.vtable == io.vtable and sy.waker == waker;
            if (same or sy.running) return;
            sy.reap();
            sy.io = io;
            sy.waker = waker;
            return;
        }
        const sy = p.gpa.create(Sync) catch return;
        sy.* = .{ .io = io, .waker = waker };
        p.sync = sy;
    }

    /// Frees its buffers and decoder, once its decoding task stopped.
    pub fn deinit(p: *Player) void {
        if (p.sync) |sy| {
            sy.lock();
            sy.stopping = true;
            sy.unlock();
            sy.group.await(sy.io) catch {}; // whether launched or not: one may be finishing
            p.gpa.destroy(sy);
        }
        p.decoder.deinit();
        for (p.slots) |s| p.gpa.free(s);
        p.gpa.free(p.slots);
        p.gpa.free(p.pts);
        p.gpa.free(p.shown.pixels);
    }

    fn lock(p: *Player) void {
        if (p.sync) |sy| sy.lock();
    }
    fn unlock(p: *Player) void {
        if (p.sync) |sy| sy.unlock();
    }

    /// Plays from `wall_ns`; once ended, from the start.
    pub fn play(p: *Player, wall_ns: i64) void {
        p.lock();
        defer p.unlock();
        if (p.state == .ended) {
            p.state = .ready; // review of #982: so it ends again
            p.seekTo(0);
            p.clock.seek(0, wall_ns);
        }
        if (p.state == .failed) return;
        p.clock.play(wall_ns);
    }

    /// Pauses at `wall_ns`.
    pub fn pause(p: *Player, wall_ns: i64) void {
        p.lock();
        defer p.unlock();
        p.clock.pause(wall_ns);
    }

    /// Plays at `rate` from `wall_ns`, held to the clock's range.
    pub fn setRate(p: *Player, rate: f64, wall_ns: i64) void {
        p.lock();
        defer p.unlock();
        p.clock.setRate(rate, wall_ns);
    }

    /// The picture at `t_ns` (held to the video's length), from the keyframe before it; playing or paused
    /// as it was.
    pub fn seek(p: *Player, t_ns: i64, wall_ns: i64) void {
        p.lock();
        defer p.unlock();
        const t = std.math.clamp(t_ns, 0, p.video.duration_ns);
        if (p.state == .ended) p.state = .ready;
        p.seekTo(t);
        p.clock.seek(t, wall_ns);
        if (p.state == .failed) p.clock.pause(wall_ns);
    }

    /// Review of #1109: whether a seek still decodes toward its time (the clock held there meanwhile).
    pub fn seekPending(p: *Player) bool {
        p.lock();
        defer p.unlock();
        return p.seeking != null;
    }

    /// Review of #1108: its `state` read under the lock a decoding task writes it under (`failed` lands there).
    pub fn status(p: *Player) State {
        p.lock();
        defer p.unlock();
        return p.state;
    }

    /// #993: follows a master clock, the sound's heard time `t_ns` at `wall_ns` (`Clock.steer`): drawn toward it a
    /// little each call, frames held or dropped to keep within one; past `Clock.max_drift_ns` a seek there. Nothing
    /// while paused, ended or failed.
    pub fn steer(p: *Player, t_ns: i64, wall_ns: i64) void {
        p.lock();
        defer p.unlock();
        // Review of #1109: never while a seek decodes toward its time (the clock held there): a correction would
        // start it over before it lands.
        if (!p.clock.playing or p.state != .ready or p.seeking != null) return;
        const t = std.math.clamp(t_ns, 0, p.video.duration_ns);
        if (@abs(@as(i128, t) - p.clock.at(wall_ns)) > Clock.max_drift_ns) {
            p.seekTo(t);
            p.clock.seek(t, wall_ns);
        } else p.clock.steer(t, wall_ns);
    }

    fn seekTo(p: *Player, t_ns: i64) void {
        p.head = 0;
        p.ahead = 0;
        p.restart();
        p.failures = 0;
        p.failing = false;
        if (p.state == .failed) p.state = .ready;
        const v = p.video;
        p.next = v.keyframeBefore(v.packet(0).pts_ns +| t_ns);
        p.seeking = t_ns;
        p.seek_done = null;
        p.seek_got = false;
        if (p.sync == null) {
            var budget = p.opts.max_decodes;
            p.work(&budget);
            p.take(t_ns, false);
        }
    }

    /// The decoder starts over at the next packet; what's being decoded now is thrown away.
    fn restart(p: *Player) void {
        p.gen +%= 1;
        p.reset_owed = true;
        p.draining = false;
        p.seek_held = false;
    }

    /// A packet to decode and where its picture goes.
    const Job = struct { index: usize, slot: usize, seek: bool, gen: u64, reset: bool, drain: bool = false, until: ?i64 = null };

    /// A job's outcome: the time of the picture it made (null: none), whether the decoder holds more to give
    /// (within the seek's time, for a seek's), and whether it holds one at or before the seek's time.
    const Outcome = struct { pts: ?i64, more: bool, held: bool = false };

    /// The next packet to decode, a budget's unit taken; null: nothing to (the queue full, the packets done,
    /// failed, or the budget spent). A seek past its time is finished on the way.
    fn plan(p: *Player, budget: *u32) ?Job {
        const v = p.video;
        const first = v.packet(0).pts_ns;
        while (true) {
            if (p.state == .failed or p.failing or budget.* == 0) return null;
            var slot = (p.head + p.ahead) % p.slots.len;
            const seeks = p.seeking != null;
            if (p.seeking) |t| {
                // Review of #982: a keyframe later than the time asked waits for its own time (black till then).
                // Times saturate: a hostile file's are anywhere in an i64.
                if (!p.draining and !p.seek_held and (p.next >= v.packetCount() or v.packet(p.next).pts_ns -| first > t)) {
                    p.finishSeek(t);
                    continue;
                }
                slot = p.head;
            } else if (p.ahead >= p.slots.len or (p.next >= v.packetCount() and !p.draining)) return null;
            budget.* -= 1;
            const job: Job = .{
                .index = p.next,
                .slot = slot,
                .seek = seeks,
                .gen = p.gen,
                .reset = p.reset_owed,
                .drain = p.draining,
                .until = if (p.seeking) |t| first +| t else null,
            };
            p.reset_owed = false;
            return job;
        }
    }

    /// A job's packet decoded into its slot: the decoder's and the slot's owner's work, outside any lock.
    fn decodeJob(p: *Player, job: Job) Outcome {
        const v = p.video;
        if (job.reset) p.decoder.reset();
        // A drain, or a seek's past the packets (a held frame to wait for): no packet.
        const packet: ?Packet = if (job.drain or job.index >= v.packetCount()) null else v.packet(job.index);
        const pts = p.decoder.decode(packet, job.index + 1 == v.packetCount(), job.until, p.slots[job.slot], v.width, v.height) catch null;
        const d = &p.decoder;
        const more = if (job.until) |t| d.pending() and d.holds(t) else d.pending();
        return .{ .pts = pts, .more = more, .held = if (job.until) |t| d.holds(t) else false };
    }

    /// A job's outcome kept, unless a seek or jump came since.
    fn commit(p: *Player, job: Job, out: Outcome) void {
        if (job.gen != p.gen) return;
        const v = p.video;
        if (!job.drain and job.index < v.packetCount()) p.next = job.index + 1;
        p.draining = out.more;
        p.seek_held = job.seek and out.held;
        p.decodes += 1;
        const pic = out.pts != null;
        // #985 security review: a packet with no picture (an altref) counts as a failure until one shows, so a
        // stream of them can't be decoded without end. Review of #982: a seek's failures count as playing's do.
        if (!pic) {
            p.failures += 1;
            if (p.failures < p.opts.max_failures) return;
            if (job.seek) {
                p.state = .failed;
                p.finishSeek(p.seeking.?);
            } else p.failing = true; // review of #982: the frames queued still show; `update` fails it once they have
            return;
        }
        p.failures = 0;
        if (job.seek) {
            p.seek_got = true;
            return;
        }
        p.pts[job.slot] = out.pts.? -| v.packet(0).pts_ns;
        p.ahead += 1;
    }

    /// A seek's picture, its last packet's (nothing decoded: black, never a picture of another time), queued
    /// at its time.
    fn finishSeek(p: *Player, t_ns: i64) void {
        if (!p.seek_got) @memset(p.slots[p.head], 0xFF000000);
        p.pts[p.head] = t_ns;
        p.ahead = 1;
        p.seeking = null;
    }

    /// Packets decoded here, at most `budget` of them (no task: `update`'s own thread).
    fn work(p: *Player, budget: *u32) void {
        while (p.plan(budget)) |job| p.commit(job, p.decodeJob(job));
    }

    /// The task decoding ahead (#982): a packet at a time until there's nothing to do or the player goes.
    fn task(p: *Player, sy: *Sync) void {
        var landed = false;
        while (true) {
            sy.lock();
            var budget: u32 = std.math.maxInt(u32);
            // A player going stops it now, not once its queue is full.
            const seeking_before = p.seeking;
            const job = if (sy.stopping) null else p.plan(&budget);
            if (seeking_before != null and p.seeking == null) p.seek_done = seeking_before;
            if (job == null) {
                // Review of #1107: what `update` must see though no picture landed asks a frame too: a seek
                // `plan` finished, a failure, the last packet.
                if (p.seek_done != null or p.failing or p.state == .failed or p.next >= p.video.packetCount()) landed = true;
                // Read before the unlock: from then on the player may reap, switch or free `sy`.
                const waker = sy.waker;
                sy.running = false;
                sy.unlock();
                waker.done(landed);
                return;
            }
            sy.unlock();
            const pic = p.decodeJob(job.?);
            sy.lock();
            const was = p.ahead;
            const seeking_was = p.seeking;
            const seeking = seeking_was != null;
            p.commit(job.?, pic);
            if (seeking and p.seeking == null) p.seek_done = seeking_was;
            const news = p.ahead != was or (seeking and p.seeking == null) or p.state == .failed or p.failing;
            sy.unlock();
            if (news) {
                landed = true;
                sy.waker.wake();
            }
        }
    }

    /// Whether there's a packet to decode (a seek going on, or room in the queue and packets left).
    fn hasWork(p: *const Player) bool {
        if (p.state == .failed or p.failing) return false;
        // Review of #1108: a seek past the last packet still has its picture to finish.
        if (p.seeking != null) return true;
        // A seek empties the queue, and the task finishes one before it stops: room is left while it goes on.
        return p.ahead < p.slots.len and (p.next < p.video.packetCount() or p.draining);
    }

    /// The task started when there's work and it isn't running; it can't start: `false`, decoded here.
    fn kick(p: *Player, sy: *Sync) bool {
        if (sy.running) return true;
        sy.reap();
        if (!p.hasWork()) return true;
        sy.running = true;
        sy.waker.begin();
        sy.group.concurrent(sy.io, task, .{ p, sy }) catch {
            // No task can run on this Io: decoded in `update` from now on, never asked again. Nothing of the
            // group's is left (reaped above), so `sy` goes.
            sy.running = false;
            sy.waker.done(false);
            p.sync = null;
            p.gpa.destroy(sy);
            return false;
        };
        sy.launched = true;
        sy.started += 1;
        return true;
    }

    /// The frames due at `now` taken from the queue, those before the last dropped (`late`: a frame already
    /// taken this call).
    fn take(p: *Player, now: i64, took_in: bool) void {
        var took = took_in;
        while (p.ahead > 0 and p.pts[p.head] <= now) {
            if (took) p.dropped += 1;
            std.mem.swap([]u32, &p.slots[p.head], &p.shown.pixels);
            p.shown_pts = p.pts[p.head];
            p.head = (p.head + 1) % p.slots.len;
            p.ahead -= 1;
            took = true;
        }
    }

    /// What `update` gives: the frame to draw and when the next is due on the wall clock (null: none is, paused,
    /// ended or failed; with a task, also while it decodes: its `waker` asks the frame).
    pub const Shown = struct { image: *const Image, next_wall_ns: ?i64 };

    /// Frames decoded ahead, the one due at `wall_ns` taken (those before it dropped), the end noticed.
    pub fn update(p: *Player, wall_ns: i64) Shown {
        p.lock();
        defer p.unlock();
        const v = p.video;
        const first = v.packet(0).pts_ns;
        var budget = p.opts.max_decodes;
        var off = if (p.sync) |sy| p.kick(sy) else false;
        // Review of #1083: a seek still decoding goes on (within the budget here), the clock held at its time, a
        // frame asked at once till it's done (with a task, its waker's). Review of #1107: one the task finished
        // since puts the clock there now, not where it ran on to meanwhile.
        if (p.seeking orelse p.seek_done) |t| {
            if (!off and p.seeking != null) p.work(&budget);
            p.clock.seek(t, wall_ns);
            if (p.state == .failed) p.clock.pause(wall_ns);
            if (p.seeking != null) return .{ .image = &p.shown, .next_wall_ns = if (off) null else wall_ns };
            p.seek_done = null;
        }
        const now = p.clock.at(wall_ns);
        // Review of #1107: a picture already decoded and due is shown before a catch-up drops the queue.
        var took = false;
        {
            const was = p.ahead;
            p.take(now, false);
            took = p.ahead != was;
        }
        // Review of #1083: behind all that's queued, a keyframe at or before now past the next packet starts it
        // again from there, the packets between never decoded.
        const queued_end = if (p.ahead > 0) p.pts[(p.head + p.ahead - 1) % p.slots.len] else p.shown_pts;
        if (queued_end < now and p.state != .failed and !p.failing) {
            const k = v.keyframeBefore(first +| now);
            if (k > p.next) {
                p.dropped +|= p.ahead + (k - p.next);
                p.ahead = 0;
                p.head = 0;
                p.restart();
                p.next = k;
            }
        }
        if (off) {
            p.take(now, took);
            // Review of #1107: a task that can't start now decodes here, this very call.
            if (p.sync) |sy| off = p.kick(sy);
        }
        if (!off) {
            // Frames due taken, the queue filled again while the ones it held were all due (a stall), within the
            // budget.
            while (true) {
                p.work(&budget);
                const was = p.ahead;
                p.take(now, took);
                took = took or p.ahead != was;
                if (p.ahead > 0 or p.next >= v.packetCount() or p.state == .failed or p.failing or budget == 0) break;
            }
            p.work(&budget);
        }
        if (p.failing and p.ahead == 0) {
            // Review of #1083: the picture stopped, so does the clock.
            p.state = .failed;
            p.clock.pause(wall_ns);
        }
        if (p.ahead == 0 and p.next >= v.packetCount() and p.state == .ready and now >= v.duration_ns) {
            p.state = .ended;
            p.clock.pause(wall_ns);
            p.clock.seek(v.duration_ns, wall_ns);
        }
        const due: ?i64 = if (p.state == .failed) null else if (p.ahead > 0) p.pts[p.head] else if (p.state == .ready and p.next >= v.packetCount()) v.duration_ns else null;
        return .{ .image = &p.shown, .next_wall_ns = if (due) |d| p.clock.wallAt(d) else null };
    }
};

const testing = std.testing;
const ms = std.time.ns_per_ms;

/// Test-only: a test video of `n` frames 40 ms apart, a keyframe every `gop` (red rising by 1 each frame).
fn testVideo(gpa: std.mem.Allocator, n: usize, gop: usize) ![]u8 {
    const packets = try gpa.alloc(test_video.Packet, n);
    defer gpa.free(packets);
    const datas = try gpa.alloc([3]u8, n);
    defer gpa.free(datas);
    for (packets, datas, 0..) |*p, *d, i| {
        const key = i % gop == 0;
        d.* = if (key) .{ @intCast(i % 256), 0, 0 } else .{ 1, 0, 0 };
        p.* = .{ .pts_ms = @intCast(i * 40), .keyframe = key, .data = d };
    }
    return test_video.encode(gpa, 4, 3, packets);
}

fn red(img: *const Image) u8 {
    return @truncate(img.pixels[0] >> 16);
}

test "#982: a video's track, size, length and poster" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 10, 4);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    try testing.expectEqual(@as(usize, 1), v.tracks.len);
    try testing.expectEqual(TrackKind.video, v.tracks[0].kind);
    try testing.expectEqual(@as(u32, 4), v.width);
    try testing.expectEqual(@as(i64, 400 * ms), v.duration_ns);
    try testing.expectEqual(test_video.argb(.{ 0, 0, 0 }), v.poster.pixels[0]);
    try testing.expectError(error.Unsupported, Video.open(gpa, "not a video", .{}));
    try testing.expectEqual(@as(usize, 4), v.keyframeBefore(5 * 40 * ms));
    try testing.expectEqual(@as(usize, 8), v.keyframeBefore(9 * 40 * ms));
    try testing.expectEqual(@as(usize, 4), v.keyframeBefore(4 * 40 * ms)); // exactly at it
}

test "#982: the clock: playing, paused, a seek, a rate held to its range" {
    var c: Clock = .{};
    try testing.expectEqual(@as(i64, 0), c.at(5 * ms));
    c.play(10 * ms);
    try testing.expectEqual(@as(i64, 30 * ms), c.at(40 * ms));
    try testing.expectEqual(@as(i64, 0), c.at(0)); // before it started: never before 0
    try testing.expectEqual(@as(?i64, 110 * ms), c.wallAt(100 * ms));
    c.setRate(2, 40 * ms);
    try testing.expectEqual(@as(i64, 50 * ms), c.at(50 * ms));
    c.pause(60 * ms);
    try testing.expectEqual(@as(i64, 70 * ms), c.at(1000 * ms));
    try testing.expectEqual(@as(?i64, null), c.wallAt(100 * ms));
    c.seek(-5, 70 * ms);
    try testing.expectEqual(@as(i64, 0), c.at(80 * ms));
    c.setRate(std.math.nan(f64), 0);
    try testing.expectEqual(@as(f64, 1), c.rate);
    c.setRate(1000, 0);
    try testing.expectEqual(Clock.max_rate, c.rate);
}

test "#982: playing: each frame at its time, late ones dropped, the end held, play again from the start" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 10, 4);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer p.deinit();
    try testing.expectEqual(@as(u8, 0), red(p.update(0).image));
    p.play(1000 * ms);
    try testing.expectEqual(@as(u8, 1), red(p.update(1000 * ms + 40 * ms).image)); // due exactly now
    var s = p.update(1000 * ms + 45 * ms);
    try testing.expectEqual(@as(u8, 1), red(s.image));
    try testing.expectEqual(@as(?i64, 1000 * ms + 80 * ms), s.next_wall_ns);
    // A long stall: frames 2..6 late, 7 shown (keyframe 4, then +1s).
    s = p.update(1000 * ms + 290 * ms);
    try testing.expectEqual(@as(u8, 7), red(s.image));
    try testing.expect(p.dropped > 0);
    s = p.update(1000 * ms + 400 * ms); // its end exactly
    try testing.expectEqual(@as(u8, 9), red(s.image));
    try testing.expectEqual(Player.State.ended, p.state);
    try testing.expectEqual(@as(?i64, null), s.next_wall_ns);
    p.play(2000 * ms);
    try testing.expectEqual(@as(u8, 0), red(p.update(2000 * ms).image));
}

test "#982: a seek decodes from the keyframe before it; past the end the last frame" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 10, 4);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{});
    defer p.deinit();
    p.seek(6 * 40 * ms + 10 * ms, 0);
    try testing.expectEqual(@as(u8, 6), red(p.update(0).image)); // keyframe 4 (red 4), +1, +1
    p.seek(6 * 40 * ms, 0); // exactly at a frame
    try testing.expectEqual(@as(u8, 6), red(p.update(0).image));
    p.seek(1 << 50, 0);
    try testing.expectEqual(@as(u8, 9), red(p.update(0).image));
    try testing.expectEqual(v.duration_ns, p.clock.at(0)); // held to its length
    p.seek(-7, 0);
    try testing.expectEqual(@as(u8, 0), red(p.update(0).image));
}

test "#982: the queue's memory bounded; a stream with no picture fails, its frame kept" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 10, 4);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{ .max_frames = 100, .max_bytes = 4 * 3 * 4 * 2 });
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.slots.len);
    var one = try Player.init(gpa, &v, .{ .max_bytes = 1 });
    defer one.deinit();
    try testing.expectEqual(@as(usize, 1), one.slots.len);
    // Deltas only: nothing decodes.
    const none = try test_video.encode(gpa, 2, 2, &.{
        .{ .pts_ms = 0, .keyframe = false, .data = &.{ 1, 1, 1 } },
        .{ .pts_ms = 40, .keyframe = false, .data = &.{ 1, 1, 1 } },
        .{ .pts_ms = 80, .keyframe = false, .data = &.{ 1, 1, 1 } },
    });
    defer gpa.free(none);
    var nv = try Video.open(gpa, none, .{});
    defer nv.deinit();
    var np = try Player.init(gpa, &nv, .{ .max_failures = 2 });
    defer np.deinit();
    np.play(0);
    const s = np.update(10 * ms);
    try testing.expectEqual(Player.State.failed, np.state);
    try testing.expectEqual(@as(u32, 0xFF000000), s.image.pixels[0]);
    // Failures count in a row: one between pictures doesn't add up.
    const some = try test_video.encode(gpa, 2, 2, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 1, 1, 1 } },
        .{ .pts_ms = 40, .keyframe = false, .data = &.{1} },
        .{ .pts_ms = 80, .keyframe = true, .data = &.{ 2, 2, 2 } },
        .{ .pts_ms = 120, .keyframe = false, .data = &.{1} },
        .{ .pts_ms = 160, .keyframe = true, .data = &.{ 3, 3, 3 } },
    });
    defer gpa.free(some);
    var sv = try Video.open(gpa, some, .{});
    defer sv.deinit();
    var sp = try Player.init(gpa, &sv, .{ .max_failures = 2 });
    defer sp.deinit();
    sp.play(0);
    _ = sp.update(1000 * ms);
    try testing.expectEqual(Player.State.ended, sp.state);
}

/// Test-only: `update` with the decoding task (#982) as an app's frames go: the task's work let finish and
/// `update` again, as its wake asks, until nothing more lands (at most 16 rounds).
fn settled(p: *Player, w: *Waker, wall: i64) Player.Shown {
    var s = p.update(wall);
    for (0..16) |_| {
        w.settle(testing.io);
        if (!w.take()) break;
        s = p.update(wall);
    }
    return s;
}

test "review of #1108: a seek to the end begun in update and left to a task still finishes" {
    const gpa = testing.allocator;
    // One keyframe and 31 deltas: the seek's 32 decodes spent before it reaches the packets' end.
    const bytes = try testVideo(gpa, 32, 32);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var w: Waker = .init();
    defer w.deinit();
    var p = try Player.init(gpa, &v, .{});
    defer p.deinit();
    p.seek(v.duration_ns, 0);
    try testing.expect(p.seekPending());
    p.useIo(testing.io, &w);
    const s = settled(&p, &w, 0);
    try testing.expect(!p.seekPending());
    try testing.expectEqual(@as(u8, 31), red(s.image));
}

test "#982: decoding in a task off the caller's thread shows what decoding in update does" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 40, 8);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var w: Waker = .init();
    defer w.deinit();
    var here = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer here.deinit();
    var off = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer off.deinit();
    off.useIo(testing.io, &w);
    here.play(0);
    off.play(0);
    var t: i64 = 0;
    while (t <= 1700 * ms) : (t += 20 * ms) {
        const a = here.update(t);
        const b = settled(&off, &w, t);
        try testing.expectEqual(red(a.image), red(b.image));
        try testing.expectEqual(a.next_wall_ns, b.next_wall_ns);
        try testing.expectEqual(here.state, off.state);
    }
    try testing.expectEqual(Player.State.ended, off.state);
    try testing.expect(off.sync.?.started > 0); // decoded in tasks, not in update
    // Nothing left to decode: no task started for nothing.
    const started = off.sync.?.started;
    for (0..3) |_| _ = settled(&off, &w, 1800 * ms);
    try testing.expectEqual(started, off.sync.?.started);
    // A seek, then a stall the queue can't cover (a jump to the keyframe before now).
    here.seek(13 * 40 * ms, 2000 * ms);
    off.seek(13 * 40 * ms, 2000 * ms);
    try testing.expectEqual(red(here.update(2000 * ms).image), red(settled(&off, &w, 2000 * ms).image));
    here.play(2000 * ms);
    off.play(2000 * ms);
    try testing.expectEqual(red(here.update(2900 * ms).image), red(settled(&off, &w, 2900 * ms).image));
    try testing.expect(off.dropped > 0);
    // Another waker (another run's): taken once no task runs, its tasks counted there.
    var w2: Waker = .init();
    defer w2.deinit();
    off.useIo(testing.io, &w2);
    try testing.expectEqual(&w2, off.sync.?.waker);
    off.seek(0, 3000 * ms);
    _ = settled(&off, &w2, 3000 * ms);
    try testing.expect(off.sync.?.started > started);
    try testing.expect(!w.busy() and !w2.busy());
}

test "#982: the task: a seek while it decodes throws its packet away; a player let go while it runs waits for it" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 400, 50);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var w: Waker = .init();
    defer w.deinit();
    for (0..20) |k| {
        var p = try Player.init(gpa, &v, .{ .max_frames = 8 });
        p.useIo(testing.io, &w);
        p.play(0);
        _ = p.update(0); // the task started
        p.seek(@as(i64, @intCast(k)) * 160 * ms, 0);
        if (k % 2 == 0) {
            p.deinit(); // while it runs
            continue;
        }
        const s = settled(&p, &w, 0);
        // The seek's frame: keyframe (k * 4 / 50 * 50) plus the deltas to frame k * 4.
        try testing.expectEqual(@as(u8, @intCast((k * 4) % 256)), red(s.image));
        p.deinit();
    }
    try testing.expect(!w.busy());
}

test "review of #1107: a seek the task finished puts the clock at its time, not where it ran on to" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 40, 8);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer p.deinit();
    p.play(0);
    _ = p.update(0);
    // As the task leaves it: the seek's picture queued, its time kept for `update`; the clock ran on meanwhile.
    p.seek_done = 400 * ms;
    _ = p.update(900 * ms);
    try testing.expectEqual(@as(?i64, null), p.seek_done);
    try testing.expectEqual(@as(i64, 400 * ms), p.clock.at(900 * ms));
    // A failed one pauses it there.
    p.state = .failed;
    p.seek_done = 200 * ms;
    _ = p.update(1000 * ms);
    try testing.expectEqual(@as(i64, 200 * ms), p.clock.at(5000 * ms));
}

test "review of #1107: a task whose seek fills the only slot asks a frame, and the seek's picture is shown" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 40, 8);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var w: Waker = .init();
    defer w.deinit();
    var p = try Player.init(gpa, &v, .{ .max_frames = 1 });
    defer p.deinit();
    p.useIo(testing.io, &w);
    p.pause(0);
    _ = settled(&p, &w, 0);
    p.seek(20 * 40 * ms, 0);
    _ = p.update(0);
    w.settle(testing.io);
    try testing.expect(w.take());
    try testing.expectEqual(@as(u8, 20), red(settled(&p, &w, 0).image));
}

test "#982: a packet decoded for an older seek is thrown away, the next packet the new seek's" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 40, 8);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer p.deinit();
    var budget: u32 = 1;
    const job = p.plan(&budget).?;
    const pic = p.decodeJob(job);
    p.seekTo(20 * 40 * ms); // meanwhile: a seek done
    const next = p.next;
    const ahead = p.ahead;
    p.commit(job, pic); // the old packet's
    try testing.expectEqual(next, p.next);
    try testing.expectEqual(ahead, p.ahead);
    try testing.expectEqual(@as(u8, 20), red(&p.shown));
    // A job planned after the seek starts the decoder over.
    p.restart();
    budget = 1;
    try testing.expect(p.plan(&budget).?.reset);
    budget = 1;
    try testing.expect(!p.plan(&budget).?.reset);
}

test "#982: the task fails a stream with no picture as update does, and out of memory decodes in update" {
    const gpa = testing.allocator;
    const none = try test_video.encode(gpa, 2, 2, &.{
        .{ .pts_ms = 0, .keyframe = false, .data = &.{ 1, 1, 1 } },
        .{ .pts_ms = 40, .keyframe = false, .data = &.{ 1, 1, 1 } },
        .{ .pts_ms = 80, .keyframe = false, .data = &.{ 1, 1, 1 } },
    });
    defer gpa.free(none);
    var nv = try Video.open(gpa, none, .{});
    defer nv.deinit();
    var w: Waker = .init();
    defer w.deinit();
    var np = try Player.init(gpa, &nv, .{ .max_failures = 2 });
    defer np.deinit();
    np.useIo(testing.io, &w);
    // Review of #1108: `init` failed it already, in this thread; a seek starts over, for the task to fail.
    np.seek(0, 0);
    try testing.expectEqual(Player.State.ready, np.state);
    np.play(0);
    _ = settled(&np, &w, 10 * ms);
    const s = np.update(10 * ms);
    try testing.expect(np.sync.?.started > 0);
    try testing.expectEqual(Player.State.failed, np.status());
    try testing.expectEqual(@as(u32, 0xFF000000), s.image.pixels[0]);
    // No memory for what it shares with a task: decoded in update.
    const bytes = try testVideo(gpa, 10, 4);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var p = try Player.init(gpa, &v, .{});
    defer p.deinit();
    p.gpa = fa.allocator();
    p.useIo(testing.io, &w);
    p.gpa = gpa;
    try testing.expect(p.sync == null);
    p.seek(6 * 40 * ms, 0);
    try testing.expectEqual(@as(u8, 6), red(p.update(0).image));
}

test "#982: hostile videos: every prefix and byte flip opens or fails, plays without a panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 6, 3);
    defer gpa.free(bytes);
    const Run = struct {
        fn run(a: std.mem.Allocator, b: []const u8) !void {
            var v = Video.open(a, b, .{ .max_pixels = 1 << 12 }) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => return,
            };
            defer v.deinit();
            var p = try Player.init(a, &v, .{ .max_frames = 2 });
            defer p.deinit();
            p.play(0);
            _ = p.update(100 * ms);
            p.seek(130 * ms, 100 * ms);
            _ = p.update(1000 * ms);
        }
    };
    for (0..bytes.len) |n| try Run.run(gpa, bytes[0..n]);
    const flipped = try gpa.dupe(u8, bytes);
    defer gpa.free(flipped);
    for (0..flipped.len) |i| for ([_]u8{ 0x01, 0x80, 0xFF }) |m| {
        flipped[i] ^= m;
        try Run.run(gpa, flipped);
        flipped[i] ^= m;
    };
    try testing.checkAllAllocationFailures(gpa, Run.run, .{bytes});
}

test "#984: a WebM's tracks named; #985: its VP8 video opens, the Opus track listed" {
    try testing.expectEqual(Codec.vp8, Codec.ofMatroska("V_VP8"));
    try testing.expectEqual(Codec.aac, Codec.ofMatroska("A_AAC/MPEG4/LC"));
    try testing.expectEqual(Codec.webvtt, Codec.ofMatroska("D_WEBVTT/SUBTITLES"));
    try testing.expectEqual(Codec.other, Codec.ofMatroska("V_MS/VFW/FOURCC"));
    var v = try Video.open(testing.allocator, @embedFile("testdata/mkv/vp8_opus.webm"), .{});
    defer v.deinit();
    try testing.expectEqual(Codec.vp8, v.tracks[v.video_track].codec);
    try testing.expectEqual(Codec.opus, v.tracks[1 - v.video_track].codec);
    try testing.expectEqual(@as(u32, 64), v.width);
    // Too big for the caller: refused before anything is decoded.
    try testing.expectError(error.TooLarge, Video.open(testing.allocator, @embedFile("testdata/mkv/vp8_opus.webm"), .{ .max_pixels = 64 * 48 - 1 }));
}

test "#985: a VP8 video plays: the poster its first frame, each frame at its time, the hidden altref never shown" {
    const gpa = testing.allocator;
    const bytes = @embedFile("testdata/vp8/altref.webm");
    // What each shown frame is, decoded directly.
    var want: std.ArrayList([]u32) = .empty;
    defer {
        for (want.items) |f| gpa.free(f);
        want.deinit(gpa);
    }
    var times: std.ArrayList(i64) = .empty;
    defer times.deinit(gpa);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    {
        var d: vp8.Decoder = .{ .gpa = gpa, .max_pixels = 1 << 20 };
        defer d.deinit();
        for (v.packets) |pk| {
            const f = (try d.decodeFrame(pk.data)) orelse continue;
            const px = try gpa.alloc(u32, @as(usize, v.width) * v.height);
            errdefer gpa.free(px);
            vp8.toRgbInto(f, px, v.width, v.height);
            try want.append(gpa, px);
            try times.append(gpa, pk.pts_ns - v.packets[0].pts_ns);
        }
    }
    try testing.expectEqual(@as(usize, 25), v.packetCount());
    try testing.expectEqual(@as(usize, 24), want.items.len);
    try testing.expectEqualSlices(u32, want.items[0], v.poster.pixels);
    var p = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer p.deinit();
    p.play(0);
    for (want.items, times.items) |f, t| {
        const shown = p.update(t);
        try testing.expectEqualSlices(u32, f, shown.image.pixels);
    }
    try testing.expectEqual(@as(u64, 0), p.dropped);
    // A seek into the middle: decoded from the key frame, the same picture.
    p.seek(times.items[13], 1_000_000_000);
    try testing.expectEqualSlices(u32, want.items[13], p.update(1_000_000_000).image.pixels);
}

test "#986: a VP9 video plays: superframes' hidden alt-refs never shown, each frame at its time, a seek the same" {
    const gpa = testing.allocator;
    const bytes = @embedFile("testdata/vp9/altref.webm");
    var want: std.ArrayList([]u32) = .empty;
    defer {
        for (want.items) |f| gpa.free(f);
        want.deinit(gpa);
    }
    var times: std.ArrayList(i64) = .empty;
    defer times.deinit(gpa);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    try testing.expectEqual(Codec.vp9, v.tracks[v.video_track].codec);
    {
        var d: vp9.Decoder = .init(gpa, 1 << 20);
        defer d.deinit();
        for (v.packets) |pk| {
            var buf: [vp9.max_frames][]const u8 = undefined;
            const px = try gpa.alloc(u32, @as(usize, v.width) * v.height);
            errdefer gpa.free(px);
            var shown = false;
            for (try vp9.frames(pk.data, &buf)) |fr| if (try d.decode(fr)) |pic| {
                vp9.toRgbInto(pic, px, v.width, v.height);
                shown = true;
            };
            if (!shown) {
                gpa.free(px);
                continue;
            }
            try want.append(gpa, px);
            try times.append(gpa, pk.pts_ns - v.packets[0].pts_ns);
        }
    }
    try testing.expectEqual(@as(usize, 20), want.items.len);
    try testing.expectEqualSlices(u32, want.items[0], v.poster.pixels);
    var p = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer p.deinit();
    p.play(0);
    for (want.items, times.items) |f, t| {
        const shown = p.update(t);
        try testing.expectEqualSlices(u32, f, shown.image.pixels);
    }
    try testing.expectEqual(@as(u64, 0), p.dropped);
    p.seek(times.items[13], 1_000_000_000);
    try testing.expectEqualSlices(u32, want.items[13], p.update(1_000_000_000).image.pixels);
}

test "#987: an AV1 video in MP4 plays: av1C's sequence header, ffmpeg's frames, each at its time, a seek the same" {
    const gpa = testing.allocator;
    // ffmpeg -f framemd5 of testdata/mp4/av1.mp4 (libdav1d).
    const sums = [_][]const u8{ "508334cbf5299f437e3f423f3c905e1a", "128e0fb6b93a21abc530eabbda9dc8e4", "bca1b632b43cb8f26f99d16ae7191493", "aed2d3f28135a9abdb59aef73d1b669b", "3ad1e7e559368015fae62a9d5c710540", "3ad1e7e559368015fae62a9d5c710540", "5e88b62bc14bfb07a835721de8c4faa8", "b9f95f59268e562444a7dfc7331e7007", "604b361e9e4a479c54e2b9a81bacac1f", "05606a06fa5bfc82c9a01146e39ec9b2" };
    var v = try Video.open(gpa, @embedFile("testdata/mp4/av1.mp4"), .{});
    defer v.deinit();
    try testing.expectEqual(Codec.av1, v.tracks[v.video_track].codec);
    var want: std.ArrayList([]u32) = .empty;
    defer {
        for (want.items) |f| gpa.free(f);
        want.deinit(gpa);
    }
    var times: std.ArrayList(i64) = .empty;
    defer times.deinit(gpa);
    {
        var d: av1.stream.Decoder = .init(gpa, 1 << 20);
        defer d.deinit();
        try d.configure(v.tracks[v.video_track].config[4..]);
        for (v.packets) |pk| {
            const pic = (try d.decode(pk.data)) orelse continue;
            try testing.expectEqualStrings(sums[want.items.len], &av1.stream.md5Of(pic));
            const px = try gpa.alloc(u32, @as(usize, v.width) * v.height);
            errdefer gpa.free(px);
            av1.toPixelsInto(pic, .of(pic), px, v.width, v.height);
            try want.append(gpa, px);
            try times.append(gpa, pk.pts_ns - v.packets[0].pts_ns);
        }
    }
    try testing.expectEqual(sums.len, want.items.len);
    try testing.expectEqualSlices(u32, want.items[0], v.poster.pixels);
    var p = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer p.deinit();
    p.play(0);
    for (want.items, times.items) |f, t| try testing.expectEqualSlices(u32, f, p.update(t).image.pixels);
    try testing.expectEqual(@as(u64, 0), p.dropped);
    p.seek(times.items[6], 1_000_000_000);
    try testing.expectEqualSlices(u32, want.items[6], p.update(1_000_000_000).image.pixels);
}

test "#988: an H.264 video in MP4 plays: avcC's sets, B-frames given in time order, ffmpeg's frames, seeks the same" {
    const gpa = testing.allocator;
    const sums_file = @embedFile("testdata/h264/h264_mp4.md5");
    var v = try Video.open(gpa, @embedFile("testdata/h264/h264.mp4"), .{});
    defer v.deinit();
    try testing.expectEqual(Codec.h264, v.tracks[v.video_track].codec);
    var want: std.ArrayList([]u32) = .empty;
    defer {
        for (want.items) |f| gpa.free(f);
        want.deinit(gpa);
    }
    var times: std.ArrayList(i64) = .empty;
    defer times.deinit(gpa);
    {
        var lines = std.mem.tokenizeScalar(u8, sums_file, '\n');
        var d = try h264.Decoder.init(gpa, 1 << 20);
        defer d.deinit();
        try d.configure(v.tracks[v.video_track].config);
        for (v.packets, 0..) |pk, i| {
            try d.decode(pk.data, pk.pts_ns);
            try d.endPicture();
            if (i + 1 == v.packets.len) try d.flush();
            while (d.next()) |f| {
                var line = lines.next().?;
                while (line[0] == '#') line = lines.next().?;
                try testing.expectEqualStrings(std.mem.trim(u8, line[std.mem.lastIndexOfScalar(u8, line, ',').? + 1 ..], " "), &h264.md5Of(f));
                const px = try gpa.alloc(u32, @as(usize, v.width) * v.height);
                errdefer gpa.free(px);
                f.toRgbInto(px, v.width, v.height);
                try want.append(gpa, px);
                try times.append(gpa, f.pts - v.packets[0].pts_ns);
            }
        }
        try testing.expect(lines.next() == null);
    }
    try testing.expectEqual(@as(usize, 10), want.items.len);
    for (times.items[1..], times.items[0 .. times.items.len - 1]) |a, b| try testing.expect(a > b);
    try testing.expectEqualSlices(u32, want.items[0], v.poster.pixels);
    try testing.expectEqual(times.items[9] + 40 * std.time.ns_per_ms, v.duration_ns);
    var p = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer p.deinit();
    p.play(0);
    for (want.items, times.items) |f, t| try testing.expectEqualSlices(u32, f, p.update(t).image.pixels);
    try testing.expectEqual(@as(u64, 0), p.dropped);
    try testing.expect(p.update(times.items[9] + 100 * std.time.ns_per_ms).image == &p.shown);
    // A seek to a B-frame's time: held by the decoder past the packets at or before it, then given.
    for ([_]usize{ 6, 2, 8, 0 }) |k| {
        p.seek(times.items[k], 1_000_000_000);
        try testing.expectEqualSlices(u32, want.items[k], p.update(1_000_000_000).image.pixels);
    }
}

test "#989: an HEVC video in MP4 plays: hvcC's sets, B-frames given in time order, ffmpeg's frames, seeks the same" {
    const gpa = testing.allocator;
    const sums_file = @embedFile("testdata/hevc/hevc_mp4.md5");
    var v = try Video.open(gpa, @embedFile("testdata/hevc/hevc.mp4"), .{});
    defer v.deinit();
    try testing.expectEqual(Codec.hevc, v.tracks[v.video_track].codec);
    var want: std.ArrayList([]u32) = .empty;
    defer {
        for (want.items) |f| gpa.free(f);
        want.deinit(gpa);
    }
    var times: std.ArrayList(i64) = .empty;
    defer times.deinit(gpa);
    {
        var lines = std.mem.tokenizeScalar(u8, sums_file, '\n');
        var d = try hevc.Decoder.init(gpa, 1 << 20);
        defer d.deinit();
        try d.configure(v.tracks[v.video_track].config);
        for (v.packets, 0..) |pk, i| {
            try d.decode(pk.data, pk.pts_ns);
            try d.endPicture();
            if (i + 1 == v.packets.len) try d.flush();
            while (d.next()) |f| {
                var line = lines.next().?;
                while (line[0] == '#') line = lines.next().?;
                try testing.expectEqualStrings(std.mem.trim(u8, line[std.mem.lastIndexOfScalar(u8, line, ',').? + 1 ..], " "), &hevc.md5Of(f));
                const px = try gpa.alloc(u32, @as(usize, v.width) * v.height);
                errdefer gpa.free(px);
                f.toRgbInto(px, v.width, v.height);
                try want.append(gpa, px);
                try times.append(gpa, f.pts - v.packets[0].pts_ns);
            }
        }
        try testing.expect(lines.next() == null);
    }
    try testing.expectEqual(@as(usize, 10), want.items.len);
    for (times.items[1..], times.items[0 .. times.items.len - 1]) |a, b| try testing.expect(a > b);
    try testing.expectEqualSlices(u32, want.items[0], v.poster.pixels);
    try testing.expectEqual(times.items[9] + 40 * std.time.ns_per_ms, v.duration_ns);
    var p = try Player.init(gpa, &v, .{ .max_frames = 3 });
    defer p.deinit();
    p.play(0);
    for (want.items, times.items) |f, t| try testing.expectEqualSlices(u32, f, p.update(t).image.pixels);
    try testing.expectEqual(@as(u64, 0), p.dropped);
    try testing.expect(p.update(times.items[9] + 100 * std.time.ns_per_ms).image == &p.shown);
    // A seek to a B-frame's time: held by the decoder past the packets at or before it, then given.
    for ([_]usize{ 6, 2, 8, 0 }) |k| {
        p.seek(times.items[k], 1_000_000_000);
        try testing.expectEqualSlices(u32, want.items[k], p.update(1_000_000_000).image.pixels);
    }
}

test "review of #1092: a superframe's shown frame is the one shown, even when a hidden frame after it reuses its buffer" {
    const gpa = testing.allocator;
    var dm = try mkv.parse(gpa, @embedFile("testdata/vp9/motion.webm"), .{});
    defer dm.deinit(gpa);
    const key = dm.packets[0].data;
    // The first inter frame (shown, profile 0, not error resilient) refreshing no slot: refresh_frame_flags is
    // bits 10 to 17, so its buffer is free again once it's decoded.
    var inter = try gpa.dupe(u8, dm.packets[1].data);
    defer gpa.free(inter);
    inter[1] &= 0xc0;
    inter[2] &= 0x3f;
    // The key frame again, hidden (show_frame is bit 6): it takes the first free buffer, the inter frame's.
    var hidden = try gpa.dupe(u8, key);
    defer gpa.free(hidden);
    hidden[0] &= ~@as(u8, 0x02);
    // The two in one superframe (Annex B): the frames, then an index of 4-byte sizes between markers.
    var sf: std.ArrayList(u8) = .empty;
    defer sf.deinit(gpa);
    const marker: u8 = 0xc0 | (3 << 3) | 1;
    try sf.appendSlice(gpa, inter);
    try sf.appendSlice(gpa, hidden);
    try sf.append(gpa, marker);
    for ([_]usize{ inter.len, hidden.len }) |n| {
        var le: [4]u8 = undefined;
        std.mem.writeInt(u32, &le, @intCast(n), .little);
        try sf.appendSlice(gpa, &le);
    }
    try sf.append(gpa, marker);
    // What the inter frame looks like, decoded alone and made pixels at once.
    const w = 64;
    const h = 48;
    var want: [w * h]u32 = undefined;
    {
        var d: vp9.Decoder = .init(gpa, 1 << 20);
        defer d.deinit();
        _ = try d.decode(key);
        vp9.toRgbInto((try d.decode(inter)).?, &want, w, h);
    }
    var got: [w * h]u32 = undefined;
    var d: Decoder = try .of(gpa, .vp9, 1024, 1024, "");
    defer d.deinit();
    _ = try d.decode(.{ .pts_ns = 0, .keyframe = true, .data = key }, false, null, &got, w, h);
    try testing.expect(try d.decode(.{ .pts_ns = 1, .keyframe = false, .data = sf.items }, false, null, &got, w, h) != null);
    try testing.expectEqualSlices(u32, &want, &got);
}

test "review of #982: played again it ends again; a seek's failures count; failing waits for the frames queued" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 4, 4);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{});
    defer p.deinit();
    p.play(0);
    _ = p.update(1000 * ms);
    try testing.expectEqual(Player.State.ended, p.state);
    p.play(2000 * ms);
    try testing.expectEqual(Player.State.ready, p.state);
    p.pause(2050 * ms);
    p.play(3000 * ms); // a pause in the replay doesn't start it over
    try testing.expectEqual(@as(u8, 1), red(p.update(3000 * ms).image));
    _ = p.update(9000 * ms);
    try testing.expectEqual(Player.State.ended, p.state);
    try testing.expectEqual(v.duration_ns, p.clock.at(99_000 * ms));

    // Keyframes at 0 and 80 ms, the one at 40 ms broken: a seek back onto it shows black, not 80 ms's picture.
    const broken = try test_video.encode(gpa, 2, 2, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 10, 0, 0 } },
        .{ .pts_ms = 40, .keyframe = true, .data = &.{ 1, 2 } },
        .{ .pts_ms = 80, .keyframe = true, .data = &.{ 30, 0, 0 } },
    });
    defer gpa.free(broken);
    var bv = try Video.open(gpa, broken, .{});
    defer bv.deinit();
    var bp = try Player.init(gpa, &bv, .{});
    defer bp.deinit();
    bp.seek(80 * ms, 0);
    try testing.expectEqual(@as(u8, 30), red(bp.update(0).image));
    bp.seek(40 * ms, 0);
    try testing.expectEqual(@as(u32, 0xFF000000), bp.shown.pixels[0]);
    try testing.expectEqual(@as(i64, 40 * ms), bp.shown_pts);

    // Deltas only, all at 0 ms: the seek at init counts them and fails.
    const deltas = try test_video.encode(gpa, 2, 2, &.{
        .{ .pts_ms = 0, .keyframe = false, .data = &.{ 1, 1, 1 } },
        .{ .pts_ms = 0, .keyframe = false, .data = &.{ 1, 1, 1 } },
        .{ .pts_ms = 0, .keyframe = false, .data = &.{ 1, 1, 1 } },
    });
    defer gpa.free(deltas);
    var dv = try Video.open(gpa, deltas, .{});
    defer dv.deinit();
    var dp = try Player.init(gpa, &dv, .{ .max_failures = 2 });
    defer dp.deinit();
    _ = dp.update(0);
    try testing.expectEqual(Player.State.failed, dp.state);

    // Pictures at 0 and 40 ms, then two broken: the 40 ms frame still shows, then it fails with no deadline.
    const tail = try test_video.encode(gpa, 2, 2, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 1, 0, 0 } },
        .{ .pts_ms = 40, .keyframe = true, .data = &.{ 2, 0, 0 } },
        .{ .pts_ms = 80, .keyframe = false, .data = &.{1} },
        .{ .pts_ms = 120, .keyframe = false, .data = &.{1} },
    });
    defer gpa.free(tail);
    var tv = try Video.open(gpa, tail, .{});
    defer tv.deinit();
    var tp = try Player.init(gpa, &tv, .{ .max_failures = 2 });
    defer tp.deinit();
    tp.play(0);
    const first = tp.update(0);
    try testing.expectEqual(Player.State.ready, tp.state);
    try testing.expectEqual(@as(?i64, 40 * ms), first.next_wall_ns);
    const second = tp.update(50 * ms);
    try testing.expectEqual(@as(u8, 2), red(second.image));
    try testing.expectEqual(Player.State.failed, tp.state);
    try testing.expectEqual(@as(?i64, null), second.next_wall_ns);
    // Review of #1083: failed, the clock stops where the picture did.
    try testing.expect(!tp.clock.playing);
    try testing.expectEqual(tp.clock.at(50 * ms), tp.clock.at(10_000 * ms));
}

test "review of #1083: a seek far from its keyframe decodes in steps of the budget, the clock held at it" {
    const bytes = try testVideo(testing.allocator, 400, 400);
    defer testing.allocator.free(bytes);
    var v = try Video.open(testing.allocator, bytes, .{});
    defer v.deinit();
    var p = try Player.init(testing.allocator, &v, .{ .max_decodes = 32 });
    defer p.deinit();
    p.play(0);
    var before = p.decodes;
    p.seek(250 * 40 * ms, 0); // frame 250: 251 packets from the keyframe
    try testing.expect(p.decodes - before <= 32);
    var wall: i64 = 0;
    var steps: usize = 0;
    while (p.seeking != null) : (steps += 1) {
        try testing.expect(steps < 20);
        wall += 16 * ms;
        before = p.decodes;
        const s = p.update(wall);
        try testing.expect(p.decodes - before <= 32);
        if (p.seeking != null) {
            try testing.expectEqual(@as(?i64, wall), s.next_wall_ns); // a frame at once till it's done
            try testing.expectEqual(@as(i64, 250 * 40 * ms), p.clock.at(wall));
        }
    }
    try testing.expectEqual(@as(u8, 250), red(&p.shown));
    try testing.expectEqual(@as(i64, 250 * 40 * ms), p.clock.at(wall));
    // Playing on from there.
    _ = p.update(wall + 45 * ms);
    try testing.expectEqual(@as(u8, 251), red(&p.shown));
}

test "review of #1083: a text track's cues timed from the video's first frame, as the player's clock is" {
    var v = try Video.open(testing.allocator, @embedFile("testdata/mkv/vtt_offset.webm"), .{});
    defer v.deinit();
    const track = for (v.tracks, 0..) |t, k| {
        if (t.codec == .webvtt) break k;
    } else return error.TestUnexpectedResult;
    var t = try v.subtitles(testing.allocator, track, .{});
    defer t.deinit();
    try testing.expectEqual(@as(i64, 100 * ms), t.cues[0].start_ns);
    try testing.expectEqual(@as(i64, 500 * ms), t.cues[0].end_ns);
}

test "review of #1083: S_TEXT/WEBVTT and D_WEBVTT/SUBTITLES told apart" {
    try testing.expectEqual(Codec.webvtt_text, Codec.ofMatroska("S_TEXT/WEBVTT"));
    try testing.expectEqual(Codec.webvtt, Codec.ofMatroska("D_WEBVTT/SUBTITLES"));
}

test "review of #1083: a seek that fails stops the clock too" {
    const gpa = testing.allocator;
    const bytes = try test_video.encode(gpa, 2, 2, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 1, 0, 0 } },
        .{ .pts_ms = 40, .keyframe = false, .data = &.{1} },
        .{ .pts_ms = 80, .keyframe = false, .data = &.{1} },
        .{ .pts_ms = 120, .keyframe = false, .data = &.{1} },
    });
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{ .max_failures = 2 });
    defer p.deinit();
    p.play(0);
    p.seek(120 * ms, 0);
    try testing.expectEqual(Player.State.failed, p.state);
    try testing.expect(!p.clock.playing);
}

test "review of #1083: catching up after a stall starts from the latest keyframe, and decodes a bounded amount a call" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 1000, 10); // 40 s, a keyframe every 400 ms
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{});
    defer p.deinit();
    p.play(0);
    _ = p.update(0);
    const before = p.decodes;
    // 20 s on in one step: frame 500, a keyframe, not the 500 before it.
    const s = p.update(20_000 * ms);
    try testing.expectEqual(@as(u8, 500 % 256), red(s.image));
    try testing.expect(p.decodes - before <= p.opts.max_decodes);
    // No keyframe to jump to (every frame a delta of one keyframe): each call decodes at most max_decodes.
    const long = try testVideo(gpa, 400, 1000);
    defer gpa.free(long);
    var lv = try Video.open(gpa, long, .{});
    defer lv.deinit();
    var lp = try Player.init(gpa, &lv, .{ .max_decodes = 16 });
    defer lp.deinit();
    lp.play(0);
    _ = lp.update(0);
    const was = lp.decodes;
    _ = lp.update(10_000 * ms);
    try testing.expect(lp.decodes - was <= 16);
    // Called again it gets on: in time, at the frame due.
    var calls: usize = 0;
    while (lp.shown_pts < 250 * 40 * ms and calls < 100) : (calls += 1) _ = lp.update(10_000 * ms);
    try testing.expectEqual(@as(i64, 250 * 40 * ms), lp.shown_pts);
}

test "review of #982: a seek before the first keyframe shows black, the keyframe at its own time" {
    const gpa = testing.allocator;
    // A delta at 0 ms (nothing to apply it to), the keyframe at 40, a delta at 80.
    const packets = [_]test_video.Packet{
        .{ .pts_ms = 0, .keyframe = false, .data = &.{ 1, 0, 0 } },
        .{ .pts_ms = 40, .keyframe = true, .data = &.{ 50, 0, 0 } },
        .{ .pts_ms = 80, .keyframe = false, .data = &.{ 1, 0, 0 } },
    };
    const bytes = try test_video.encode(gpa, 4, 3, &packets);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    var p = try Player.init(gpa, &v, .{});
    defer p.deinit();
    p.seek(0, 0);
    try testing.expectEqual(@as(u8, 0), red(p.update(0).image));
    p.play(0);
    try testing.expectEqual(@as(u8, 50), red(p.update(40 * ms).image));
    try testing.expectEqual(@as(u8, 51), red(p.update(80 * ms).image));
}

test "review of #982: packet times near either end of an i64 never overflow" {
    const gpa = testing.allocator;
    const bytes = try testVideo(gpa, 4, 2);
    defer gpa.free(bytes);
    var v = try Video.open(gpa, bytes, .{});
    defer v.deinit();
    // A Matroska file's times can be anywhere in an i64.
    v.packets[0].pts_ns = std.math.minInt(i64);
    v.packets[1].pts_ns = std.math.maxInt(i64);
    v.packets[2].pts_ns = 0;
    v.packets[3].pts_ns = std.math.maxInt(i64);
    v.duration_ns = durationOf(v.packets);
    var p = try Player.init(gpa, &v, .{});
    defer p.deinit();
    p.play(0);
    _ = p.update(0);
    _ = p.update(std.math.maxInt(i64));
    p.seek(std.math.maxInt(i64), 0);
    _ = p.update(1);
    p.seek(0, 5);
    _ = p.update(std.math.maxInt(i64));
}

test "#985 security review: packets with no picture are bounded as failures; a key frame bigger than the track refused" {
    const gpa = testing.allocator;
    var v = try Video.open(gpa, @embedFile("testdata/vp8/altref.webm"), .{});
    defer v.deinit();
    // The hidden altref again and again after the key frame: playback gives up rather than decode them all.
    const hidden = v.packets[1].data;
    for (v.packets[2..]) |*pk| pk.data = hidden;
    var p = try Player.init(gpa, &v, .{ .max_failures = 4 });
    defer p.deinit();
    p.play(0);
    _ = p.update(v.duration_ns);
    try testing.expectEqual(Player.State.failed, p.state);
    try testing.expect(p.next <= 2 + 4);
    // A key frame of 70 × 46 in a 64 × 48 track: not decoded, black.
    var w = try Video.open(gpa, @embedFile("testdata/vp8/motion.webm"), .{});
    defer w.deinit();
    var odd = try mkv.parse(gpa, @embedFile("testdata/vp8/odd.webm"), .{});
    defer odd.deinit(gpa);
    w.packets[0].data = odd.packets[0].data;
    var q = try Player.init(gpa, &w, .{});
    defer q.deinit();
    q.seek(0, 0);
    try testing.expectEqual(@as(u32, 0xff000000), q.update(0).image.pixels[0]);
}

test "#983: an MP4's tracks named; a VP8 track in MP4 plays as its WebM does" {
    const gpa = testing.allocator;
    try testing.expectEqual(Codec.h264, Codec.ofMp4("avc1".*));
    try testing.expectEqual(Codec.hevc, Codec.ofMp4("hev1".*));
    try testing.expectEqual(Codec.av1, Codec.ofMp4("av01".*));
    try testing.expectEqual(Codec.vp9, Codec.ofMp4("vp09".*));
    try testing.expectEqual(Codec.aac, Codec.ofMp4("mp4a".*));
    try testing.expectEqual(Codec.opus, Codec.ofMp4("Opus".*));
    try testing.expectEqual(Codec.other, Codec.ofMp4("mp4v".*));
    try testing.expectError(error.Unsupported, Video.open(gpa, @embedFile("testdata/mp4/rot.mov"), .{}));
    // altref.webm's packets as an MP4's samples (VP8 in ISOBMFF is `vp08`; ffmpeg won't write it).
    var webm = try Video.open(gpa, @embedFile("testdata/vp8/altref.webm"), .{});
    defer webm.deinit();
    const samples = try gpa.alloc(test_mp4.Sample, webm.packets.len);
    defer gpa.free(samples);
    for (samples, webm.packets, 0..) |*s, pk, i| {
        const next = if (i + 1 < webm.packets.len) webm.packets[i + 1].pts_ns else pk.pts_ns + 40 * std.time.ns_per_ms;
        s.* = .{ .data = pk.data, .duration = @intCast(@divTrunc(next - pk.pts_ns, std.time.ns_per_ms)), .key = pk.keyframe };
    }
    const file = try test_mp4.write(gpa, &.{.{ .samples = samples, .width = @intCast(webm.width), .height = @intCast(webm.height), .per_chunk = 5 }}, .{});
    defer gpa.free(file);
    var v = try Video.open(gpa, file, .{});
    defer v.deinit();
    try testing.expectEqual(Codec.vp8, v.tracks[v.video_track].codec);
    try testing.expectEqual(webm.packets.len, v.packets.len);
    try testing.expectEqualSlices(u32, webm.poster.pixels, v.poster.pixels);
    var a = try Player.init(gpa, &webm, .{});
    defer a.deinit();
    var b = try Player.init(gpa, &v, .{});
    defer b.deinit();
    a.play(0);
    b.play(0);
    var t: i64 = 0;
    while (t < webm.duration_ns) : (t += 20 * std.time.ns_per_ms) {
        try testing.expectEqualSlices(u32, a.update(t).image.pixels, b.update(t).image.pixels);
    }
}

test "#995: a Matroska text track's cues through the video; other tracks Unsupported" {
    const gpa = testing.allocator;
    inline for (.{ .{ "srt.mkv", "Hello <i>there</i>" }, .{ "vtt.webm", "Hello" } }) |c| {
        var v = try Video.open(gpa, @embedFile("testdata/mkv/" ++ c[0]), .{});
        defer v.deinit();
        const text_track = for (v.tracks, 0..) |t, i| {
            if (t.kind == .subtitle) break i;
        } else unreachable;
        var t = try v.subtitles(gpa, text_track, .{});
        defer t.deinit();
        try testing.expectEqual(2, t.cues.len);
        try testing.expectEqualStrings(c[1], t.cues[0].text);
        try testing.expectEqual(100 * std.time.ns_per_ms, t.cues[0].start_ns);
        try testing.expectEqual(500 * std.time.ns_per_ms, t.cues[0].end_ns);
        try testing.expectError(error.Unsupported, v.subtitles(gpa, v.video_track, .{}));
        try testing.expectError(error.Unsupported, v.subtitles(gpa, 99, .{}));
        try testing.expectError(error.TooLarge, v.subtitles(gpa, text_track, .{ .max_cues = 1 }));
    }
}

test "#993: a video's sound: its Opus decoded beside the picture; a video without one none" {
    inline for (.{ "mkv/vp8_opus.webm", "mp4/vp9_opus.mp4" }) |name| {
        var v = try Video.open(testing.allocator, @embedFile("testdata/" ++ name), .{});
        defer v.deinit();
        const s = (try v.sound(testing.allocator)).?;
        defer testing.allocator.free(s.pcm.samples);
        try testing.expectEqual(@as(u32, 48000), s.pcm.rate);
        try testing.expect(s.pcm.frames() > 0);
        try testing.expectEqual(@as(i64, 0) -| v.packet(0).pts_ns, s.start_ns);
    }
    const bytes = try test_video.encode(testing.allocator, 4, 3, &.{.{ .pts_ms = 0, .keyframe = true, .data = &.{ 1, 2, 3 } }});
    defer testing.allocator.free(bytes);
    var v = try Video.open(testing.allocator, bytes, .{});
    defer v.deinit();
    try testing.expectEqual(@as(?Sound, null), try v.sound(testing.allocator));
}

test "review of #1109: a sound whose blocks start after the picture's starts as late on the player's clock" {
    var v = try Video.open(testing.allocator, @embedFile("testdata/mkv/late_sound.webm"), .{});
    defer v.deinit();
    const s = (try v.sound(testing.allocator)).?;
    defer testing.allocator.free(s.pcm.samples);
    // Its first block at 0.5 s less Opus's 6.5 ms codec delay; the picture's at 0.
    try testing.expectEqual(@as(i64, 0), v.packet(0).pts_ns);
    try testing.expect(s.start_ns > 480 * std.time.ns_per_ms and s.start_ns < 510 * std.time.ns_per_ms);
}

test "#993: a clock steered by a master: drawn an eighth of the way each call, past 250 ms taken at once, paused not" {
    var c: Clock = .{};
    c.play(0);
    const ms_ = std.time.ns_per_ms;
    c.steer(1080 * ms_, 1000 * ms_); // the master is 80 ms ahead
    try testing.expectEqual(@as(i64, 1010 * ms_), c.at(1000 * ms_));
    c.steer(1000 * ms_ - 200 * ms_, 1000 * ms_); // 210 behind: drawn back
    try testing.expectEqual(@as(i64, 1010 * ms_ - 210 * ms_ / 8), c.at(1000 * ms_));
    c.steer(5000 * ms_, 1000 * ms_); // a jump: taken
    try testing.expectEqual(@as(i64, 5000 * ms_), c.at(1000 * ms_));
    c.steer(-7, 1000 * ms_); // never before 0
    try testing.expectEqual(@as(i64, 0), c.at(1000 * ms_));
    c.pause(1000 * ms_);
    c.steer(3000 * ms_, 1000 * ms_);
    try testing.expectEqual(@as(i64, 0), c.at(2000 * ms_));
    var h: Clock = .{};
    h.play(0);
    h.steer(std.math.maxInt(i64), std.math.minInt(i64)); // hostile: no overflow
}

test "#993: a player steered by the sound: drawn toward it, a jump a seek; paused or ended nothing" {
    const bytes = try testVideo(testing.allocator, 100, 10); // 4 s
    defer testing.allocator.free(bytes);
    var v = try Video.open(testing.allocator, bytes, .{});
    defer v.deinit();
    var p = try Player.init(testing.allocator, &v, .{});
    defer p.deinit();
    const ms_ = std.time.ns_per_ms;
    p.play(0);
    _ = p.update(0);
    p.steer(80 * ms_, 0);
    try testing.expectEqual(@as(i64, 10 * ms_), p.clock.at(0));
    p.steer(2000 * ms_, 0); // the sound far on: a seek there
    try testing.expectEqual(@as(i64, 2000 * ms_), p.clock.at(0));
    try testing.expectEqual(@as(u8, 50), red(p.update(0).image));
    p.pause(0);
    p.steer(3000 * ms_, 0);
    try testing.expectEqual(@as(i64, 2000 * ms_), p.clock.at(0));
}

test "review of #1109: a seek still decoding isn't started over by the sound's correction" {
    const bytes = try testVideo(testing.allocator, 100, 10); // 4 s, a keyframe each 10 frames
    defer testing.allocator.free(bytes);
    var v = try Video.open(testing.allocator, bytes, .{});
    defer v.deinit();
    var p = try Player.init(testing.allocator, &v, .{ .max_decodes = 1 });
    defer p.deinit();
    const ms_ = std.time.ns_per_ms;
    p.play(0);
    _ = p.update(0);
    p.seek(2360 * ms_, 0);
    try testing.expect(p.seekPending());
    p.steer(3000 * ms_, 0);
    try testing.expectEqual(@as(i64, 2360 * ms_), p.clock.at(0));
    try testing.expect(p.seekPending());
}
