// SPDX-License-Identifier: MIT

//! `zui.media.mp3` (#1096): MP3 files (MPEG-1, 2 and 2.5 Audio Layer III) decoded to the samples `zui.audio`
//! plays. ID3v2 tags at the start are stepped over by their sizes, an ID3v1 tag at the end left out; the first
//! frame is the first header whose length leads to more headers of the same stream; a Xing or Info frame (LAME's
//! too) or a VBRI frame gives the frame count and seek table and isn't played; LAME's (and ffmpeg's) encoder delay
//! and padding are trimmed as ffmpeg trims them (the decoder's 529 samples counted); free format and Layers I and
//! II are refused. A frame that isn't where the last one ended is looked for again, as decoders do; the frames
//! are decoded by `layer3.zig`. The patents on MP3 expired in 2017.
//!
//! Specification: ISO/IEC 11172-3, ISO/IEC 13818-3; the Xing and LAME headers: LAME's "Mp3 Info Tag rev 1"
//! (http://gabriel.mp3-tech.org/mp3infotag.html); ID3v2.4's tag header (https://id3.org/id3v2.4.0-structure).
//! A stream whose frames change between mono and stereo is stereo, its mono frames in both channels.
//! ponytail: decoded whole (streaming: #1100).

const std = @import("std");
const wav = @import("../wav.zig");
pub const layer3 = @import("layer3.zig");
const Header = layer3.Header;

pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

pub const Limits = struct {
    /// The most samples (all channels) decoded: 2^25, about 6 minutes of stereo at 44.1 kHz.
    max_samples: usize = 1 << 25,
};

/// The decoder's delay in samples, which LAME's delay leaves out (ffmpeg's `528 + 1`).
pub const decoder_delay = 529;

/// What the first frames say of the stream.
pub const Info = struct {
    rate: u32,
    channels: u8,
    /// Audio frames, from a Xing, Info or VBRI header; 0 unknown.
    frames: u32 = 0,
    /// The audio's bytes, from the same header; 0 unknown.
    bytes: u32 = 0,
    /// Xing's seek table: 100 points, each the 256ths of the file at that percent of the time.
    toc: ?[100]u8 = null,
    /// LAME's encoder delay and padding, samples a channel; null without its tag.
    delay: ?u16 = null,
    padding: ?u16 = null,
    /// Where the first audio frame starts (after tags and the Xing frame).
    start: usize = 0,
    /// Where the first frame starts, the Xing frame when there is one: its byte count and seek table count from
    /// there.
    origin: usize = 0,
};

/// Whether `bytes` begin an MP3 file: an ID3v2 tag, or a Layer III frame header followed by another of the same
/// stream.
pub fn isMp3(bytes: []const u8) bool {
    const at = tagsEnd(bytes) orelse return false;
    if (at > 0) return firstFrame(bytes, at, 4096) != null;
    return firstFrame(bytes, 0, 1) != null;
}

/// Where the ID3v2 tags at the start end (each its header, its syncsafe size and its footer); null: one cut short.
fn tagsEnd(bytes: []const u8) ?usize {
    var at: usize = 0;
    while (bytes.len - at >= 10 and std.mem.eql(u8, bytes[at..][0..3], "ID3")) {
        var size: usize = 0;
        for (bytes[at + 6 .. at + 10]) |c| {
            if (c & 0x80 != 0) return null;
            size = (size << 7) | c;
        }
        const total = 10 + size + (if (bytes[at + 5] & 0x10 != 0) @as(usize, 10) else 0);
        if (total > bytes.len - at) return null;
        at += total;
    }
    return at;
}

/// The end of the audio: an ID3v1 tag (128 bytes, "TAG") at the end left out.
fn audioEnd(bytes: []const u8) usize {
    if (bytes.len >= 128 and std.mem.eql(u8, bytes[bytes.len - 128 ..][0..3], "TAG")) return bytes.len - 128;
    return bytes.len;
}

fn headerAt(bytes: []const u8, at: usize) ?Header {
    if (bytes.len < 4 or at > bytes.len - 4) return null;
    const h: Header = .{ .b = bytes[at..][0..4].* };
    return if (h.valid()) h else null;
}

