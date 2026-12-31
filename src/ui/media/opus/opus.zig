// SPDX-License-Identifier: MIT

//! An Opus decoder (RFC 6716): packets in, 48 kHz float samples out. A packet's frames go to SILK, CELT or
//! both (hybrid: SILK below 8 kHz, CELT's bands from 17 up), the switches between them smoothed as the
//! reference does: a CELT frame of redundancy cross-faded in, or a transition made of what the old mode
//! conceals (`src/opus_decoder.c`'s `opus_decode_frame` and `opus_decode_native`). A lost packet is
//! concealed by the mode that came before.
//!
//! Specification: RFC 6716, https://www.rfc-editor.org/rfc/rfc6716 §4, §4.5; Appendix A (`src/`).

const std = @import("std");
const range = @import("range.zig");
const packet = @import("packet.zig");
const silk = @import("silk.zig");
const celt = @import("celt.zig");
const celt_tables = @import("celt_tables.zig");

pub const Error = packet.Error;
pub const Mode = packet.Mode;

const f20 = 960;
const f10 = 480;
const f5 = 240;
const f2_5 = 120;
/// The longest frame: 60 ms.
const max_frame = 2880;
/// The most samples a packet gives a channel: 120 ms (R5).
pub const max_packet_samples = 5760;

/// The decoder, at 48 kHz, with one or two channels out whatever the stream codes.
pub const Decoder = struct {
    channels: usize,
    silk: silk.Decoder,
    celt: celt.Decoder,
    /// The last packet's: what a lost one is concealed as.
    mode: Mode = .celt,
    bandwidth: packet.Bandwidth = .full,
    frame_size: usize = 0,
    stream_channels: usize = 1,
    /// SILK's rate and channels, as its control struct keeps them for a lost frame.
    silk_khz: u32 = 16,
    silk_channels: usize = 1,
    prev_mode: ?Mode = null,
    prev_redundancy: bool = false,
    /// The last frame began with a transition made of concealment (RFC 6716 §4.5.2: non-normative, so not
    /// libopus's samples): its first 5 ms.
    concealed_transition: bool = false,

    pub fn init(channels: usize) Decoder {
        std.debug.assert(channels == 1 or channels == 2);
        return .{ .channels = channels, .silk = silk.Decoder.init(), .celt = celt.Decoder.init(channels), .stream_channels = channels };
    }

    /// A packet's frames into `out` (interleaved, at least `max_packet_samples` × channels long); the samples a
    /// channel. A packet that doesn't parse is `Malformed` and changes nothing.
    pub fn decode(d: *Decoder, data: []const u8, out: []f32) Error!usize {
        return d.decodePacket(try packet.parse(data), out);
    }

    /// `decode` of a packet already parsed (a multistream packet's, `packet.parseFramed`).
    pub fn decodePacket(d: *Decoder, pk: packet.Packet, out: []f32) usize {
        d.mode = pk.toc.mode();
        d.bandwidth = pk.toc.bandwidth();
        d.frame_size = pk.toc.frameSamples();
        d.stream_channels = if (pk.toc.stereo) 2 else 1;
        var n: usize = 0;
        for (pk.slice()) |frame| {
            n += d.decodeFrame(frame, d.frame_size, out[n * d.channels ..]);
        }
        return n;
    }

    /// `samples` a channel of what a lost packet would have held (its length, as the last's), into `out`: at
    /// most a packet's worth (`max_packet_samples`) and what `out` holds, in whole 2.5 ms.
    pub fn conceal(d: *Decoder, samples_in: usize, out: []f32) usize {
        const samples = @min(samples_in, max_packet_samples, out.len / d.channels) / f2_5 * f2_5;
        var n: usize = 0;
        while (n < samples) {
            const got = d.decodeFrame(null, samples - n, out[n * d.channels ..]);
            if (got == 0) break;
            n += got;
        }
        return n;
    }

    fn decodeFrame(d: *Decoder, data_in: ?[]const u8, frame_size_in: usize, pcm: []f32) usize {
        const ch = d.channels;
        var frame_size = frame_size_in;
        var data = data_in;
        if (data) |b| if (b.len <= 1) {
            data = null;
            frame_size = @min(frame_size, d.frame_size);
        };
        if (data == null) frame_size = @min(frame_size, @max(d.frame_size, f2_5));
        var audiosize: usize = undefined;
        var mode: Mode = undefined;
        // A lost frame reads nothing; the decoders are given an empty one all the same.
        var rd = range.Decoder.init(&.{});
        if (data) |b| {
            audiosize = d.frame_size;
            mode = d.mode;
            rd = range.Decoder.init(b);
        } else {
            audiosize = frame_size;
            mode = d.prev_mode orelse {
                @memset(pcm[0 .. audiosize * ch], 0);
                return audiosize;
            };
            // Concealed only in the lengths frames have, as libopus 1.5 does (never 12.5 or 30 ms): at most 20 ms
            // at a time in every mode (the RFC's leaves SILK out, and its loop then runs past a 30 ms ask), a
            // length between those 10 or 5 ms.
            if (frame_size > f20) {
                var n: usize = 0;
                while (n < frame_size) {
                    const got = d.decodeFrame(null, @min(f20, frame_size - n), pcm[n * ch ..]);
                    if (got == 0) break;
                    n += got;
                }
                return n;
            }
            if (audiosize < f20) {
                if (audiosize > f10) {
                    audiosize = f10;
                } else if (mode != .silk and audiosize > f5 and audiosize < f10) {
                    audiosize = f5;
                }
            }
            frame_size = audiosize;
        }
        var transition = false;
        var pcm_transition: [f5 * 2]f32 = undefined;
        if (data != null) if (d.prev_mode) |prev| {
            if ((mode == .celt and prev != .celt and !d.prev_redundancy) or (mode != .celt and prev == .celt)) {
                transition = true;
                if (mode == .celt) _ = d.decodeFrame(null, @min(f5, audiosize), &pcm_transition);
            }
        };
        frame_size = audiosize;
        var pcm_silk: [max_frame * 2]i16 = undefined;
        if (mode != .celt) {
            if (d.prev_mode == .celt) d.silk = silk.Decoder.init();
            const ms: silk.FrameMs = switch (@max(10, audiosize / 48)) {
                10 => .ms10,
                20 => .ms20,
                40 => .ms40,
                else => .ms60,
            };
            if (data != null) {
                d.silk_channels = d.stream_channels;
                d.silk_khz = if (mode == .silk) d.bandwidth.silkRate() / 1000 else 16;
            }
            var decoded: usize = 0;
            const ctl: silk.Control = .{ .ms = ms, .fs_khz = d.silk_khz, .channels = d.silk_channels, .api_channels = ch, .api_hz = 48000 };
            while (decoded < frame_size) {
                decoded += d.silk.decode(&rd, ctl, decoded == 0, data == null, pcm_silk[decoded * ch ..]);
            }
        }
        var start_band: usize = 0;
        var redundancy = false;
        var celt_to_silk = false;
        var redundancy_bytes: usize = 0;
        var len: usize = if (data) |b| b.len else 0;
        if (data != null and mode != .celt and rd.tell() + 17 + 20 * @as(i32, @intFromBool(mode == .hybrid)) <= 8 * @as(i32, @intCast(len))) {
            redundancy = if (mode == .hybrid) rd.bitLogp(12) else true;
            if (redundancy) {
                celt_to_silk = rd.bitLogp(1);
                const bytes: isize = if (mode == .hybrid)
                    @as(isize, rd.uint(256)) + 2
                else
                    @as(isize, @intCast(len)) - ((rd.tell() + 7) >> 3);
                const left = @as(isize, @intCast(len)) - bytes;
                if (left * 8 < rd.tell()) {
                    len = 0;
                    redundancy_bytes = 0;
                    redundancy = false;
                } else {
                    len = @intCast(left);
                    redundancy_bytes = @intCast(bytes);
                }
                // `dec.storage -= redundancy_bytes`: the rest of the frame is the redundancy's.
                rd.buf = rd.buf[0 .. rd.buf.len - redundancy_bytes];
            }
        }
        if (mode != .celt) start_band = 17;
        d.celt.end = switch (d.bandwidth) {
            .narrow => 13,
            .medium, .wide => 17,
            .super_wide => 19,
            .full => 21,
        };
        d.celt.stream_channels = d.stream_channels;
        if (redundancy) transition = false;
        if (transition and mode != .celt) _ = d.decodeFrame(null, @min(f5, audiosize), &pcm_transition);
        var redundant_audio: [f5 * 2]f32 = undefined;
        if (redundancy and celt_to_silk) {
            d.celt.start = 0;
            var rr = range.Decoder.init(data.?[len..][0..redundancy_bytes]);
            d.celt.decode(if (redundancy_bytes <= 1) null else &rr, f5, redundant_audio[0 .. f5 * ch]);
        }
        d.celt.start = start_band;
        if (mode != .silk) {
            const celt_frame_size = @min(f20, frame_size);
            if (d.prev_mode) |prev| if (mode != prev and !d.prev_redundancy) d.celt.reset();
            d.celt.decode(if (data == null or len <= 1) null else &rd, celt_frame_size, pcm[0 .. celt_frame_size * ch]);
        } else {
            @memset(pcm[0 .. frame_size * ch], 0);
            if (d.prev_mode == .hybrid and !(redundancy and celt_to_silk and d.prev_redundancy)) {
                d.celt.start = 0;
                const silence = [2]u8{ 0xff, 0xff };
                var sr = range.Decoder.init(&silence);
                d.celt.decode(&sr, f2_5, pcm[0 .. f2_5 * ch]);
            }
        }
        if (mode != .celt) for (pcm[0 .. frame_size * ch], pcm_silk[0 .. frame_size * ch]) |*p, s| {
            p.* += (1.0 / 32768.0) * @as(f32, @floatFromInt(s));
        };
        if (redundancy and !celt_to_silk) {
            d.celt.reset();
            d.celt.start = 0;
            var rr = range.Decoder.init(data.?[len..][0..redundancy_bytes]);
            d.celt.decode(if (redundancy_bytes <= 1) null else &rr, f5, redundant_audio[0 .. f5 * ch]);
            const at = ch * (frame_size - f2_5);
            smoothFade(pcm[at..], redundant_audio[ch * f2_5 ..], pcm[at..], ch);
        }
        if (redundancy and celt_to_silk) {
            @memcpy(pcm[0 .. f2_5 * ch], redundant_audio[0 .. f2_5 * ch]);
            smoothFade(redundant_audio[ch * f2_5 ..], pcm[ch * f2_5 ..], pcm[ch * f2_5 ..], ch);
        }
        d.concealed_transition = transition;
        if (transition) {
            if (audiosize >= f5) {
                @memcpy(pcm[0 .. f2_5 * ch], pcm_transition[0 .. f2_5 * ch]);
                smoothFade(pcm_transition[ch * f2_5 ..], pcm[ch * f2_5 ..], pcm[ch * f2_5 ..], ch);
            } else {
                smoothFade(&pcm_transition, pcm, pcm, ch);
            }
        }
        d.prev_mode = mode;
        d.prev_redundancy = redundancy and !celt_to_silk;
        return audiosize;
    }
};

