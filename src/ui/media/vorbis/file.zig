// SPDX-License-Identifier: MIT

//! Vorbis files to samples (#991): Ogg Vorbis (Vorbis I §A: its three headers, then audio packets; the last page's
//! granule position ends the stream, and a first audio page whose granule is short of the samples decoded through
//! it starts the stream that much later), and WebM and Matroska `A_VORBIS` (CodecPrivate the three headers, Xiph
//! laced). The first Vorbis stream of a file decoded; a file with a video `Unsupported` (that's the player's, #993).
//! Specification: Vorbis I §A, https://xiph.org/vorbis/doc/Vorbis_I_spec.html; Matroska's codec mapping,
//! https://www.matroska.org/technical/codec_specs.html.
//! ponytail: Matroska's last block isn't trimmed (it has no granule; ffmpeg's decode keeps it whole too), and
//! chained Ogg streams past the first aren't decoded.

const std = @import("std");
const vorbis = @import("vorbis.zig");
const ogg = @import("../ogg.zig");
const mkv = @import("../mkv.zig");
const wav = @import("../wav.zig");

/// `vorbis.Error`: what the packet decoder refuses, and `TooLarge` past `Limits.max_samples`.
pub const Error = vorbis.Error;

/// What `decode` decodes at most, and whether a file with a video is read.
pub const Limits = struct {
    /// The most samples (every channel's) decoded.
    max_samples: usize = 1 << 25,
    /// #993: a file holding a video read for its sound too (a video player\'s), not `Unsupported`.
    with_video: bool = false,
};

/// The first Vorbis stream of an Ogg, WebM or Matroska file, decoded; `Unsupported` when it holds none.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!wav.Pcm {
    if (ogg.sniff(bytes)) {
        var d = ogg.parse(gpa, bytes, .{}) catch |e| return mapErr(e);
        defer d.deinit();
        if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
        const track = for (d.tracks, 0..) |t, i| {
            if (t.codec == .vorbis) break i;
        } else return error.Unsupported;
        const t = d.tracks[track];
        var dec = try vorbis.Decoder.init(gpa, t.head, t.setup);
        defer dec.deinit();
        return run(gpa, &dec, d.packets, track, limits, true);
    }
    if (mkv.sniff(bytes) != null) {
        var d = mkv.parse(gpa, bytes, .{}) catch |e| return mapErr(e);
        defer d.deinit(gpa);
        if (!limits.with_video) for (d.tracks) |t| if (t.kind == .video) return error.Unsupported;
        const track = for (d.tracks) |t| {
            if (t.kind == .audio and std.mem.eql(u8, t.codec_id, "A_VORBIS") and !t.encoded) break t;
        } else return error.Unsupported;
        const h = try xiphHeaders(track.private);
        var dec = try vorbis.Decoder.init(gpa, h[0], h[2]);
        defer dec.deinit();
        return run(gpa, &dec, d.packets, track.number, limits, false);
    }
    return error.Unsupported;
}

fn mapErr(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Malformed,
    };
}

/// Matroska's CodecPrivate for Vorbis: the packet count less one (2), the first two packets' sizes in Xiph lacing
/// (255s and a last byte), then the three packets, the last taking what's left.
fn xiphHeaders(p: []const u8) Error![3][]const u8 {
    if (p.len < 1 or p[0] != 2) return error.Malformed;
    var at: usize = 1;
    var sizes: [2]usize = undefined;
    for (&sizes) |*s| {
        s.* = 0;
        while (true) {
            if (at >= p.len) return error.Malformed;
            const b = p[at];
            at += 1;
            s.* += b;
            if (b != 255) break;
        }
    }
    if (sizes[0] > p.len - at or sizes[1] > p.len - at - sizes[0]) return error.Malformed;
    const a = p[at..][0..sizes[0]];
    const b = p[at + sizes[0] ..][0..sizes[1]];
    return .{ a, b, p[at + sizes[0] + sizes[1] ..] };
}