/// The first frame at or after `from` (within `scan` bytes of it): a header whose length leads to two more of the
/// same stream, or to the end.
fn firstFrame(bytes: []const u8, from: usize, scan: usize) ?usize {
    const end = audioEnd(bytes);
    var i = from;
    while (i < end and i - from < scan) : (i += 1) {
        const h = headerAt(bytes[0..end], i) orelse continue;
        var at = i;
        var cur = h;
        var matched: usize = 0;
        while (matched < 3) {
            at += cur.frameBytes();
            if (at == end or at + 4 > end) break;
            const next = headerAt(bytes[0..end], at) orelse break;
            if (!h.sameStream(next)) break;
            cur = next;
            matched += 1;
        }
        if (matched == 3 or (at <= end and at + 4 > end and (matched > 0 or i == from))) return i;
    }
    return null;
}

/// The first frame's Xing, Info or VBRI header, when it has one: `info` filled, true (the frame isn't audio).
fn readTag(frame: []const u8, h: Header, info: *Info) bool {
    const side: usize = if (h.mpeg1()) (if (h.mono()) @as(usize, 17) else 32) else (if (h.mono()) @as(usize, 9) else 17);
    const x = 4 + side;
    if (frame.len >= x + 8 and (std.mem.eql(u8, frame[x..][0..4], "Xing") or std.mem.eql(u8, frame[x..][0..4], "Info"))) {
        const flags = std.mem.readInt(u32, frame[x + 4 ..][0..4], .big);
        var at = x + 8;
        if (flags & 1 != 0) {
            if (frame.len < at + 4) return true;
            info.frames = std.mem.readInt(u32, frame[at..][0..4], .big);
            at += 4;
        }
        if (flags & 2 != 0) {
            if (frame.len < at + 4) return true;
            info.bytes = std.mem.readInt(u32, frame[at..][0..4], .big);
            at += 4;
        }
        if (flags & 4 != 0) {
            if (frame.len < at + 100) return true;
            info.toc = frame[at..][0..100].*;
            at += 100;
        }
        if (flags & 8 != 0) at += 4;
        // LAME's extension: its version, then (21 bytes in) the delay and padding, 12 bits each.
        if (frame.len >= at + 24) {
            const v = frame[at..][0..4];
            if (std.mem.eql(u8, v, "LAME") or std.mem.eql(u8, v, "Lavf") or std.mem.eql(u8, v, "Lavc")) {
                const dp = std.mem.readInt(u24, frame[at + 21 ..][0..3], .big);
                info.delay = @intCast(dp >> 12);
                info.padding = @intCast(dp & 0xfff);
            }
        }
        return true;
    }
    if (frame.len >= 4 + 32 + 18 and std.mem.eql(u8, frame[36..][0..4], "VBRI")) {
        info.bytes = std.mem.readInt(u32, frame[36 + 10 ..][0..4], .big);
        info.frames = std.mem.readInt(u32, frame[36 + 14 ..][0..4], .big);
        return true;
    }
    return false;
}

/// The stream's facts from its first frame (and its Xing, Info or VBRI header). No frame: `Unsupported`.
pub fn probe(bytes: []const u8) Error!Info {
    const tags = tagsEnd(bytes) orelse return error.Malformed;
    const first = firstFrame(bytes, tags, bytes.len) orelse return error.Unsupported;
    const h = headerAt(bytes, first).?;
    var info: Info = .{ .rate = h.sampleRate(), .channels = h.channels(), .start = first, .origin = first };
    const fb = h.frameBytes();
    if (first + fb <= bytes.len and readTag(bytes[first..][0..fb], h, &info)) info.start = first + fb;
    return info;
}

/// The byte offset for a fraction of the stream's time, by Xing's seek table when there is one, else in
/// proportion: where a player starts looking for the next frame (`isMp3`'s resync). Xing's count and table are
/// of the stream from its own frame on; never before the first audio frame nor past the file.
pub fn seekOffset(info: Info, file_len: usize, fraction: f32) usize {
    const f = if (fraction != fraction) 0 else std.math.clamp(fraction, 0, 1);
    const from = if (info.bytes != 0 or info.toc != null) info.origin else info.start;
    const audio: usize = if (info.bytes != 0) info.bytes else file_len -| from;
    var share = f;
    if (info.toc) |toc| {
        const p = f * 100;
        const i: usize = @min(99, @as(usize, @intFromFloat(p)));
        const a: f32 = @floatFromInt(toc[i]);
        const b: f32 = if (i < 99) @floatFromInt(toc[i + 1]) else 256;
        share = (a + (b - a) * (p - @as(f32, @floatFromInt(i)))) / 256;
    }
    const at = from + @as(usize, @intFromFloat(share * @as(f32, @floatFromInt(audio))));
    return @min(@max(at, info.start), file_len);
}