/// `smooth_fade`: 2.5 ms from `in1` to `in2` along CELT's window squared, into `out` (which may be either).
fn smoothFade(in1: []const f32, in2: []const f32, out: []f32, ch: usize) void {
    for (0..ch) |c| for (0..f2_5) |i| {
        const w = celt_tables.window120[i] * celt_tables.window120[i];
        const k = i * ch + c;
        out[k] = w * in2[k] + (1 - w) * in1[k];
    };
}

const testing = std.testing;
const ogg = @import("../ogg.zig");

/// An Ogg Opus file through the decoder against libopus's float decode at 48 kHz: the SNR in dB and the
/// largest error. A switch into or out of CELT the encoder didn't smooth with redundancy is cross-faded from
/// 5 ms of the old mode's concealment, which is the decoder's own (RFC 6716 §4.4) and not libopus's: those
/// samples are left out.
fn compare(comptime name: []const u8, channels: usize, lose: usize) !struct { snr: f64, max: f32 } {
    const gpa = testing.allocator;
    var demuxed = try ogg.parse(gpa, @embedFile("../testdata/opus/" ++ name ++ ".opus"), .{});
    defer demuxed.deinit();
    // SILK alone is integers: libopus's float decode of it is its s16 one over 32768, exactly.
    const silk_only = comptime std.mem.startsWith(u8, name, "silk_");
    const want_bytes = @embedFile("../testdata/opus/" ++ name ++ if (silk_only) ".48000.s16" else ".48000.f32");
    const want = try gpa.alloc(f32, if (silk_only) want_bytes.len / 2 else want_bytes.len / 4);
    defer gpa.free(want);
    if (silk_only) {
        for (want, std.mem.bytesAsSlice(i16, want_bytes)) |*w, v| w.* = @as(f32, @floatFromInt(v)) / 32768.0;
    } else @memcpy(want, std.mem.bytesAsSlice(f32, want_bytes));
    var got: std.ArrayList(f32) = .empty;
    defer got.deinit(gpa);
    var skip: std.ArrayList([2]usize) = .empty;
    defer skip.deinit(gpa);
    var d = Decoder.init(channels);
    var out: [max_packet_samples * 2]f32 = undefined;
    for (demuxed.packets, 1..) |p, i| {
        const was = d.prev_mode;
        const n = if (lose != 0 and i % lose == 0)
            d.conceal(try packetSamples(p.data), &out)
        else
            try d.decode(p.data, &out);
        if (was != null and d.concealed_transition) try skip.append(gpa, .{ got.items.len, got.items.len + f5 * channels });
        try got.appendSlice(gpa, out[0 .. n * channels]);
    }
    try testing.expectEqual(want.len, got.items.len);
    for (skip.items) |r| for (r[0]..@min(r[1], got.items.len)) |k| {
        try testing.expect(std.math.isFinite(got.items[k]));
        got.items[k] = want[k];
    };
    var signal: f64 = 0;
    var noise: f64 = 0;
    var max: f32 = 0;
    for (want, got.items) |w, g| {
        signal += @as(f64, w) * w;
        noise += @as(f64, w - g) * (w - g);
        max = @max(max, @abs(w - g));
    }
    return .{ .snr = 10 * std.math.log10(signal / @max(noise, 1e-30)), .max = max };
}