/// A track's audio packets decoded and joined; with `granules`, the stream trimmed to them (§A.2).
fn run(gpa: std.mem.Allocator, dec: *vorbis.Decoder, packets: anytype, track: u64, limits: Limits, comptime granules: bool) Error!wav.Pcm {
    const ch: usize = dec.channels;
    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(gpa);
    const block = try gpa.alloc(f32, @as(usize, dec.block[1]) * ch);
    defer gpa.free(block);
    // Frames to drop from the start, once the first granule says so; the last granule, the end.
    var skip: usize = 0;
    // A first granule past what was decoded through it: a stream cut from a live one, its granules that far on.
    var ahead: u64 = 0;
    var first_seen = false;
    var end: ?u64 = null;
    var decoded: u64 = 0;
    for (packets) |p| {
        if (p.track != track) continue;
        const n = dec.decode(p.data, block) orelse 0;
        if (n > 0) {
            if (out.items.len + n * ch > limits.max_samples) return error.TooLarge;
            // A hostile codebook's values reach infinity: samples made finite and held to full scale.
            for (block[0 .. n * ch]) |*x| x.* = if (std.math.isFinite(x.*)) std.math.clamp(x.*, -1, 1) else 0;
            try out.appendSlice(gpa, block[0 .. n * ch]);
        }
        decoded += n;
        if (!granules) continue;
        if (@field(p, "granule")) |g| if (g >= 0) {
            const gu: u64 = @intCast(g);
            if (!first_seen) {
                first_seen = true;
                if (gu < decoded and !@field(p, "eos")) skip = @intCast(decoded - gu);
                if (gu > decoded and !@field(p, "eos")) ahead = gu - decoded;
            }
            if (@field(p, "eos")) end = gu;
        };
    }
    var frames = out.items.len / ch;
    if (end) |e| {
        // The end granule counts from the stream's start, the skipped samples included in neither.
        const keep = @min(frames, (e -| ahead) + skip);
        frames = @intCast(keep);
    }
    skip = @min(skip, frames);
    const samples = out.items[skip * ch .. frames * ch];
    std.mem.copyForwards(f32, out.items[0..samples.len], samples);
    out.shrinkRetainingCapacity(samples.len);
    // Vorbis's order (§4.3.9) to WAVE's, ffmpeg's too (review of #1107).
    wav.toWaveOrder(out.items, ch, &wav.vorbis_order);
    return .{ .rate = dec.rate, .channels = dec.channels, .samples = try out.toOwnedSlice(gpa) };
}

const testing = std.testing;

/// Our decode against ffmpeg's: ffmpeg trims a one-page stream's ends its own way, so its decode is lined up with
/// ours by the offset that fits best, then compared over what both hold.
fn compare(comptime name: []const u8, comptime raw: []const u8, frames: ?usize) !void {
    var pcm = try decode(testing.allocator, @embedFile("../testdata/vorbis/" ++ name), .{});
    defer pcm.deinit(testing.allocator);
    if (frames) |n| try testing.expectEqual(n, pcm.frames());
    const bytes = @embedFile("../testdata/vorbis/" ++ raw);
    const ref = try testing.allocator.alloc(f32, bytes.len / 4);
    defer testing.allocator.free(ref);
    @memcpy(std.mem.sliceAsBytes(ref), bytes[0 .. ref.len * 4]);
    const ch: usize = pcm.channels;
    const ref_frames = ref.len / ch;
    var best: f64 = std.math.inf(f64);
    var best_shift: isize = 0;
    var shift: isize = -1024;
    while (shift <= 1024) : (shift += 1) {
        var err: f64 = 0;
        var count: usize = 0;
        var f: usize = 0;
        while (f < pcm.frames()) : (f += 97) {
            const r = @as(isize, @intCast(f)) + shift;
            if (r < 0 or r >= ref_frames) continue;
            for (0..ch) |c| err += @abs(pcm.samples[f * ch + c] - ref[@as(usize, @intCast(r)) * ch + c]);
            count += 1;
        }
        if (count > pcm.frames() / 200 and err / @as(f64, @floatFromInt(count)) < best) {
            best = err / @as(f64, @floatFromInt(count));
            best_shift = shift;
        }
    }
    var max: f32 = 0;
    var sq: f64 = 0;
    var count: usize = 0;
    for (0..pcm.frames()) |f| {
        const r = @as(isize, @intCast(f)) + best_shift;
        if (r < 0 or r >= ref_frames) continue;
        for (0..ch) |c| {
            const e = @abs(pcm.samples[f * ch + c] - ref[@as(usize, @intCast(r)) * ch + c]);
            max = @max(max, e);
            sq += e * e;
            count += 1;
        }
    }
    try testing.expect(count > pcm.samples.len * 9 / 10);
    try testing.expect(max < 1e-4);
    try testing.expect(@sqrt(sq / @as(f64, @floatFromInt(count))) < 1e-5);
}

