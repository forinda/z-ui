// SPDX-License-Identifier: MIT

//! Opus files to samples (part of #990): Ogg Opus (RFC 7845), Opus in WebM or Matroska (`A_OPUS`, its
//! CodecPrivate the same OpusHead) and in MP4 (`Opus`, its `dOps` box, "Encapsulation of Opus in ISO Base
//! Media File Format"), decoded whole at 48 kHz into a `wav.Pcm`, what `zui.audio` plays. The header's
//! channel mapping family 0 (mono, stereo) or 1 (up to 8 channels, the Vorbis order: several streams, the
//! first `coupled` of them stereo, RFC 7845 §5.1.1); its pre-skip dropped, its output gain applied, the end
//! trimmed to the last page's granule. A packet that doesn't parse is concealed as long as the one before.
//!
//! Specification: RFC 7845, https://www.rfc-editor.org/rfc/rfc7845; RFC 6716 Appendix B (self-delimited
//! packets); https://opus-codec.org/docs/opus_in_isobmff.html.

const std = @import("std");
const opus = @import("opus.zig");
const packet = @import("packet.zig");
const wav = @import("../wav.zig");
const ogg = @import("../ogg.zig");
const mkv = @import("../mkv.zig");
const mp4 = @import("../mp4.zig");

pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// The most channels a header may map (family 1: 8).
pub const max_channels = 8;

/// An identification header's fields (RFC 7845 §5.1).
pub const Head = struct {
    channels: u8,
    pre_skip: u16,
    /// Output gain, dB in Q7.8.
    gain_q8: i16,
    family: u8,
    streams: u8,
    coupled: u8,
    /// Each output channel's decoded channel: below 2 × `coupled` a coupled stream's left or right, else a
    /// mono stream's after them; 255 silence.
    mapping: [max_channels]u8,
};

/// RFC 7845 §5.1's `OpusHead`: version 0.x, family 0 (1 or 2 channels) or 1 (1 to 8); family 255 and
/// others `Unsupported`, as the RFC lets a decoder refuse them.
pub fn parseHead(p: []const u8) Error!Head {
    if (p.len < 19 or !std.mem.eql(u8, p[0..8], "OpusHead")) return error.Malformed;
    if (p[8] >> 4 != 0) return error.Unsupported; // a later major version
    const channels = p[9];
    const family = p[18];
    var h: Head = .{
        .channels = channels,
        .pre_skip = std.mem.readInt(u16, p[10..12], .little),
        .gain_q8 = std.mem.readInt(i16, p[16..18], .little),
        .family = family,
        .streams = 1,
        .coupled = 0,
        .mapping = @splat(255),
    };
    switch (family) {
        0 => {
            if (channels == 0 or channels > 2) return error.Malformed;
            h.coupled = channels - 1;
            for (0..channels) |c| h.mapping[c] = @intCast(c);
        },
        1 => {
            if (channels == 0 or channels > max_channels) return error.Malformed;
            if (p.len < 21 + @as(usize, channels)) return error.Malformed;
            try table(&h, p[19], p[20], p[21..][0..channels]);
        },
        else => return error.Unsupported,
    }
    return h;
}

/// The stream counts and mapping table, checked: N at least 1, M at most N, N + M at most 255, every entry
/// a decoded channel or 255.
fn table(h: *Head, n: u8, m: u8, map: []const u8) Error!void {
    if (n == 0 or m > n or @as(u16, n) + m > 255) return error.Malformed;
    h.streams = n;
    h.coupled = m;
    for (map, 0..) |v, c| {
        if (v != 255 and v >= @as(u16, n) + m) return error.Malformed;
        h.mapping[c] = v;
    }
}