/// An MP3 file decoded whole into samples (-1..1), its encoder delay and padding trimmed. No frame: `Malformed`
/// (`Unsupported` when there's no MP3 frame at all).
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    const info = try probe(bytes);
    const end = audioEnd(bytes);
    if (info.start >= end) return error.Malformed;
    var at = firstFrame(bytes, info.start, end) orelse return error.Malformed;
    const first = headerAt(bytes, at).?;
    const d = try gpa.create(layer3.Decoder);
    defer gpa.destroy(d);
    d.* = .{};
    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(gpa);
    var buf: [layer3.max_frame_samples]f32 = undefined;
    var frames: usize = 0;
    // Stereo when any frame is: a header walk first.
    const nch: usize = if (anyStereo(bytes[0..end], at, first)) 2 else 1;
    while (at < end) {
        const h = headerAt(bytes[0..end], at) orelse {
            // Not where the last frame ended: the next frame of the stream after it.
            d.reset();
            at = firstFrame(bytes, at + 1, end - at) orelse break;
            continue;
        };
        const fb = h.frameBytes();
        if (!first.sameStream(h) or at + fb > end) {
            if (at + fb > end) break;
            at += 1;
            continue;
        }
        const n = d.decode(bytes[at..][0..fb], &buf);
        if (n > 0) {
            if (out.items.len + n * nch > limits.max_samples) return error.TooLarge;
            if (h.channels() == nch) {
                try out.appendSlice(gpa, buf[0 .. n * nch]);
            } else if (nch == 1) {
                // Not met (`anyStereo` looked), but kept safe: a stereo frame in a mono stream, averaged.
                const dst = try out.addManyAsSlice(gpa, n);
                for (dst, 0..) |*v, i| v.* = (buf[2 * i] + buf[2 * i + 1]) / 2;
            } else {
                // A mono frame in a stereo stream: in both channels.
                const dst = try out.addManyAsSlice(gpa, n * 2);
                for (buf[0..n], 0..) |v, i| {
                    dst[2 * i] = v;
                    dst[2 * i + 1] = v;
                }
            }
            frames += 1;
        }
        at += fb;
    }
    if (frames == 0) return error.Malformed;
    for (out.items) |*v| v.* = std.math.clamp(v.*, -1, 1);
    // Gapless: the encoder's delay and the decoder's, then its padding less the decoder's (ffmpeg's rule).
    if (info.delay) |delay| {
        const spf: usize = first.samples();
        const total = out.items.len / nch;
        const skip = @min(total, @as(usize, delay) + decoder_delay);
        var keep_end = total;
        const pad = @as(usize, info.padding orelse 0);
        if (info.frames != 0) {
            const last = @as(usize, info.frames) * spf;
            keep_end = @min(total, (last + decoder_delay) -| pad);
        } else {
            // No count: the padding from what was decoded.
            keep_end = (total + decoder_delay) -| pad;
            keep_end = @min(total, keep_end);
        }
        if (keep_end < skip) keep_end = skip;
        std.mem.copyForwards(f32, out.items[0 .. (keep_end - skip) * nch], out.items[skip * nch .. keep_end * nch]);
        out.shrinkRetainingCapacity((keep_end - skip) * nch);
    }
    return .{ .rate = info.rate, .channels = @intCast(nch), .samples = try out.toOwnedSlice(gpa) };
}

/// Whether a frame of the stream from `from` on is stereo: frames followed by their lengths, the next one looked
/// for past anything else, as `decode` does.
fn anyStereo(bytes: []const u8, from: usize, first: Header) bool {
    var at = from;
    while (at < bytes.len) {
        if (headerAt(bytes, at)) |h| {
            if (first.sameStream(h)) {
                if (!h.mono()) return true;
                at += h.frameBytes();
                continue;
            }
        }
        at = firstFrame(bytes, at + 1, bytes.len - at) orelse return false;
    }
    return false;
}

const testing = std.testing;

test {
    _ = layer3;
}

/// How far a decode is from ffmpeg's (its s16 output): the largest difference and the RMS, full scale 1.
fn compare(comptime name: []const u8) !struct { n: usize, want: usize, max: f32, rms: f32 } {
    const gpa = testing.allocator;
    var pcm = try decode(gpa, @embedFile("../testdata/mp3/" ++ name ++ ".mp3"), .{});
    defer pcm.deinit(gpa);
    const raw = @embedFile("../testdata/mp3/" ++ name ++ ".raw");
    const want = raw.len / 2;
    var max: f32 = 0;
    var sum: f64 = 0;
    const n = @min(want, pcm.samples.len);
    for (0..n) |i| {
        const r: f32 = @as(f32, @floatFromInt(std.mem.readInt(i16, raw[i * 2 ..][0..2], .little))) / 32768;
        const e = @abs(pcm.samples[i] - r);
        max = @max(max, e);
        sum += e * e;
    }
    return .{ .n = pcm.samples.len, .want = want, .max = max, .rms = @floatCast(@sqrt(sum / @as(f64, @floatFromInt(@max(n, 1))))) };
}