fn packetSamples(data: []const u8) !usize {
    const pk = try packet.parse(data);
    return pk.count * pk.toc.frameSamples();
}

test "#990: Opus packets decoded as libopus decodes them: SILK, CELT, at 48 kHz" {
    inline for (.{ .{ "celt_fb20", 1 }, .{ "celt_st10", 2 }, .{ "silk_nb", 1 }, .{ "silk_st", 2 }, .{ "hyb_fb", 1 }, .{ "hyb_st", 2 }, .{ "switch", 1 }, .{ "splice_mono", 1 }, .{ "splice_stereo", 2 }, .{ "redund_mono", 1 }, .{ "redund_st", 2 } }) |f| {
        const r = try compare(f[0], f[1], 0);
        // SILK exact, the rest 108 to 149 dB, at most 3.8e-6 a sample: float rounding.
        try testing.expect(r.snr > 90);
        try testing.expect(r.max < 1e-4);
    }
}

test "#990: a stereo-coded SILK stream decoded to one channel is its mid, as libopus gives it" {
    const gpa = testing.allocator;
    var demuxed = try ogg.parse(gpa, @embedFile("../testdata/opus/silk_st.opus"), .{});
    defer demuxed.deinit();
    const want = std.mem.bytesAsSlice(i16, @embedFile("../testdata/opus/silk_st.mono.48000.s16"));
    var d = Decoder.init(1);
    var out: [max_packet_samples]f32 = undefined;
    var at: usize = 0;
    for (demuxed.packets) |p| {
        const n = try d.decode(p.data, &out);
        for (out[0..n], want[at..][0..n]) |g, w| try testing.expectEqual(@as(f32, @floatFromInt(w)) / 32768.0, g);
        at += n;
    }
    try testing.expectEqual(want.len, at);
}