/// MP4's `dOps` body: the same fields big-endian, its version 0.
fn parseDops(p: []const u8) Error!Head {
    if (p.len < 11 or p[0] != 0) return error.Malformed;
    const channels = p[1];
    var h: Head = .{
        .channels = channels,
        .pre_skip = std.mem.readInt(u16, p[2..4], .big),
        .gain_q8 = std.mem.readInt(i16, p[8..10], .big),
        .family = p[10],
        .streams = 1,
        .coupled = 0,
        .mapping = @splat(255),
    };
    switch (h.family) {
        0 => {
            if (channels == 0 or channels > 2) return error.Malformed;
            h.coupled = channels - 1;
            for (0..channels) |c| h.mapping[c] = @intCast(c);
        },
        1 => {
            if (channels == 0 or channels > max_channels or p.len < 13 + @as(usize, channels)) return error.Malformed;
            try table(&h, p[11], p[12], p[13..][0..channels]);
        },
        else => return error.Unsupported,
    }
    return h;
}

/// A multistream decoder (RFC 7845 §5.1.1, `opus_multistream_decoder`): a decoder for each stream the mapping
/// uses (so at most `max_channels`), the others' packets stepped over. Its decoders and their samples are on
/// the heap (about 30 KB and 45 KB a stream); `deinit` frees them.
pub const Streams = struct {
    head: Head,
    decoders: []opus.Decoder,
    /// Each decoder's samples of the packet last decoded or concealed.
    tmp: [][opus.max_packet_samples * 2]f32,
    /// A stream's decoder, or none: not mapped to a channel.
    slot: [255]?u8 = @splat(null),
    /// The last packet's length, what a damaged one is concealed as.
    last: usize = 960,

    pub fn init(gpa: std.mem.Allocator, head: Head) Error!Streams {
        var slot: [255]?u8 = @splat(null);
        var widths: [max_channels]usize = undefined;
        var used: usize = 0;
        for (head.mapping[0..head.channels]) |v| {
            if (v == 255) continue;
            const stream = streamOf(head, v);
            if (slot[stream] == null) {
                slot[stream] = @intCast(used);
                widths[used] = if (stream < head.coupled) 2 else 1;
                used += 1;
            }
        }
        const decoders = try gpa.alloc(opus.Decoder, used);
        errdefer gpa.free(decoders);
        for (decoders, widths[0..used]) |*d, w| d.* = opus.Decoder.init(w);
        const tmp = try gpa.alloc([opus.max_packet_samples * 2]f32, used);
        return .{ .head = head, .decoders = decoders, .tmp = tmp, .slot = slot };
    }

    /// Every decoder started over (a seek, #1100): what came before no longer predicts what follows.
    pub fn reset(s: *Streams) void {
        for (s.decoders) |*d| d.* = opus.Decoder.init(d.channels);
        s.last = 960;
    }

    pub fn deinit(s: *Streams, gpa: std.mem.Allocator) void {
        gpa.free(s.decoders);
        gpa.free(s.tmp);
        s.* = undefined;
    }

    fn streamOf(h: Head, v: u8) usize {
        return if (v < 2 * @as(usize, h.coupled)) v / 2 else v - h.coupled;
    }

    /// A packet of every stream into `out` (`opus.max_packet_samples` × channels, interleaved); the samples a
    /// channel. One that doesn't parse, or whose streams differ in length, is concealed as long as the last.
    pub fn decode(s: *Streams, data: []const u8, out: []f32) usize {
        const n = s.decodeStreams(data) orelse return s.conceal(s.last, out);
        s.last = n;
        s.mix(n, out);
        return n;
    }

    /// `samples` (in whole 2.5 ms, at most a packet's) of what a lost packet held, each stream concealing.
    pub fn conceal(s: *Streams, samples: usize, out: []f32) usize {
        var n: usize = samples;
        for (s.decoders, s.tmp) |*d, *t| n = @min(n, d.conceal(samples, t));
        s.mix(n, out);
        return n;
    }

    fn decodeStreams(s: *Streams, data: []const u8) ?usize {
        const h = s.head;
        var rest = data;
        var samples: ?usize = null;
        // Parsed whole first: a damaged stream leaves every decoder as it was.
        var pks: [255]packet.Packet = undefined;
        for (0..h.streams) |stream| {
            const r = packet.parseFramed(rest, stream + 1 != h.streams) catch return null;
            rest = rest[r.len..];
            const n = r.packet.samples();
            if (samples) |want| if (want != n) return null;
            samples = n;
            pks[stream] = r.packet;
        }
        for (0..h.streams) |stream| if (s.slot[stream]) |slot| {
            _ = s.decoders[slot].decodePacket(pks[stream], &s.tmp[slot]);
        };
        return samples;
    }

    fn mix(s: *Streams, n: usize, out: []f32) void {
        const h = s.head;
        for (0..h.channels) |c| {
            const v = h.mapping[c];
            if (v == 255) {
                for (0..n) |i| out[i * h.channels + c] = 0;
                continue;
            }
            const coupled = v < 2 * @as(usize, h.coupled);
            const slot = s.slot[streamOf(h, v)].?;
            const width: usize = if (coupled) 2 else 1;
            const from: usize = if (coupled) v % 2 else 0;
            for (0..n) |i| out[i * h.channels + c] = s.tmp[slot][i * width + from];
        }
    }
};

