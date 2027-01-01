// SPDX-License-Identifier: MIT

//! WAV decoding (#815): RIFF WAVE files to float samples, for `zui.audio`.
//!
//! Spec: Microsoft's "Multimedia Programming Interface and Data Specifications 1.0" (RIFF, the `fmt ` and `data`
//! chunks) and WAVEFORMATEXTENSIBLE (mmreg.h, ksmedia.h). https://learn.microsoft.com/en-us/windows/win32/medfound/
//! (WAVE_FORMAT_PCM 1, WAVE_FORMAT_IEEE_FLOAT 3, WAVE_FORMAT_EXTENSIBLE 0xFFFE with the subformat's GUID starting with
//! the same tag).
//!
//! A file is `RIFF`, a size, `WAVE`, then chunks (a four-letter id, a little-endian size, the body, a pad byte when
//! odd): `fmt ` says the format (PCM at 8, 16, 24 or 32 bits, float at 32 or 64; channels; rate), `data` holds the
//! samples, interleaved by channel. Others (`LIST`, `fact`, `cue `) are passed over.
//!
//! Untrusted input: the sizes the file states are held to the bytes there are (a recording cut short keeps the whole
//! frames it has); the samples are counted against `Options.max_samples` before memory is taken; a float that isn't
//! finite is silence. ponytail: no A-law, μ-law, ADPCM or more than `max_channels` channels (`Unsupported`); RF64
//! files past 4 GiB not read.

const std = @import("std");

/// Why a WAV didn't decode.
pub const Error = error{
    /// Not a WAV, or its `fmt ` chunk doesn't add up.
    Malformed,
    /// A WAV in a format zui doesn't decode.
    Unsupported,
    /// More samples than `Options.max_samples`.
    TooLarge,
    /// No memory for the samples.
    OutOfMemory,
};

/// At most this many channels.
pub const max_channels = 8;
/// At most this rate (Hz).
pub const max_rate = 384_000;

/// What `decode` takes.
pub const Options = struct {
    /// The most samples (frames times channels) decoded: 2^25 by default, 128 MiB of floats (about 6 minutes of
    /// 48 kHz stereo).
    max_samples: usize = 1 << 25,
};

/// Decoded sound: samples from -1 to 1, interleaved by channel.
/// Samples interleaved in WAVE's channel order (WAVEFORMATEXTENSIBLE's masks in bit order: front left, front
/// right, front centre, LFE, back left, back right, side left, side right), whatever the format's own: what the
/// mixer plays its first two as left and right by (review of #1107).
pub const Pcm = struct {
    rate: u32,
    channels: u8,
    samples: []f32,

    /// Frames (a sample of every channel).
    pub fn frames(p: Pcm) usize {
        return p.samples.len / p.channels;
    }

    /// Its length in milliseconds.
    pub fn durationMs(p: Pcm) u64 {
        return @as(u64, p.frames()) * 1000 / p.rate;
    }

    /// Frees the samples; `gpa` is the allocator `decode` was given.
    pub fn deinit(p: *Pcm, gpa: std.mem.Allocator) void {
        gpa.free(p.samples);
        p.* = undefined;
    }
};

/// Vorbis I's channel orders (§4.3.9), which Opus's mapping family 1 shares (RFC 7845 §5.1.1.2): for each
/// count, the source channel of each WAVE-order channel. 3: L C R; 5: L C R RL RR; 6: and LFE; 7: L C R SL SR
/// RC LFE; 8: L C R SL SR RL RR LFE.
pub const vorbis_order = [9][]const u8{ &.{}, &.{0}, &.{ 0, 1 }, &.{ 0, 2, 1 }, &.{ 0, 1, 2, 3 }, &.{ 0, 2, 1, 3, 4 }, &.{ 0, 2, 1, 5, 3, 4 }, &.{ 0, 2, 1, 6, 5, 3, 4 }, &.{ 0, 2, 1, 7, 5, 6, 3, 4 } };