test "#1096: MP3 decoded as ffmpeg decodes it: CBR, VBR, stereo, joint, mono, MPEG-2 and 2.5, no Xing, shine" {
    // ffmpeg's output is rounded to 16 bits: within that rounding, and its gapless trimming to the sample.
    inline for (.{ "cbr128", "vbr", "lr_stereo", "mono", "mono44", "mpeg2", "mpeg25", "noxing", "shine" }) |name| {
        const c = try compare(name);
        try testing.expectEqual(c.want, c.n);
        try testing.expect(c.max <= 1.0 / 32768.0);
        try testing.expect(c.rms < 1.0e-5);
    }
}

test "#1096: what the first frame says: rate, channels, the Xing frame's count and seek table, LAME's delay" {
    const vbr = try probe(@embedFile("../testdata/mp3/vbr.mp3"));
    try testing.expectEqual(@as(u32, 44100), vbr.rate);
    try testing.expectEqual(@as(u8, 2), vbr.channels);
    try testing.expect(vbr.frames > 0 and vbr.toc != null and vbr.delay != null);
    const plain = try probe(@embedFile("../testdata/mp3/noxing.mp3"));
    try testing.expectEqual(@as(u32, 0), plain.frames);
    try testing.expect(plain.delay == null and plain.toc == null);
    // Seeking: the start at 0, in between by the table, NaN the start.
    const len = @embedFile("../testdata/mp3/vbr.mp3").len;
    try testing.expectEqual(vbr.start, seekOffset(vbr, len, 0));
    const mid = seekOffset(vbr, len, 0.5);
    try testing.expect(mid > vbr.start and mid < len);
    try testing.expectEqual(seekOffset(vbr, len, 0), seekOffset(vbr, len, std.math.nan(f32)));
}

test "#1096: a stream from mono to stereo is stereo, its mono frames in both channels" {
    const gpa = testing.allocator;
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    try joined.appendSlice(gpa, @embedFile("../testdata/mp3/mono44.mp3"));
    try joined.appendSlice(gpa, @embedFile("../testdata/mp3/noxing.mp3"));
    var pcm = try decode(gpa, joined.items, .{});
    defer pcm.deinit(gpa);
    try testing.expectEqual(@as(u8, 2), pcm.channels);
    const mono = @embedFile("../testdata/mp3/mono44.raw");
    for (0..mono.len / 2) |i| {
        try testing.expectEqual(pcm.samples[2 * i], pcm.samples[2 * i + 1]);
        const r: f32 = @as(f32, @floatFromInt(std.mem.readInt(i16, mono[i * 2 ..][0..2], .little))) / 32768;
        try testing.expect(@abs(pcm.samples[2 * i] - r) <= 1.0 / 32768.0);
    }
}

test "review of #1108: a mono frame's mode extension bits select no intensity stereo" {
    const gpa = testing.allocator;
    var f = @embedFile("../testdata/mp3/mono44.mp3").*;
    var at: usize = tagsEnd(&f).?;
    while (headerAt(&f, at)) |h| : (at += h.frameBytes()) f[at + 3] |= 0x10;
    var pcm = try decode(gpa, &f, .{});
    defer pcm.deinit(gpa);
    var want = try decode(gpa, @embedFile("../testdata/mp3/mono44.mp3"), .{});
    defer want.deinit(gpa);
    try testing.expectEqualSlices(f32, want.samples, pcm.samples);
}

test "review of #1108: Xing's byte count from its own frame, a seek held to the file" {
    const f = @embedFile("../testdata/mp3/vbr.mp3");
    const info = try probe(f);
    try testing.expect(seekOffset(info, f.len, 1) <= f.len);
    try testing.expect(seekOffset(info, f.len, 0.99) < f.len);
    try testing.expectEqual(info.start, seekOffset(info, f.len, 0));
}