test "#991: Ogg Vorbis decoded as ffmpeg decodes it, to the last granule" {
    try compare("stereo.ogg", "stereo.raw", 17640);
    try compare("mono.ogg", "mono.raw", 6615);
    try compare("low.ogg", "low.raw", 6615);
    try compare("high.ogg", "high.raw", 9600);
    try compare("surround.ogg", "surround.raw", 3308);
    try compare("clicks.ogg", "clicks.raw", 17640);
}

test "#991: WebM Vorbis: its headers from CodecPrivate, its blocks decoded whole" {
    try compare("stereo.webm", "stereo.raw", null);
    var pcm = try decode(testing.allocator, @embedFile("../testdata/vorbis/stereo.webm"), .{});
    defer pcm.deinit(testing.allocator);
    try testing.expect(pcm.frames() >= 17640);
}

test "#991: Xiph-laced headers: sizes past the data refused" {
    const h = try xiphHeaders(&.{ 2, 1, 2, 'a', 'b', 'c', 'd', 'e' });
    try testing.expectEqualStrings("a", h[0]);
    try testing.expectEqualStrings("bc", h[1]);
    try testing.expectEqualStrings("de", h[2]);
    var long: [260]u8 = @splat('x');
    long[0..4].* = .{ 2, 255, 1, 0 };
    const l = try xiphHeaders(&long);
    try testing.expectEqual(@as(usize, 256), l[0].len);
    try testing.expectEqual(@as(usize, 0), l[1].len);
    try testing.expectError(error.Malformed, xiphHeaders(&.{ 2, 5, 0, 'a' }));
    try testing.expectError(error.Malformed, xiphHeaders(&.{ 2, 255 }));
    try testing.expectError(error.Malformed, xiphHeaders(&.{ 1, 0 }));
    try testing.expectError(error.Malformed, xiphHeaders(&.{}));
}

test "#991: the sample limit" {
    try testing.expectError(error.TooLarge, decode(testing.allocator, @embedFile("../testdata/vorbis/mono.ogg"), .{ .max_samples = 1000 }));
}

test "#991: every prefix and flipped byte of a Vorbis file decodes or is refused" {
    const file = @embedFile("../testdata/vorbis/low.ogg");
    var buf: [file.len]u8 = undefined;
    for (0..file.len) |n| {
        if (decode(testing.allocator, file[0..n], .{})) |p| {
            var q = p;
            q.deinit(testing.allocator);
        } else |_| {}
    }
    @memcpy(&buf, file);
    for (0..file.len) |i| {
        for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
            buf[i] ^= x;
            if (decode(testing.allocator, &buf, .{})) |p| {
                var q = p;
                q.deinit(testing.allocator);
            } else |_| {}
            buf[i] ^= x;
        }
    }
}

test "#991: out of memory anywhere in a decode" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var p = try decode(gpa, @embedFile("../testdata/vorbis/mono.ogg"), .{});
            p.deinit(gpa);
        }
    }.run, .{});
}