pub const Limits = struct {
    /// The most samples (all channels) a file decodes to: 2^25, about 5 minutes of stereo.
    max_samples: usize = 1 << 25,
    /// #993: a file holding a video read for its sound too (a video player\'s), not `Unsupported`.
    with_video: bool = false,
};

/// Ogg Opus, or WebM, Matroska or MP4 holding an Opus track (the first) and no video, into samples.
/// `Unsupported`: no Opus, or a video (its sound is the playback core's, #993).
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    if (ogg.sniff(bytes)) return decodeOgg(gpa, bytes, limits);
    if (mkv.sniff(bytes) != null) return decodeMatroska(gpa, bytes, limits);
    if (mp4.sniff(bytes) != null) return decodeMp4(gpa, bytes, limits);
    return error.Unsupported;
}

fn decodeOgg(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    var d = ogg.parse(gpa, bytes, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Malformed,
    };
    defer d.deinit();
    const track = for (d.tracks, 0..) |t, i| {
        if (t.codec == .opus) break i;
    } else return error.Unsupported;
    const head = try parseHead(d.tracks[track].head);
    return run(gpa, d.packets, track, head, oggEnd(d.packets, track), limits);
}

/// An Ogg Opus stream's end in samples from its first packet's (pre-skip included): its last granule
/// (RFC 7845 §4.4) less the granule of its first sample, which is the first page's granule less what that page's
/// packets hold (§4.5: a stream may start past 0). Granules are untrusted: worked out saturating.
fn oggEnd(packets: []const ogg.Packet, track: usize) ?i64 {
    var first_granule: ?i64 = null;
    var through_first: i64 = 0;
    var last_granule: ?i64 = null;
    for (packets) |p| {
        if (p.track != track) continue;
        if (first_granule == null) {
            const n = packet.parse(p.data) catch continue;
            through_first += @intCast(n.samples());
            if (p.granule) |g| first_granule = g;
        }
        if (p.granule) |g| last_granule = g;
    }
    const start: i64 = if (first_granule) |g| @max(0, g -| through_first) else 0;
    return if (last_granule) |g| g -| start else null;
}

fn decodeMatroska(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    var d = mkv.parse(gpa, bytes, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Malformed,
    };
    defer d.deinit(gpa);
    if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
    const track = for (d.tracks) |t| {
        if (t.kind == .audio and std.mem.eql(u8, t.codec_id, "A_OPUS") and !t.encoded) break t;
    } else return error.Unsupported;
    const head = try parseHead(track.private);
    // The end: what the blocks' DiscardPadding cuts off (ffmpeg's and libwebm's last block).
    return run(gpa, d.packets, track.number, head, null, limits);
}