test "#990: lost packets concealed in every mode, switching too: the samples a packet held, never a panic" {
    var least: f64 = std.math.inf(f64);
    inline for (.{ .{ "splice_stereo", 2 }, .{ "switch", 1 }, .{ "hyb_st", 2 }, .{ "redund_mono", 1 }, .{ "splice_mono", 1 } }) |f| {
        // Concealment is the decoder's own (§4.4), so its samples aren't libopus's: only their count and that
        // they are numbers. Past each loss, `compare` leaves out nothing, so its SNR says the stream recovers.
        const r = try compare(f[0], f[1], 5);
        least = @min(least, r.snr);
    }
    // 2.99 to 6.3 dB on these five, a frame in five concealed.
    try testing.expect(least > 2);
}

test "#990: concealment of any length asked, into buffers sized to fit: whole frames' lengths, never past" {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    const fx = @embedFile("../testdata/opus/splice_stereo.opus");
    const gpa = testing.allocator;
    var demuxed = try ogg.parse(gpa, fx, .{});
    defer demuxed.deinit();
    for ([_]usize{ 1, 2 }) |channels| {
        var d = Decoder.init(channels);
        var big: [max_packet_samples * 2]f32 = undefined;
        for (demuxed.packets) |p| {
            _ = try d.decode(p.data, &big);
            const want = r.uintLessThan(usize, max_packet_samples + 200);
            const room = r.uintLessThan(usize, max_packet_samples * channels + 1);
            const out = try gpa.alloc(f32, room);
            defer gpa.free(out);
            const n = d.conceal(want, out);
            try testing.expect(n * channels <= room and n <= want and n % f2_5 == 0);
            for (out[0 .. n * channels]) |v| try testing.expect(std.math.isFinite(v));
        }
    }
}