test "#991: a first page's granule short of the samples decoded through it starts the stream later" {
    const gpa = testing.allocator;
    var d = try ogg.parse(gpa, @embedFile("../testdata/vorbis/stereo.ogg"), .{});
    defer d.deinit();
    const t = d.tracks[0];
    const packets = try gpa.dupe(ogg.Packet, d.packets);
    defer gpa.free(packets);
    for (packets) |*p| {
        p.granule = null;
        p.eos = false;
    }
    // How much the first four packets give, and all of them.
    var count = try vorbis.Decoder.init(gpa, t.head, t.setup);
    defer count.deinit();
    const block = try gpa.alloc(f32, @as(usize, count.block[1]) * 2);
    defer gpa.free(block);
    var through: u64 = 0;
    var total: u64 = 0;
    for (packets, 0..) |p, i| {
        const n = count.decode(p.data, block) orelse 0;
        total += n;
        if (i < 4) through += n;
    }
    packets[3].granule = @intCast(through - 100);
    packets[packets.len - 1].granule = @intCast(total - 100 - 50);
    packets[packets.len - 1].eos = true;
    var dec = try vorbis.Decoder.init(gpa, t.head, t.setup);
    defer dec.deinit();
    var pcm = try run(gpa, &dec, packets, 0, .{}, true);
    defer pcm.deinit(gpa);
    // 100 frames gone from the start, 50 from the end; what's left starts on the 101st decoded.
    try testing.expectEqual(@as(usize, @intCast(total - 150)), pcm.frames());
    var whole = try decode(gpa, @embedFile("../testdata/vorbis/stereo.ogg"), .{});
    defer whole.deinit(gpa);
    try testing.expectEqualSlices(f32, whole.samples[200..][0..64], pcm.samples[0..64]);
}

test "review of #1108: a stream cut from a live one, its granules counted from later, still trimmed at its end" {
    const gpa = testing.allocator;
    var d = try ogg.parse(gpa, @embedFile("../testdata/vorbis/stereo.ogg"), .{});
    defer d.deinit();
    const t = d.tracks[0];
    const packets = try gpa.dupe(ogg.Packet, d.packets);
    defer gpa.free(packets);
    for (packets) |*p| {
        p.granule = null;
        p.eos = false;
    }
    var count = try vorbis.Decoder.init(gpa, t.head, t.setup);
    defer count.deinit();
    const block = try gpa.alloc(f32, @as(usize, count.block[1]) * 2);
    defer gpa.free(block);
    var through: u64 = 0;
    var total: u64 = 0;
    for (packets, 0..) |p, i| {
        const n = count.decode(p.data, block) orelse 0;
        total += n;
        if (i < 4) through += n;
    }
    // Granules 1000 ahead of what was decoded; the last page's 50 frames of padding.
    packets[3].granule = @intCast(through + 1000);
    packets[packets.len - 1].granule = @intCast(total + 1000 - 50);
    packets[packets.len - 1].eos = true;
    var dec = try vorbis.Decoder.init(gpa, t.head, t.setup);
    defer dec.deinit();
    var pcm = try run(gpa, &dec, packets, 0, .{}, true);
    defer pcm.deinit(gpa);
    try testing.expectEqual(@as(usize, @intCast(total - 50)), pcm.frames());
}

test "#991: samples a hostile codebook makes infinite come out finite, within full scale" {
    const gpa = testing.allocator;
    var d = try ogg.parse(gpa, @embedFile("../testdata/vorbis/mono.ogg"), .{});
    defer d.deinit();
    const t = d.tracks[0];
    var dec = try vorbis.Decoder.init(gpa, t.head, t.setup);
    defer dec.deinit();
    for (dec.books) |cb| for (cb.values) |*v| {
        v.* = std.math.inf(f32);
    };
    var pcm = try run(gpa, &dec, d.packets, 0, .{}, true);
    defer pcm.deinit(gpa);
    for (pcm.samples) |x| try testing.expect(std.math.isFinite(x) and @abs(x) <= 1);
}