test "review of #1108: LAME's padding trimmed when the Xing frame has no frame count" {
    const gpa = testing.allocator;
    var f = @embedFile("../testdata/mp3/vbr.mp3").*;
    const first = firstFrame(&f, tagsEnd(&f).?, f.len).?;
    const h = headerAt(&f, first).?;
    const x = first + 4 + 32;
    try testing.expect(std.mem.eql(u8, f[x..][0..4], "Xing") or std.mem.eql(u8, f[x..][0..4], "Info"));
    try testing.expect(f[x + 7] & 1 != 0);
    // The count taken out, what follows moved up, the frame's length kept.
    const end = first + h.frameBytes();
    std.mem.copyForwards(u8, f[x + 8 .. end - 4], f[x + 12 .. end]);
    @memset(f[end - 4 .. end], 0);
    f[x + 7] &= ~@as(u8, 1);
    const info = try probe(&f);
    try testing.expectEqual(@as(u32, 0), info.frames);
    try testing.expect(info.padding != null);
    var pcm = try decode(gpa, &f, .{});
    defer pcm.deinit(gpa);
    try testing.expectEqual(@as(usize, @embedFile("../testdata/mp3/vbr.raw").len / 2), pcm.samples.len);
}

test "#1096: Layer II, free format and no frame refused; ID3 tags at either end stepped over" {
    const gpa = testing.allocator;
    try testing.expectError(error.Unsupported, decode(gpa, @embedFile("../testdata/mp3/layer2.mp3"), .{}));
    try testing.expect(!isMp3(@embedFile("../testdata/mp3/layer2.mp3")));
    // Frame headers of bit rate 0 (free format) are no frames.
    var free = @embedFile("../testdata/mp3/noxing.mp3").*;
    var at: usize = tagsEnd(&free).?;
    while (at + 4 <= free.len) {
        const h: Header = .{ .b = free[at..][0..4].* };
        if (!h.valid()) break;
        free[at + 2] &= 0x0f;
        at += h.frameBytes();
    }
    try testing.expectError(error.Unsupported, decode(gpa, &free, .{}));
    try testing.expectError(error.Unsupported, decode(gpa, "nothing here", .{}));
    // An ID3v2 tag with a footer before, an ID3v1 tag after.
    const body = @embedFile("../testdata/mp3/noxing.mp3");
    var tagged: std.ArrayList(u8) = .empty;
    defer tagged.deinit(gpa);
    try tagged.appendSlice(gpa, "ID3\x04\x00\x10\x00\x00\x00\x03abc" ++ "3DI\x04\x00\x10\x00\x00\x00\x03");
    try tagged.appendSlice(gpa, body);
    try tagged.appendSlice(gpa, "TAG");
    try tagged.appendNTimes(gpa, 0xff, 125);
    try testing.expect(isMp3(tagged.items));
    var pcm = try decode(gpa, tagged.items, .{});
    defer pcm.deinit(gpa);
    try testing.expectEqual(@as(usize, @embedFile("../testdata/mp3/noxing.raw").len / 2), pcm.samples.len);
    try testing.expectError(error.Malformed, decode(gpa, tagged.items[0..15], .{}));
}

test "#1096: hostile MP3: every prefix, byte flips and out of memory, never a panic; the budget held" {
    const gpa = testing.allocator;
    const files = [_][]const u8{ @embedFile("../testdata/mp3/vbr.mp3"), @embedFile("../testdata/mp3/mpeg25.mp3"), @embedFile("../testdata/mp3/shine.mp3") };
    var buf: [16 << 10]u8 = undefined;
    for (files) |f| {
        var n: usize = 0;
        while (n < f.len) : (n += @max(1, f.len / 97)) {
            if (decode(gpa, f[0..n], .{})) |p| {
                var pcm = p;
                pcm.deinit(gpa);
            } else |_| {}
        }
        var prng: std.Random.DefaultPrng = .init(f.len);
        const r = prng.random();
        for (0..150) |_| {
            @memcpy(buf[0..f.len], f);
            for (0..1 + r.uintLessThan(usize, 8)) |_| buf[r.uintLessThan(usize, f.len)] ^= @as(u8, 1) << r.int(u3);
            if (decode(gpa, buf[0..f.len], .{})) |p| {
                var pcm = p;
                for (pcm.samples) |v| try testing.expect(v >= -1 and v <= 1);
                pcm.deinit(gpa);
            } else |_| {}
        }
    }
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = i });
        if (decode(fa.allocator(), files[0], .{})) |p| {
            var pcm = p;
            pcm.deinit(fa.allocator());
            break;
        } else |e| try testing.expectEqual(error.OutOfMemory, e);
    }
    try testing.expectError(error.TooLarge, decode(gpa, files[0], .{ .max_samples = 1000 }));
}