/// A container's duration as an end in samples, pre-skip included: saturating, as the duration is the file's.
fn endOfDuration(ns: i64, pre_skip: u16) i64 {
    const n = @divTrunc(@as(i128, ns) * 48, 1_000_000) + pre_skip;
    return std.math.cast(i64, n) orelse if (n < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

fn decodeMp4(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    var d = mp4.parse(gpa, bytes, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Malformed,
    };
    defer d.deinit(gpa);
    if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
    const track = for (d.tracks) |t| {
        if (t.kind == .audio and std.mem.eql(u8, &t.format, "Opus")) break t;
    } else return error.Unsupported;
    const head = try parseDops(track.config);
    // The end: the movie's duration, unless it's fragmented (its samples in `moof`s, which the duration may
    // leave out: 0, or short) or says 0. ponytail: an edit list's own end isn't read here.
    const end: ?i64 = if (d.duration_ns) |ns| (if (ns > 0 and !d.fragmented) endOfDuration(ns, head.pre_skip) else null) else null;
    return run(gpa, d.packets, track.id, head, end, limits);
}

/// A track's packets decoded in order: the pre-skip dropped, held to `end` samples (pre-skip included) when
/// it's known, the output gain applied.
fn run(gpa: std.mem.Allocator, packets: anytype, track: anytype, head: Head, end: ?i64, limits: Limits) Error!wav.Pcm {
    const ch: usize = head.channels;
    var s = try Streams.init(gpa, head);
    defer s.deinit(gpa);
    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(gpa);
    const buf = try gpa.alloc(f32, opus.max_packet_samples * max_channels);
    defer gpa.free(buf);
    var decoded: usize = 0;
    const want: ?usize = if (end) |e| (if (e <= 0) 0 else std.math.cast(usize, e) orelse std.math.maxInt(usize)) else null;
    for (packets) |p| {
        if (p.track != track) continue;
        if (want) |w| if (decoded >= w) break;
        const n = s.decode(p.data, buf);
        var keep_from: usize = 0;
        if (decoded < head.pre_skip) keep_from = @min(n, head.pre_skip - decoded);
        var keep_to = n;
        if (@hasField(@TypeOf(p), "discard_ns")) if (p.discard_ns > 0) {
            const cut: u64 = @intCast(@divTrunc(@as(i128, p.discard_ns) * 48_000 + 500_000_000, 1_000_000_000));
            keep_to -|= @intCast(@min(cut, n));
        };
        if (want) |w| keep_to = @min(n, w - decoded);
        decoded += n;
        // The budget holds what's decoded too: padding the file says to drop can't make it decode without end.
        if ((decoded -| (@as(usize, head.pre_skip) + opus.max_packet_samples)) * ch > limits.max_samples) return error.TooLarge;
        if (keep_to <= keep_from) continue;
        const add = (keep_to - keep_from) * ch;
        if (out.items.len + add > limits.max_samples) return error.TooLarge;
        try out.appendSlice(gpa, buf[keep_from * ch .. keep_to * ch]);
    }
    if (head.gain_q8 != 0) {
        const g: f32 = @floatCast(std.math.pow(f64, 10, @as(f64, @floatFromInt(head.gain_q8)) / (20.0 * 256.0)));
        for (out.items) |*v| v.* *= g;
    }
    // Family 1's channels are in Vorbis's order (RFC 7845 §5.1.1.2); a `Pcm`'s WAVE's (review of #1107).
    if (head.family == 1) wav.toWaveOrder(out.items, ch, &wav.vorbis_order);
    return .{ .rate = 48000, .channels = head.channels, .samples = try out.toOwnedSlice(gpa) };
}

const testing = std.testing;

test "#990: OpusHead read: families 0 and 1, every field checked" {
    const fam0 = "OpusHead\x01\x02\x38\x01\x80\xbb\x00\x00\x00\x01\x00";
    const h = try parseHead(fam0);
    try testing.expectEqual(@as(u8, 2), h.channels);
    try testing.expectEqual(@as(u16, 312), h.pre_skip);
    try testing.expectEqual(@as(i16, 256), h.gain_q8);
    try testing.expectEqual(@as(u8, 1), h.coupled);
    try testing.expectError(error.Malformed, parseHead("OpusHead\x01\x03\x38\x01\x80\xbb\x00\x00\x00\x00\x00")); // 3 in family 0
    try testing.expectError(error.Unsupported, parseHead("OpusHead\x11\x02\x38\x01\x80\xbb\x00\x00\x00\x00\x00")); // version 1.x
    try testing.expectError(error.Unsupported, parseHead("OpusHead\x01\x02\x38\x01\x80\xbb\x00\x00\x00\x00\xff\x01\x01\x00\x01"));
    // Family 1: 3 channels, 2 streams, 1 coupled, mapping 0 1 2.
    const fam1 = "OpusHead\x01\x03\x00\x00\x80\xbb\x00\x00\x00\x00\x01\x02\x01\x00\x01\x02";
    const h1 = try parseHead(fam1);
    try testing.expectEqual(@as(u8, 2), h1.streams);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, h1.mapping[0..3]);
    try testing.expectError(error.Malformed, parseHead("OpusHead\x01\x03\x00\x00\x80\xbb\x00\x00\x00\x00\x01\x02\x01\x00\x01\x03")); // past N+M
    try testing.expectError(error.Malformed, parseHead("OpusHead\x01\x03\x00\x00\x80\xbb\x00\x00\x00\x00\x01\x01\x02\x00\x01\x02")); // M > N
    try testing.expectError(error.Malformed, parseHead("OpusHead\x01\x09\x00\x00\x80\xbb\x00\x00\x00\x00\x01\x09\x00\x00\x01\x02\x03\x04\x05\x06\x07\x08")); // 9 channels
    for (0..fam1.len) |n| _ = parseHead(fam1[0..n]) catch {};
}

/// libopus's float decode of a fixture with the pre-skip dropped and the end at the last granule, as `decode`
/// gives it.
fn expectFile(comptime file: []const u8, comptime reference: []const u8, channels: usize) !void {
    const bytes_in = @embedFile("../testdata/opus/" ++ file);
    const at = std.mem.indexOf(u8, bytes_in, "OpusHead").?;
    const pre_skip: usize = std.mem.readInt(u16, bytes_in[at + 10 ..][0..2], .little);
    var pcm = try decode(testing.allocator, bytes_in, .{});
    defer pcm.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 48000), pcm.rate);
    try testing.expectEqual(channels, pcm.channels);
    const bytes = @embedFile("../testdata/opus/" ++ reference);
    const silk_only = comptime std.mem.endsWith(u8, reference, ".s16");
    const n_ref = if (silk_only) bytes.len / 2 else bytes.len / 4;
    try testing.expect(pcm.samples.len <= n_ref - pre_skip * channels);
    // The end trimmed to within a packet of what libopus decodes.
    try testing.expect(pcm.samples.len + 960 * channels >= n_ref - pre_skip * channels);
    var max: f32 = 0;
    // libopus gives family 1 in Vorbis's order: compared as WAVE's.
    const order = if (channels < wav.vorbis_order.len) wav.vorbis_order[channels] else &[_]u8{};
    for (pcm.samples, 0..) |g, idx| {
        const i = if (order.len == channels) idx - idx % channels + order[idx % channels] else idx;
        const w: f32 = if (silk_only)
            @as(f32, @floatFromInt(std.mem.readInt(i16, bytes[(i + pre_skip * channels) * 2 ..][0..2], .little))) / 32768.0
        else
            @bitCast(std.mem.readInt(u32, bytes[(i + pre_skip * channels) * 4 ..][0..4], .little));
        max = @max(max, @abs(w - g));
    }
    try testing.expect(max < 1e-4);
}