/// AAC's channel configurations' orders (ISO/IEC 14496-3 Table 1.19), the same way: 3: C L R; 4: C L R Cs;
/// 5: C L R Ls Rs; 6: and LFE; 8 (configuration 7, 7.1 wide): C, Lc Rc, L R, Ls Rs, LFE, into WAVE's FL FR FC
/// LFE BL BR FLC FRC, so a player of the first two channels hears the front pair.
pub const aac_order = [9][]const u8{ &.{}, &.{0}, &.{ 0, 1 }, &.{ 1, 2, 0 }, &.{ 1, 2, 0, 3 }, &.{ 1, 2, 0, 3, 4 }, &.{ 1, 2, 0, 5, 3, 4 }, &.{}, &.{ 3, 4, 0, 7, 5, 6, 1, 2 } };

/// Interleaved frames of `channels` put in WAVE's order in place, `orders[channels]` naming each one's source;
/// a count it names no order for (none, 0) left as it is.
pub fn toWaveOrder(samples: []f32, channels: usize, orders: *const [9][]const u8) void {
    if (channels == 0 or channels >= orders.len or orders[channels].len != channels) return;
    const from = orders[channels];
    var tmp: [8]f32 = undefined;
    var i: usize = 0;
    while (i + channels <= samples.len) : (i += channels) {
        @memcpy(tmp[0..channels], samples[i..][0..channels]);
        for (from, 0..) |src, c| samples[i + c] = tmp[src];
    }
}

test "review of #1107: no channels leaves the samples as they are, and ends" {
    var s = [_]f32{ 1, 2 };
    toWaveOrder(&s, 0, &vorbis_order);
    toWaveOrder(&.{}, 0, &aac_order);
    toWaveOrder(&s, 7, &aac_order);
    toWaveOrder(&s, 9, &aac_order);
    try std.testing.expectEqualSlices(f32, &.{ 1, 2 }, &s);
}

test "review of #1108: AAC's configuration 7 (C Lc Rc L R Ls Rs LFE) with its front pair first" {
    var a = [_]f32{ 3, 7, 8, 1, 2, 5, 6, 4 };
    toWaveOrder(&a, 8, &aac_order);
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, &a);
}

test "review of #1107: 5.1 from Vorbis's and AAC's orders into WAVE's, left and right first" {
    // L C R RL RR LFE, then C L R Ls Rs LFE: each to L R C LFE RL RR.
    var v = [_]f32{ 1, 3, 2, 5, 6, 4 };
    toWaveOrder(&v, 6, &vorbis_order);
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3, 4, 5, 6 }, &v);
    var a = [_]f32{ 3, 1, 2, 5, 6, 4, 3, 1, 2, 5, 6, 4 };
    toWaveOrder(&a, 6, &aac_order);
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3, 4, 5, 6, 1, 2, 3, 4, 5, 6 }, &a);
    var s = [_]f32{ 1, 2 };
    toWaveOrder(&s, 2, &aac_order);
    try std.testing.expectEqualSlices(f32, &.{ 1, 2 }, &s);
}

/// `RIFF....WAVE`: a WAV's signature.
pub fn isWav(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE");
}

const Encoding = enum { pcm, float };

/// KSDATAFORMAT_SUBTYPE_PCM's and _IEEE_FLOAT's GUID past its first two bytes (the format tag).
const subtype_base = "\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71";

const Format = struct {
    encoding: Encoding,
    channels: u8,
    rate: u32,
    bits: u16,
    block: u16,
};