test "#990: hostile packets never panic: random bytes and flipped fixtures, every mode, channel counts, losses" {
    var prng: std.Random.DefaultPrng = .init(990);
    const r = prng.random();
    const fixtures = [_][]const u8{ @embedFile("../testdata/opus/splice_stereo.opus"), @embedFile("../testdata/opus/splice_mono.opus") };
    var out: [max_packet_samples * 2]f32 = undefined;
    var buf: [1500]u8 = undefined;
    for ([_]usize{ 1, 2 }) |channels| {
        var d = Decoder.init(channels);
        for (0..10_000) |_| {
            const len = r.uintLessThan(usize, if (r.boolean()) 80 else buf.len);
            if (r.boolean()) {
                r.bytes(buf[0..len]);
            } else {
                const fx = fixtures[r.uintLessThan(usize, 2)];
                const at = r.uintLessThan(usize, fx.len - len);
                @memcpy(buf[0..len], fx[at..][0..len]);
                for (0..r.uintLessThan(usize, 4)) |_| if (len > 0) {
                    buf[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3);
                };
            }
            const n = if (r.uintLessThan(u8, 8) == 0)
                d.conceal(@as(usize, 120) << r.int(u3), &out)
            else
                d.decode(buf[0..len], &out) catch continue;
            for (out[0 .. n * channels]) |v| try testing.expect(std.math.isFinite(v));
        }
    }
}