test "#990: Ogg Opus decoded whole: the pre-skip dropped, the end at the last granule, as libopus gives it" {
    try expectFile("silk_st.opus", "silk_st.48000.s16", 2);
    try expectFile("celt_st10.opus", "celt_st10.48000.f32", 2);
    try expectFile("hyb_fb.opus", "hyb_fb.48000.f32", 1);
}

test "#990: 5.1 in Ogg (channel mapping family 1): four streams, two coupled, each channel where the table puts it" {
    try expectFile("file_51.opus", "file_51.48000.f32", 6);
}

test "#990: Opus in WebM, Matroska and MP4 decodes to the samples the same packets give in Ogg" {
    var ref = try decode(testing.allocator, @embedFile("../testdata/opus/silk_st.opus"), .{});
    defer ref.deinit(testing.allocator);
    inline for (.{ "file_st.webm", "file_st.mka", "file_st.mp4" }) |name| {
        var pcm = try decode(testing.allocator, @embedFile("../testdata/opus/" ++ name), .{});
        defer pcm.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 2), pcm.channels);
        // Their ends: WebM's and Matroska's DiscardPadding, MP4's duration; to the sample.
        try testing.expectEqualSlices(f32, ref.samples, pcm.samples);
    }
}

test "#990: a multistream packet whose streams hold different lengths is concealed, every decoder as it was" {
    // Two mono streams; a self-delimited 20 ms CELT frame of silence (code 0, a 2-byte frame), then a 10 ms one.
    const h = try parseHead("OpusHead\x01\x02\x00\x00\x80\xbb\x00\x00\x00\x00\x01\x02\x00\x00\x01");
    var s = try Streams.init(testing.allocator, h);
    defer s.deinit(testing.allocator);
    const same = [_]u8{ 0xf8, 2, 0xff, 0xff, 0xf8, 0xff, 0xff };
    try testing.expectEqual(@as(?usize, 960), s.decodeStreams(&same));
    const differ = [_]u8{ 0xf8, 2, 0xff, 0xff, 0xf0, 0xff, 0xff };
    try testing.expectEqual(@as(?usize, null), s.decodeStreams(&differ));
}