fn readFormat(b: []const u8) Error!Format {
    if (b.len < 16) return error.Malformed;
    var tag_ = std.mem.readInt(u16, b[0..2], .little);
    const channels = std.mem.readInt(u16, b[2..4], .little);
    const rate = std.mem.readInt(u32, b[4..8], .little);
    const block = std.mem.readInt(u16, b[12..14], .little);
    const bits = std.mem.readInt(u16, b[14..16], .little);
    if (tag_ == 0xfffe) {
        // WAVEFORMATEXTENSIBLE: cbSize, valid bits, channel mask, then the subformat GUID: its first two bytes the
        // format tag, the rest KSDATAFORMAT_SUBTYPE's base, else another format.
        if (b.len < 40) return error.Malformed;
        if (!std.mem.eql(u8, b[26..40], subtype_base)) return error.Unsupported;
        tag_ = std.mem.readInt(u16, b[24..26], .little);
    }
    const encoding: Encoding = switch (tag_) {
        1 => .pcm,
        3 => .float,
        else => return error.Unsupported,
    };
    if (channels == 0 or rate == 0) return error.Malformed;
    if (channels > max_channels or rate > max_rate) return error.Unsupported;
    const ok = switch (encoding) {
        .pcm => bits == 8 or bits == 16 or bits == 24 or bits == 32,
        .float => bits == 32 or bits == 64,
    };
    if (!ok) return error.Unsupported;
    if (block != channels * (bits / 8)) return error.Malformed;
    return .{ .encoding = encoding, .channels = @intCast(channels), .rate = rate, .bits = bits, .block = block };
}

/// Decodes a WAV's samples into memory of `gpa`'s.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Pcm {
    if (!isWav(bytes)) return error.Malformed;
    var format: ?Format = null;
    var pos: usize = 12;
    while (bytes.len - pos >= 8) {
        const id = bytes[pos..][0..4];
        const size = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        pos += 8;
        // A body runs at most to the file's end (a recording cut short, a streaming size).
        const body = bytes[pos..][0..@min(size, bytes.len - pos)];
        if (std.mem.eql(u8, id, "fmt ")) {
            format = try readFormat(body);
        } else if (std.mem.eql(u8, id, "data")) {
            const f = format orelse return error.Malformed; // the format comes first
            return samplesOf(gpa, f, body, opts);
        }
        // The next chunk: past this one and its pad byte, no further than the end.
        // In u64: a size of 0xFFFFFFFF and its pad byte don't fit a 32-bit usize.
        pos += @intCast(@min(@as(u64, size) + (size & 1), bytes.len - pos));
    }
    return error.Malformed; // no `data`
}

fn samplesOf(gpa: std.mem.Allocator, f: Format, body: []const u8, opts: Options) Error!Pcm {
    const frames = body.len / f.block;
    const count = frames * f.channels;
    if (count > opts.max_samples) return error.TooLarge;
    const out = try gpa.alloc(f32, count);
    const size = f.bits / 8;
    for (out, 0..) |*s, i| {
        const b = body[i * size ..][0..size];
        s.* = switch (f.encoding) {
            .pcm => switch (f.bits) {
                8 => (@as(f32, @floatFromInt(b[0])) - 128) / 128,
                16 => @as(f32, @floatFromInt(std.mem.readInt(i16, b[0..2], .little))) / 32768,
                24 => @as(f32, @floatFromInt(std.mem.readInt(i24, b[0..3], .little))) / 8388608,
                32 => @floatCast(@as(f64, @floatFromInt(std.mem.readInt(i32, b[0..4], .little))) / 2147483648),
                else => unreachable,
            },
            .float => finite(switch (f.bits) {
                32 => @bitCast(std.mem.readInt(u32, b[0..4], .little)),
                64 => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, b[0..8], .little)))),
                else => unreachable,
            }),
        };
    }
    return .{ .rate = f.rate, .channels = f.channels, .samples = out };
}

/// A float sample held to -1..1 as played; not finite is silence.
fn finite(x: f32) f32 {
    if (!std.math.isFinite(x)) return 0;
    return std.math.clamp(x, -1, 1);
}

const testing = std.testing;

/// A WAV for the tests: `tag` (1 PCM, 3 float, 0xFFFE extensible over `sub`), and the samples' bytes as given.
fn testWav(buf: []u8, tag_: u16, sub: u16, channels: u16, rate: u32, bits: u16, data: []const u8) []u8 {
    var w: std.Io.Writer = .fixed(buf);
    const fmt_len: u32 = if (tag_ == 0xfffe) 40 else 16;
    w.writeAll("RIFF") catch unreachable;
    w.writeInt(u32, @intCast(4 + 8 + fmt_len + 8 + data.len + (data.len & 1) + 12), .little) catch unreachable;
    w.writeAll("WAVE") catch unreachable;
    // A chunk to pass over first, odd-sized (a pad byte after it).
    w.writeAll("LIST\x03\x00\x00\x00abc\x00") catch unreachable;
    w.writeAll("fmt ") catch unreachable;
    w.writeInt(u32, fmt_len, .little) catch unreachable;
    w.writeInt(u16, tag_, .little) catch unreachable;
    w.writeInt(u16, channels, .little) catch unreachable;
    w.writeInt(u32, rate, .little) catch unreachable;
    w.writeInt(u32, rate * channels * (bits / 8), .little) catch unreachable;
    w.writeInt(u16, channels * (bits / 8), .little) catch unreachable;
    w.writeInt(u16, bits, .little) catch unreachable;
    if (tag_ == 0xfffe) {
        w.writeInt(u16, 22, .little) catch unreachable;
        w.writeInt(u16, bits, .little) catch unreachable;
        w.writeInt(u32, 3, .little) catch unreachable;
        w.writeInt(u16, sub, .little) catch unreachable;
        w.writeAll("\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71") catch unreachable;
    }
    w.writeAll("data") catch unreachable;
    w.writeInt(u32, @intCast(data.len), .little) catch unreachable;
    w.writeAll(data) catch unreachable;
    return w.buffered();
}

test "#815: PCM at 8, 16, 24 and 32 bits, float at 32 and 64, and the extensible header read as samples from -1 to 1" {
    var buf: [256]u8 = undefined;
    const cases = [_]struct { tag_: u16, sub: u16, bits: u16, data: []const u8, want: []const f32 }{
        .{ .tag_ = 1, .sub = 0, .bits = 8, .data = "\x00\x80\xff\xc0", .want = &.{ -1, 0, 127.0 / 128.0, 0.5 } },
        .{ .tag_ = 1, .sub = 0, .bits = 16, .data = "\x00\x80\x00\x00\xff\x7f\x00\x40", .want = &.{ -1, 0, 32767.0 / 32768.0, 0.5 } },
        .{ .tag_ = 1, .sub = 0, .bits = 24, .data = "\x00\x00\x80\x00\x00\x00\x00\x00\x40\x00\x00\xc0", .want = &.{ -1, 0, 0.5, -0.5 } },
        .{ .tag_ = 1, .sub = 0, .bits = 32, .data = "\x00\x00\x00\x80\x00\x00\x00\x40", .want = &.{ -1, 0.5 } },
        .{ .tag_ = 3, .sub = 0, .bits = 32, .data = "\x00\x00\x00\x3f\x00\x00\x80\x7f\x00\x00\x00\x40", .want = &.{ 0.5, 0, 1 } }, // inf silent, 2 held to 1
        .{ .tag_ = 3, .sub = 0, .bits = 64, .data = "\x00\x00\x00\x00\x00\x00\xe0\xbf", .want = &.{-0.5} },
        .{ .tag_ = 0xfffe, .sub = 1, .bits = 16, .data = "\x00\x40\x00\xc0", .want = &.{ 0.5, -0.5 } },
        .{ .tag_ = 0xfffe, .sub = 3, .bits = 32, .data = "\x00\x00\x00\x3f", .want = &.{0.5} },
    };
    for (cases) |c| {
        var p = try decode(testing.allocator, testWav(&buf, c.tag_, c.sub, 1, 44100, c.bits, c.data), .{});
        defer p.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 44100), p.rate);
        try testing.expectEqualSlices(f32, c.want, p.samples);
    }
}