test "#990: an Ogg stream's end: its last granule, less where its first sample is" {
    const p20 = [_]u8{ 0xf8, 0xff, 0xff }; // 960 samples
    const from0 = [_]ogg.Packet{
        .{ .track = 0, .data = &p20, .keyframe = true, .granule = 960 },
        .{ .track = 0, .data = &p20, .keyframe = true },
        .{ .track = 0, .data = &p20, .keyframe = true, .granule = 2500 },
    };
    try testing.expectEqual(@as(?i64, 2500), oggEnd(&from0, 0));
    // A stream starting at 10000: its first page's granule past what its packets hold.
    var later = from0;
    later[0].granule = 10960;
    later[2].granule = 12500;
    try testing.expectEqual(@as(?i64, 2500), oggEnd(&later, 0));
    // Hostile granules: saturated, no overflow.
    later[0].granule = std.math.minInt(i64);
    later[2].granule = std.math.maxInt(i64);
    _ = oggEnd(&later, 0);
    try testing.expectEqual(@as(?i64, null), oggEnd(&from0, 1));
    try testing.expectEqual(@as(i64, 442_721_857_769_341), endOfDuration(std.math.maxInt(i64), 312));
    try testing.expect(endOfDuration(std.math.minInt(i64), 312) < 0);
    try testing.expectEqual(@as(i64, 4800 + 312), endOfDuration(100_000_000, 312));
}

test "#990: packets padded away still count against the budget: a file can't decode without end" {
    const silent = [_]u8{ 0xf8, 0xff, 0xff };
    var packets: [100]mkv.Packet = undefined;
    for (&packets) |*p| p.* = .{ .track = 1, .pts_ns = 0, .keyframe = true, .data = &silent, .discard_ns = std.time.ns_per_s };
    const h = try parseHead("OpusHead\x01\x01\x00\x00\x80\xbb\x00\x00\x00\x00\x00");
    try testing.expectError(error.TooLarge, run(testing.allocator, &packets, @as(u64, 1), h, null, .{ .max_samples = 20_000 }));
    var pcm = try run(testing.allocator, packets[0..10], @as(u64, 1), h, null, .{ .max_samples = 20_000 });
    defer pcm.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), pcm.samples.len);
}

test "#990: MP4's dOps: big-endian, its gain and pre-skip read" {
    const dops = [_]u8{ 0, 2, 0x01, 0x38, 0, 0, 0xbb, 0x80, 0xff, 0x00, 0 };
    const h = try parseDops(&dops);
    try testing.expectEqual(@as(u16, 312), h.pre_skip);
    try testing.expectEqual(@as(i16, -256), h.gain_q8);
    try testing.expectEqual(@as(u8, 1), h.coupled);
    try testing.expectError(error.Unsupported, parseDops(&[_]u8{ 0, 2, 0x01, 0x38, 0, 0, 0xbb, 0x80, 0, 0, 2 }));
    for (0..dops.len) |n| _ = parseDops(dops[0..n]) catch {};
}

test "#990: a fragmented MP4 keeps every sample past the pre-skip: its movie's duration 0, or short" {
    var ref = try decode(testing.allocator, @embedFile("../testdata/opus/silk_st.opus"), .{});
    defer ref.deinit(testing.allocator);
    inline for (.{ "file_st_frag.mp4", "file_st_frag_short.mp4" }) |name| {
        var pcm = try decode(testing.allocator, @embedFile("../testdata/opus/" ++ name), .{});
        defer pcm.deinit(testing.allocator);
        // Not cut at the movie's duration: the packets' samples, the last packet whole.
        try testing.expect(pcm.samples.len >= ref.samples.len);
        try testing.expectEqualSlices(f32, ref.samples, pcm.samples[0..ref.samples.len]);
    }
}

test "#990: a video's Opus isn't a sound: the playback core's" {
    try testing.expectError(error.Unsupported, decode(testing.allocator, @embedFile("../testdata/mkv/vp8_opus.webm"), .{}));
}

test "#990: Opus files never panic: every prefix, byte flips, out of memory" {
    const files = [_][]const u8{ @embedFile("../testdata/opus/file_51.opus"), @embedFile("../testdata/opus/file_st.webm"), @embedFile("../testdata/opus/file_st.mp4"), @embedFile("../testdata/opus/hyb_fb.opus") };
    var buf: [8192]u8 = undefined;
    for (files) |f| {
        var n: usize = 0;
        while (n < f.len) : (n += @max(1, f.len / 97)) {
            if (decode(testing.allocator, f[0..n], .{})) |p| {
                var pcm = p;
                pcm.deinit(testing.allocator);
            } else |_| {}
        }
        var prng: std.Random.DefaultPrng = .init(f.len);
        const r = prng.random();
        for (0..60) |_| {
            @memcpy(buf[0..f.len], f);
            for (0..1 + r.uintLessThan(usize, 8)) |_| buf[r.uintLessThan(usize, f.len)] ^= @as(u8, 1) << r.int(u3);
            if (decode(testing.allocator, buf[0..f.len], .{})) |p| {
                var pcm = p;
                for (pcm.samples) |v| try testing.expect(std.math.isFinite(v));
                pcm.deinit(testing.allocator);
            } else |_| {}
        }
    }
    // Out of memory at every allocation: an error, nothing leaked.
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (decode(fa.allocator(), files[0], .{})) |p| {
            var pcm = p;
            pcm.deinit(fa.allocator());
            break;
        } else |e| try testing.expectEqual(error.OutOfMemory, e);
    }
    // Too many samples for the budget.
    try testing.expectError(error.TooLarge, decode(testing.allocator, files[0], .{ .max_samples = 100 }));
}