test "#815: stereo frames interleaved; a recording cut short keeps its whole frames" {
    var buf: [256]u8 = undefined;
    const bytes = testWav(&buf, 1, 0, 2, 48000, 16, "\x00\x40\x00\xc0\x00\x20\x00\xe0");
    var p = try decode(testing.allocator, bytes, .{});
    defer p.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), p.frames());
    try testing.expectEqualSlices(f32, &.{ 0.5, -0.5, 0.25, -0.25 }, p.samples);
    // Cut mid-frame: the first frame only.
    var q = try decode(testing.allocator, bytes[0 .. bytes.len - 3], .{});
    defer q.deinit(testing.allocator);
    try testing.expectEqualSlices(f32, &.{ 0.5, -0.5 }, q.samples);
}

test "#815: what isn't a WAV, or one zui doesn't read, or too long, is refused" {
    var buf: [256]u8 = undefined;
    try testing.expectError(error.Malformed, decode(testing.allocator, "RIFF\x00\x00\x00\x00AVI ", .{}));
    try testing.expectError(error.Unsupported, decode(testing.allocator, testWav(&buf, 6, 0, 1, 8000, 8, "\x00"), .{})); // A-law
    try testing.expectError(error.Unsupported, decode(testing.allocator, testWav(&buf, 1, 0, 1, 8000, 12, "\x00\x00"), .{}));
    try testing.expectError(error.Unsupported, decode(testing.allocator, testWav(&buf, 1, 0, 9, 8000, 8, "\x00"), .{}));
    try testing.expectError(error.Malformed, decode(testing.allocator, testWav(&buf, 1, 0, 0, 8000, 8, "\x00"), .{}));
    try testing.expectError(error.TooLarge, decode(testing.allocator, testWav(&buf, 1, 0, 1, 8000, 8, "\x00\x00\x00"), .{ .max_samples = 2 }));
    // `data` before `fmt `.
    try testing.expectError(error.Malformed, decode(testing.allocator, "RIFF\x00\x00\x00\x00WAVEdata\x02\x00\x00\x00\x00\x00", .{}));
}

test "#815: every prefix and byte flip of a WAV: an error or samples, never a read past it; out of memory leaks nothing" {
    var buf: [256]u8 = undefined;
    const bytes = testWav(&buf, 0xfffe, 1, 2, 48000, 16, "\x00\x40\x00\xc0\x00\x20\x00\xe0");
    for (0..bytes.len) |n| {
        var p = decode(testing.allocator, bytes[0..n], .{}) catch continue;
        p.deinit(testing.allocator);
    }
    for (0..bytes.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        var b: [256]u8 = undefined;
        @memcpy(b[0..bytes.len], bytes);
        b[i] ^= x;
        var p = decode(testing.allocator, b[0..bytes.len], .{}) catch continue;
        p.deinit(testing.allocator);
    };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, b: []const u8) !void {
            var p = try decode(gpa, b, .{});
            p.deinit(gpa);
        }
    }.run, .{bytes});
}

test "#1074 review: an extensible header's whole subformat GUID is checked; another GUID is Unsupported" {
    var buf: [256]u8 = undefined;
    const bytes = testWav(&buf, 0xfffe, 1, 1, 8000, 16, "\x00\x40");
    const end = std.mem.indexOf(u8, bytes, "\x38\x9b\x71").? + 2;
    bytes[end] = 0x70; // KSDATAFORMAT_SUBTYPE_PCM but its last byte
    try testing.expectError(error.Unsupported, decode(testing.allocator, bytes, .{}));
}

test "#1074 review: a chunk of size 0xFFFFFFFF: its pad byte reckoned without overflowing, Malformed" {
    try testing.expectError(error.Malformed, decode(testing.allocator, "RIFF\x0c\x00\x00\x00WAVELIST\xff\xff\xff\xff", .{}));
}
