//! `zui.media.ogg` (part of #990): the Ogg container (RFC 3533) read into its logical streams' packets, with the
//! headers of the codecs it carries: Opus (RFC 7845), Vorbis (Vorbis I §4.2.2), FLAC (the Ogg mapping of
//! https://xiph.org/flac/ogg_mapping.html), Theora (Theora §6.2).
//!
//! Pages: "OggS", version 0, the CRC-32 (polynomial 0x04C11DB7, no reflection, nothing in or out) over the page with
//! its CRC field zeroed; a page that fails it, or isn't one, is passed over and the next "OggS" looked for, as libogg
//! does. Packets end at a lacing value under 255 and go on across pages that say they continue; a page missing from a
//! stream (a sequence number skipped, a page passed over) drops the packet it cut. A BOS page starts a stream (a serial
//! met again after its EOS, or in a chained file, another stream); pages of serials never begun are passed over.
//!
//! Times: a packet whose length is known from itself (Opus's TOC byte, RFC 6716 §3.1; a FLAC frame's block size;
//! a Theora frame) gets its time, counted from the first page whose granule position says where a packet ended, back
//! to the stream's first packet (0 when that page ends the stream), as ffmpeg does; the stream's last page trims its
//! last packet to the granule (Opus's end trimming, RFC 7845 §4.4); Opus less its pre-skip. Every packet also says the
//! granule of the page it ended on, when it was that page's last. Headers aren't packets.
//!
//! ponytail: Vorbis packets have no times (their lengths need the setup header's modes); Speex and other codecs listed
//! with no header read; not in `media.load` until a codec here decodes (#990's Opus).
const std = @import("std");

/// `parse`'s errors: no Ogg, a broken stream's headers, past the limits, out of memory.
pub const Error = error{ Unsupported, Malformed, TooLarge, OutOfMemory };

/// What a file may hold before `parse` refuses it.
pub const Limits = struct {
    max_packets: u32 = 1 << 20,
    max_tracks: u32 = 64,
};

/// A stream's codec, by its first packet.
pub const Codec = enum { opus, vorbis, flac, theora, speex, unknown };
/// What a stream carries.
pub const Kind = enum { audio, video, other };

/// A logical stream: its serial, codec and what its headers say.
pub const Track = struct {
    serial: u32,
    codec: Codec,
    kind: Kind,
    /// Granule units a second: an audio stream's sample rate (Opus 48,000 whatever it was made from).
    rate: u32 = 0,
    channels: u8 = 0,
    /// Opus: samples at 48 kHz to drop from the start; its output gain in Q7.8 dB.
    pre_skip: u16 = 0,
    gain: i16 = 0,
    /// Theora: its picture, its frame rate, its granule shift.
    width: u32 = 0,
    height: u32 = 0,
    fps_num: u32 = 0,
    fps_den: u32 = 0,
    shift: u5 = 0,
    /// Theora before 3.2.1 counts granules from frame 0, later from 1.
    granule_from_one: bool = true,
    /// The first header packet, as the codec's decoder takes it.
    head: []const u8,
    /// Header packets the codec has before its data: Opus 2, Vorbis and Theora 3, FLAC 1 and its count.
    headers: u32 = 0,
    /// #991: the last header packet when there are more than one (Vorbis's and Theora's setup header), else empty.
    setup: []const u8 = "",
};

/// A packet of a stream: its bytes and, where its codec says, its time.
pub const Packet = struct {
    /// An index into `Demuxed.tracks`.
    track: u32,
    data: []const u8,
    pts_ns: ?i64 = null,
    duration_ns: ?i64 = null,
    keyframe: bool = true,
    /// The granule position of the page it ended on, when it was that page's last packet.
    granule: ?i64 = null,
    /// It ended on its stream's last page.
    eos: bool = false,
};

/// A file's streams and packets; `deinit` frees them.
pub const Demuxed = struct {
    arena: std.heap.ArenaAllocator,
    tracks: []Track,
    packets: []Packet,

    /// Frees the streams, packets and joined bytes.
    pub fn deinit(d: *Demuxed) void {
        d.arena.deinit();
    }
};

const crc = std.hash.crc.Generic(u32, .{ .polynomial = 0x04c11db7, .initial = 0, .reflect_input = false, .reflect_output = false, .xor_output = 0 });

/// Whether `bytes` begin with an Ogg page that begins a stream.
pub fn sniff(bytes: []const u8) bool {
    return bytes.len >= 27 and std.mem.eql(u8, bytes[0..4], "OggS") and bytes[4] == 0 and bytes[5] & 2 != 0;
}

/// A page as `pageAt` reads it (#1100: the streamed reader's too).
/// `lacing` and `body` are slices of the bytes given to `pageAt`: valid while those are, unchanged.
pub const Page = struct {
    flags: u8,
    granule: i64,
    serial: u32,
    seq: u32,
    lacing: []const u8,
    body: []const u8,
    /// Where the next page starts.
    next: usize,
};

/// The page at `at`, null when there's none (not "OggS", not version 0, cut short, its CRC wrong).
pub fn pageAt(bytes: []const u8, at: usize) ?Page {
    if (at > bytes.len or bytes.len - at < 27) return null;
    const h = bytes[at..];
    if (!std.mem.eql(u8, h[0..4], "OggS") or h[4] != 0) return null;
    const n: usize = h[26];
    if (h.len < 27 + n) return null;
    const lacing = h[27 .. 27 + n];
    var size: usize = 0;
    for (lacing) |l| size += l;
    const total = 27 + n + size;
    if (h.len < total) return null;
    var c = crc.init();
    c.update(h[0..22]);
    c.update(&.{ 0, 0, 0, 0 });
    c.update(h[26..total]);
    if (c.final() != std.mem.readInt(u32, h[22..26], .little)) return null;
    return .{
        .flags = h[5],
        .granule = std.mem.readInt(i64, h[6..14], .little),
        .serial = std.mem.readInt(u32, h[14..18], .little),
        .seq = std.mem.readInt(u32, h[18..22], .little),
        .lacing = lacing,
        .body = h[27 + n .. total],
        .next = at + total,
    };
}

/// A stream being read: its track, the packet it has begun, the page it expects.
const Stream = struct {
    track: u32,
    serial: u32,
    seq: u32,
    ended: bool = false,
    /// Header packets still to come.
    headers_left: u32 = 0,
    /// A packet begun on an earlier page.
    partial: std.ArrayList(u8) = .empty,
    cut: bool = false,
    /// Packets so far, headers among them.
    seen: u32 = 0,
};

/// `bytes`' streams and packets, pages checked by their CRC, lost ones passed over.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!Demuxed {
    if (!sniff(bytes)) return error.Unsupported;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var tracks: std.ArrayList(Track) = .empty;
    var packets: std.ArrayList(Packet) = .empty;
    var streams: std.ArrayList(Stream) = .empty;
    var at: usize = 0;
    while (at < bytes.len) {
        const page = pageAt(bytes, at) orelse {
            // Not a page: the next "OggS" after it.
            const from = at + 1;
            at = if (std.mem.indexOfPos(u8, bytes, from, "OggS")) |next| next else bytes.len;
            for (streams.items) |*s| s.cut = true; // a page may be lost: what's begun can't be trusted
            continue;
        };
        at = page.next;
        var st: ?*Stream = null;
        for (streams.items) |*s| if (s.serial == page.serial and !s.ended) {
            st = s;
        };
        if (page.flags & 2 != 0) {
            if (st) |s| s.ended = true; // begun again: another stream
            if (tracks.items.len >= limits.max_tracks) continue;
            try tracks.append(a, .{ .serial = page.serial, .codec = .unknown, .kind = .other, .head = "" });
            try streams.append(a, .{ .track = @intCast(tracks.items.len - 1), .serial = page.serial, .seq = page.seq });
            st = &streams.items[streams.items.len - 1];
        } else if (st) |s| {
            if (page.seq != s.seq +% 1) s.cut = true;
            s.seq = page.seq;
        }
        const s = st orelse continue;
        // A packet left over that this page doesn't go on with: dropped. One this page goes on with whose start was
        // lost (a page missing, none begun): its rest dropped too.
        const continues = page.flags & 1 != 0;
        var skip_first = false;
        if (continues and (s.cut or s.partial.items.len == 0)) skip_first = true;
        if (!continues or skip_first) s.partial.clearRetainingCapacity();
        s.cut = false;
        var off: usize = 0;
        var start: usize = 0;
        var last_ended: ?usize = null;
        const first_packet = packets.items.len;
        for (page.lacing, 0..) |l, k| {
            off += l;
            if (l == 255 and k + 1 < page.lacing.len) continue;
            if (l == 255) break; // goes on on the next page
            const piece = page.body[start..off];
            start = off;
            if (skip_first) {
                skip_first = false;
                s.partial.clearRetainingCapacity();
                continue;
            }
            const data: []const u8 = if (s.partial.items.len > 0) blk: {
                try s.partial.appendSlice(a, piece);
                const joined = try a.dupe(u8, s.partial.items);
                s.partial.clearRetainingCapacity();
                break :blk joined;
            } else piece;
            try take(a, &tracks.items[s.track], s, &packets, data, limits);
            last_ended = packets.items.len;
        }
        if (start < off) {
            if (skip_first) {
                // The rest of a packet whose start was lost: still going, still dropped.
                s.cut = true;
            } else try s.partial.appendSlice(a, page.body[start..off]);
        }
        if (last_ended) |n| if (n > first_packet) {
            // The granule says where the last packet ended on this page; headers have none that counts.
            const p = &packets.items[n - 1];
            if (page.granule != -1) p.granule = page.granule;
        };
        if (page.flags & 4 != 0) {
            for (packets.items[first_packet..]) |*p| p.eos = true;
            s.ended = true;
        }
    }
    const out_tracks = tracks.items;
    for (out_tracks, 0..) |*t, k| time(t, @intCast(k), packets.items);
    return .{ .arena = arena, .tracks = out_tracks, .packets = packets.items };
}

/// A packet of stream `s`: its header read while headers remain, else a packet listed.
fn take(a: std.mem.Allocator, t: *Track, s: *Stream, packets: *std.ArrayList(Packet), data: []const u8, limits: Limits) Error!void {
    s.seen +|= 1;
    if (s.seen == 1) {
        t.head = data;
        header(t, data);
        s.headers_left = t.headers -| 1;
        return;
    }
    if (s.headers_left > 0) {
        s.headers_left -= 1;
        if (s.headers_left == 0) t.setup = data;
        return;
    }
    if (packets.items.len >= limits.max_packets) return error.TooLarge;
    const key = switch (t.codec) {
        .theora => data.len == 0 or data[0] & 0x40 == 0,
        else => true,
    };
    try packets.append(a, .{ .track = @intCast(s.track), .data = data, .keyframe = key });
}

/// A stream's first packet: which codec, and what it says.
fn header(t: *Track, p: []const u8) void {
    if (p.len >= 19 and std.mem.eql(u8, p[0..8], "OpusHead") and p[8] >> 4 == 0 and p[9] > 0) {
        const family = p[18];
        if (family == 0 and p[9] > 2) return;
        if (family != 0 and (p.len < 21 + @as(usize, p[9]) or p[19] == 0 or @as(usize, p[19]) + p[20] > 255 or p[20] > p[19])) return;
        t.* = .{ .serial = t.serial, .codec = .opus, .kind = .audio, .rate = 48000, .channels = p[9], .pre_skip = std.mem.readInt(u16, p[10..12], .little), .gain = std.mem.readInt(i16, p[16..18], .little), .head = p, .headers = 2 };
    } else if (p.len >= 30 and std.mem.eql(u8, p[0..7], "\x01vorbis") and std.mem.readInt(u32, p[7..11], .little) == 0) {
        const rate = std.mem.readInt(u32, p[12..16], .little);
        if (p[11] == 0 or rate == 0) return;
        t.* = .{ .serial = t.serial, .codec = .vorbis, .kind = .audio, .rate = rate, .channels = p[11], .head = p, .headers = 3 };
    } else if (p.len >= 51 and std.mem.eql(u8, p[0..5], "\x7fFLAC") and p[5] == 1 and std.mem.eql(u8, p[9..13], "fLaC")) {
        // STREAMINFO from byte 17: its sample rate (20 bits) and channels less one (3 bits) at bytes 27 to 29.
        const info = p[17..];
        const rate = (@as(u32, info[10]) << 12) | (@as(u32, info[11]) << 4) | (info[12] >> 4);
        if (rate == 0) return;
        t.* = .{ .serial = t.serial, .codec = .flac, .kind = .audio, .rate = rate, .channels = ((info[12] >> 1) & 7) + 1, .head = p, .headers = 1 +| std.mem.readInt(u16, p[7..9], .big) };
    } else if (p.len >= 42 and std.mem.eql(u8, p[0..7], "\x80theora")) {
        const num = std.mem.readInt(u32, p[22..26], .big);
        const den = std.mem.readInt(u32, p[26..30], .big);
        if (p[7] != 3 or num == 0 or den == 0) return;
        const version = (@as(u32, p[7]) << 16) | (@as(u32, p[8]) << 8) | p[9];
        t.* = .{
            .serial = t.serial,
            .codec = .theora,
            .kind = .video,
            .width = std.mem.readInt(u24, p[14..17], .big),
            .height = std.mem.readInt(u24, p[17..20], .big),
            .fps_num = num,
            .fps_den = den,
            .shift = @intCast(((p[40] & 3) << 3) | (p[41] >> 5)),
            .granule_from_one = version >= 0x030201,
            .head = p,
            .headers = 3,
        };
    } else if (p.len >= 8 and std.mem.eql(u8, p[0..8], "Speex   ")) {
        t.* = .{ .serial = t.serial, .codec = .speex, .kind = .audio, .head = p, .headers = 2 };
    }
}

/// A packet's length in granule units, null when it can't be told from the packet alone.
fn lengthOf(t: *const Track, p: []const u8) ?i64 {
    return switch (t.codec) {
        .opus => opusSamples(p),
        .flac => flacBlock(p),
        .theora => 1,
        else => null,
    };
}

/// RFC 6716 §3.1: the TOC byte's frame size times its frame count, at 48 kHz; 120 ms at most.
pub fn opusSamples(p: []const u8) i64 {
    if (p.len == 0) return 0;
    const config = p[0] >> 3;
    // SILK 10, 20, 40, 60 ms; hybrid 10, 20; CELT 2.5, 5, 10, 20.
    const silk = [4]i64{ 480, 960, 1920, 2880 };
    const size: i64 = if (config < 12) silk[config & 3] else if (config < 16) @as(i64, 480) << @intCast(config & 1) else @as(i64, 120) << @intCast(config & 3);
    const count: i64 = switch (p[0] & 3) {
        0 => 1,
        1, 2 => 2,
        else => if (p.len < 2) 0 else p[1] & 0x3f,
    };
    return @min(size * count, 5760);
}

/// A FLAC frame's block size from its header (its sync code, then the block size code), null when it isn't a frame.
fn flacBlock(p: []const u8) ?i64 {
    if (p.len < 4 or p[0] != 0xff or p[1] & 0xfe != 0xf8) return null;
    const code = p[2] >> 4;
    return switch (code) {
        0 => null,
        1 => 192,
        2...5 => @as(i64, 576) << @intCast(code - 2),
        6, 7 => blk: {
            // After the frame or sample number, UTF-8 coded: its first byte says how long it is.
            if (p.len < 5) break :blk null;
            const lead = p[4];
            const n: usize = if (lead < 0x80) 1 else if (lead >= 0xfe) 7 else @clz(~lead);
            const at = 4 + n;
            if (code == 6) break :blk if (p.len > at) @as(i64, p[at]) + 1 else null;
            break :blk if (p.len > at + 1) @as(i64, std.mem.readInt(u16, p[at..][0..2], .big)) + 1 else null;
        },
        else => @as(i64, 256) << @intCast(code - 8),
    };
}

/// A Theora granule as the count of frames up to and with the one it marks (from 1 since 3.2.1).
fn theoraFrames(t: *const Track, g: i64) i64 {
    if (g < 0) return 0;
    const kf = g >> t.shift;
    const delta = g & ((@as(i64, 1) << t.shift) - 1);
    return kf +| delta +| @intFromBool(!t.granule_from_one);
}

/// Packets' times for a stream whose packets' lengths are known (`lengthOf`).
fn time(t: *const Track, index: u32, packets: []Packet) void {
    switch (t.codec) {
        .opus, .flac, .theora => {},
        else => return,
    }
    // Page by page: the packets up to one with a granule (the last ending on its page) start at that granule
    // less their lengths. The first such group anchors the stream (0 when its page ends the stream); after it,
    // review of #1083: a group starting later than the packets before reach (pages lost) starts there.
    var at: ?i64 = null;
    var from: usize = 0;
    for (packets, 0..) |p, i| {
        if (p.track != index or p.granule == null) continue;
        var sum: i64 = 0;
        for (packets[from .. i + 1]) |q| if (q.track == index) {
            sum +|= lengthOf(t, q.data) orelse if (at == null) return else 0;
        };
        const g = p.granule.?;
        const end = if (t.codec == .theora) theoraFrames(t, g) else g;
        const start = end -| sum;
        if (at) |a| {
            if (start > a) at = start; // a gap; an end trimmed starts earlier, never later
        } else at = if (p.eos and start < 0) 0 else start;
        assign(t, index, packets[from .. i + 1], &at.?);
        from = i + 1;
    }
    // Packets after the last granule (a file cut short): on from there.
    if (at) |*a| assign(t, index, packets[from..], a);
}

/// Times for `group`'s packets of the stream from `at` on, a last packet on the stream's last page trimmed to its
/// granule.
fn assign(t: *const Track, index: u32, group: []Packet, at: *i64) void {
    for (group) |*p| if (p.track == index) {
        var len = lengthOf(t, p.data) orelse 0;
        if (p.eos) if (p.granule) |g| {
            const end = if (t.codec == .theora) theoraFrames(t, g) else g;
            if (at.* +| len > end) len = @max(0, end -| at.*);
        };
        p.pts_ns = nsOf(t, at.* -| t.pre_skip);
        p.duration_ns = nsOf(t, len);
        at.* +|= len;
    };
}

fn nsOf(t: *const Track, units: i64) i64 {
    const v: i128 = if (t.codec == .theora)
        @divFloor(@as(i128, units) * std.time.ns_per_s * t.fps_den, t.fps_num)
    else
        @divFloor(@as(i128, units) * std.time.ns_per_s, t.rate);
    return @intCast(std.math.clamp(v, std.math.minInt(i64), std.math.maxInt(i64)));
}

const testing = std.testing;

/// ffprobe's listing of a fixture (`testdata/ogg/packets.txt`): stream, pts, duration, size, keyframe.
const Probed = struct { stream: u32, pts: i64, duration: i64, size: usize, key: bool };

fn probed(gpa: std.mem.Allocator, name: []const u8) ![]Probed {
    const all = @embedFile("testdata/ogg/packets.txt");
    var out: std.ArrayList(Probed) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, all, '\n');
    var mine = false;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '#') {
            mine = std.mem.eql(u8, line[2..], name);
            continue;
        }
        if (!mine) continue;
        var f = std.mem.splitScalar(u8, line, ',');
        const stream = try std.fmt.parseInt(u32, f.next().?, 10);
        const pts = try std.fmt.parseInt(i64, f.next().?, 10);
        // ffprobe prints a negative duration as its u32.
        const d = try std.fmt.parseInt(i64, f.next().?, 10);
        const size = try std.fmt.parseInt(usize, f.next().?, 10);
        try out.append(gpa, .{ .stream = stream, .pts = pts, .duration = if (d >= 1 << 31) d - (1 << 32) else d, .size = size, .key = f.next().?[0] == 'K' });
    }
    return out.toOwnedSlice(gpa);
}

/// `fixture`'s packets against ffprobe's: sizes and keyframes always, times in `units` a second where known.
fn expectProbed(comptime fixture: []const u8, units: []const i64) !void {
    var d = try parse(testing.allocator, @embedFile("testdata/ogg/" ++ fixture), .{});
    defer d.deinit();
    const want = try probed(testing.allocator, fixture);
    defer testing.allocator.free(want);
    var seen = [4]usize{ 0, 0, 0, 0 };
    for (want) |w| {
        // The stream's next packet, in file order within the stream.
        var k: usize = 0;
        var n: usize = 0;
        const got = for (d.packets) |p| {
            if (p.track == w.stream) {
                if (n == seen[w.stream]) break p;
                n += 1;
            }
            k += 1;
        } else return error.TestUnexpectedResult;
        seen[w.stream] += 1;
        try testing.expectEqual(w.size, got.data.len);
        try testing.expectEqual(w.key, got.keyframe);
        // Review of #1083: the codecs timed here must be; Vorbis is the one left untimed.
        const timed = switch (d.tracks[w.stream].codec) {
            .opus, .flac, .theora => true,
            else => false,
        };
        try testing.expectEqual(timed, got.pts_ns != null);
        try testing.expectEqual(timed, got.duration_ns != null);
        if (got.pts_ns) |pts| {
            const u = units[w.stream];
            try testing.expectEqual(w.pts, @divFloor(pts * u, std.time.ns_per_s));
            // ffprobe's last Vorbis packets' durations are negative; times known here are never.
            if (w.duration >= 0) try testing.expectEqual(w.duration, @divFloor(got.duration_ns.? * u, std.time.ns_per_s));
        }
    }
    var count = [4]usize{ 0, 0, 0, 0 };
    for (d.packets) |p| count[p.track] += 1;
    try testing.expectEqualSlices(usize, seen[0..d.tracks.len], count[0..d.tracks.len]);
}

test "#990: Ogg Opus: OpusHead read, packets and their times as ffprobe's, the last trimmed by the granule" {
    var d = try parse(testing.allocator, @embedFile("testdata/ogg/opus.opus"), .{});
    defer d.deinit();
    try testing.expectEqual(1, d.tracks.len);
    const t = d.tracks[0];
    try testing.expectEqual(Codec.opus, t.codec);
    try testing.expectEqual(@as(u8, 1), t.channels);
    try testing.expectEqual(@as(u16, 312), t.pre_skip);
    try testing.expectEqual(@as(i64, -6_500_000), d.packets[0].pts_ns.?);
    try expectProbed("opus.opus", &.{48000});
    try expectProbed("opus_short.opus", &.{48000});
}

test "#990: Ogg FLAC and Vorbis: headers read and left out; FLAC's times from its frames, Vorbis's none" {
    try expectProbed("flac.ogg", &.{8000});
    try expectProbed("vorbis.ogg", &.{22050});
    var d = try parse(testing.allocator, @embedFile("testdata/ogg/vorbis.ogg"), .{});
    defer d.deinit();
    try testing.expectEqual(Codec.vorbis, d.tracks[0].codec);
    try testing.expectEqual(@as(u32, 22050), d.tracks[0].rate);
    try testing.expectEqual(@as(u8, 2), d.tracks[0].channels);
    try testing.expect(d.packets[0].pts_ns == null);
    try testing.expectEqual(@as(?i64, 11025), d.packets[d.packets.len - 1].granule);
    var f = try parse(testing.allocator, @embedFile("testdata/ogg/flac.ogg"), .{});
    defer f.deinit();
    try testing.expectEqual(Codec.flac, f.tracks[0].codec);
    try testing.expectEqual(@as(u32, 8000), f.tracks[0].rate);
    try testing.expectEqual(@as(u8, 1), f.tracks[0].channels);
}

test "#990: Theora and Vorbis interleaved: each stream's packets in order, Theora's frames timed by its granule shift" {
    var d = try parse(testing.allocator, @embedFile("testdata/ogg/theora_vorbis.ogg"), .{});
    defer d.deinit();
    try testing.expectEqual(2, d.tracks.len);
    const v = d.tracks[0];
    try testing.expectEqual(Codec.theora, v.codec);
    try testing.expectEqual(Kind.video, v.kind);
    try testing.expectEqual(@as(u32, 64), v.width);
    try testing.expectEqual(@as(u32, 48), v.height);
    try testing.expectEqual(@as(u5, 6), v.shift);
    try expectProbed("theora_vorbis.ogg", &.{ 10, 22050 });
}

test "#990: a chained file: the second stream after the first ends, its own times" {
    var d = try parse(testing.allocator, @embedFile("testdata/ogg/chained.opus"), .{});
    defer d.deinit();
    try testing.expectEqual(2, d.tracks.len);
    try testing.expectEqual(d.tracks[0].serial == d.tracks[1].serial, false);
    var last: [2]?Packet = .{ null, null };
    var counts = [2]usize{ 0, 0 };
    for (d.packets) |p| {
        counts[p.track] += 1;
        last[p.track] = p;
    }
    try testing.expectEqual([2]usize{ 51, 13 }, counts);
    try testing.expectEqual(@as(i64, 11208 * std.time.ns_per_s / 48000), last[1].?.pts_ns.?);
}

test "#990: Opus TOC lengths: every config, frame counts, empty and cut packets" {
    try testing.expectEqual(@as(i64, 480), opusSamples(&.{0 << 3}));
    try testing.expectEqual(@as(i64, 2880), opusSamples(&.{3 << 3}));
    try testing.expectEqual(@as(i64, 960), opusSamples(&.{13 << 3}));
    try testing.expectEqual(@as(i64, 120), opusSamples(&.{16 << 3}));
    try testing.expectEqual(@as(i64, 960), opusSamples(&.{(31 << 3) | 0}));
    try testing.expectEqual(@as(i64, 1920), opusSamples(&.{(31 << 3) | 1}));
    try testing.expectEqual(@as(i64, 5760), opusSamples(&.{ (31 << 3) | 3, 63 })); // 120 ms at most
    try testing.expectEqual(@as(i64, 360), opusSamples(&.{ (16 << 3) | 3, 3 }));
    try testing.expectEqual(@as(i64, 0), opusSamples(&.{(16 << 3) | 3}));
    try testing.expectEqual(@as(i64, 0), opusSamples(""));
}

test "#990: pages lost or damaged: a bad CRC passed over, the packets it cut dropped, the rest read" {
    const good = @embedFile("testdata/ogg/opus.opus");
    var whole = try parse(testing.allocator, good, .{});
    defer whole.deinit();
    // The fourth page's CRC broken: its packets, and one it ends or begins, go; nothing else.
    const bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    var at: usize = 0;
    var n: usize = 0;
    while (pageAt(bad, at)) |p| : (n += 1) {
        if (n == 3) {
            bad[at + 22] ^= 1;
            break;
        }
        at = p.next;
    }
    var d = try parse(testing.allocator, bad, .{});
    defer d.deinit();
    try testing.expect(d.packets.len < whole.packets.len and d.packets.len > whole.packets.len / 2);
    for (d.packets) |p| try testing.expect(p.data.len > 0);
    try testing.expectError(error.Unsupported, parse(testing.allocator, "OggS", .{}));
    try testing.expectError(error.Unsupported, parse(testing.allocator, "RIFF....WAVE", .{}));
}

test "#990: byte flips past the CRC: each page's checksum worked out again, so the flipped bytes are read" {
    const gpa = testing.allocator;
    inline for (.{ "opus.opus", "flac.ogg", "theora_vorbis.ogg" }) |name| {
        const bytes = @embedFile("testdata/ogg/" ++ name);
        const copy = try gpa.dupe(u8, bytes);
        defer gpa.free(copy);
        for (0..copy.len) |k| for ([_]u8{ 0x01, 0x10, 0x80, 0xff }) |m| {
            copy[k] ^= m;
            // Every page's CRC made right again for the bytes as they are now.
            var at: usize = 0;
            while (at + 27 <= copy.len and std.mem.eql(u8, copy[at..][0..4], "OggS")) {
                const n: usize = copy[at + 26];
                if (at + 27 + n > copy.len) break;
                var size: usize = 0;
                for (copy[at + 27 ..][0..n]) |l| size += l;
                const end = at + 27 + n + size;
                if (end > copy.len) break;
                @memset(copy[at + 22 ..][0..4], 0);
                var c = crc.init();
                c.update(copy[at..end]);
                std.mem.writeInt(u32, copy[at + 22 ..][0..4], c.final(), .little);
                at = end;
            }
            if (parse(gpa, copy, .{})) |dd| {
                var d = dd;
                for (d.packets) |p| _ = p.data.len;
                d.deinit();
            } else |_| {}
            @memcpy(copy, bytes);
        };
    }
}

test "#990: hostile files: every prefix and byte flip of each fixture, and out of memory" {
    const gpa = testing.allocator;
    inline for (.{ "opus.opus", "vorbis.ogg", "flac.ogg", "theora_vorbis.ogg", "chained.opus" }) |name| {
        const bytes = @embedFile("testdata/ogg/" ++ name);
        for (0..bytes.len) |k| {
            var d = parse(gpa, bytes[0..k], .{}) catch continue;
            d.deinit();
        }
        const copy = try gpa.dupe(u8, bytes);
        defer gpa.free(copy);
        for (0..copy.len) |k| for ([_]u8{ 0x01, 0x80, 0xff }) |m| {
            copy[k] ^= m;
            if (parse(gpa, copy, .{})) |dd| {
                var d = dd;
                for (d.packets) |p| _ = p.data.len;
                d.deinit();
            } else |_| {}
            copy[k] ^= m;
        };
    }
    try testing.expectError(error.TooLarge, parse(gpa, @embedFile("testdata/ogg/opus.opus"), .{ .max_packets = 3 }));
    var only = try parse(gpa, @embedFile("testdata/ogg/theora_vorbis.ogg"), .{ .max_tracks = 1 });
    defer only.deinit();
    try testing.expectEqual(1, only.tracks.len);
    // Out of memory at each allocation, resizes failing too (an arena grows in place depending on what came before).
    var n: usize = 0;
    while (true) : (n += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = n, .resize_fail_index = 0 });
        var d = parse(failing.allocator(), @embedFile("testdata/ogg/theora_vorbis.ogg"), .{}) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        d.deinit();
        break;
    }
}

/// Test-only: an Ogg page, its CRC worked out, appended to `out`.
fn testPage(out: *std.ArrayList(u8), serial: u32, seq: u32, flags: u8, granule: i64, lacing: []const u8, body: []const u8) !void {
    const at = out.items.len;
    try out.appendSlice(testing.allocator, "OggS");
    try out.appendSlice(testing.allocator, &.{ 0, flags });
    var b: [8]u8 = undefined;
    std.mem.writeInt(i64, &b, granule, .little);
    try out.appendSlice(testing.allocator, &b);
    std.mem.writeInt(u32, b[0..4], serial, .little);
    try out.appendSlice(testing.allocator, b[0..4]);
    std.mem.writeInt(u32, b[0..4], seq, .little);
    try out.appendSlice(testing.allocator, b[0..4]);
    try out.appendSlice(testing.allocator, &.{ 0, 0, 0, 0, @intCast(lacing.len) });
    try out.appendSlice(testing.allocator, lacing);
    try out.appendSlice(testing.allocator, body);
    var c = crc.init();
    c.update(out.items[at..]);
    std.mem.writeInt(u32, out.items[at + 22 ..][0..4], c.final(), .little);
}

const test_head = "OpusHead\x01\x01\x38\x01\x80\xbb\x00\x00\x00\x00\x00";

/// Test-only: an Opus stream whose third page ends packet A (100 bytes) and begins B (255 bytes, then 50 on the
/// fourth page), which also holds C (20 bytes). `fourth` says how the fourth page comes.
fn testStream(out: *std.ArrayList(u8), fourth: struct { seq: u32 = 3, flags: u8 = 1, granule: i64 = 960 * 3 + 312 }) !void {
    var body: [400]u8 = undefined;
    @memset(&body, 0xF8); // CELT 20 ms, one frame
    try testPage(out, 7, 0, 2, 0, &.{test_head.len}, test_head);
    try testPage(out, 7, 1, 0, 0, &.{16}, "OpusTags\x00\x00\x00\x00\x00\x00\x00\x00");
    try testPage(out, 7, 2, 0, 960 + 312, &.{ 100, 255 }, body[0..355]);
    try testPage(out, 7, fourth.seq, fourth.flags | 4, fourth.granule, &.{ 50, 20 }, body[0..70]);
}

test "#990: a packet across pages joined; a page lost or not marked as going on drops the part it cut" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testStream(&out, .{});
    var d = try parse(testing.allocator, out.items, .{});
    defer d.deinit();
    try testing.expectEqual(3, d.packets.len);
    try testing.expectEqual(@as(usize, 305), d.packets[1].data.len);
    try testing.expectEqual(@as(?i64, 960 + 312), d.packets[0].granule);
    try testing.expectEqual(@as(?i64, null), d.packets[1].granule);
    try testing.expectEqual(@as(i64, 40 * std.time.ns_per_ms), d.packets[2].pts_ns.?);
    // The fourth page a page later than it should be: B's rest dropped, C kept.
    out.clearRetainingCapacity();
    try testStream(&out, .{ .seq = 4 });
    var lost = try parse(testing.allocator, out.items, .{});
    defer lost.deinit();
    try testing.expectEqual(2, lost.packets.len);
    try testing.expectEqual(@as(usize, 20), lost.packets[1].data.len);
    // Not marked as going on: B's start dropped, its 50 bytes a packet of their own.
    out.clearRetainingCapacity();
    try testStream(&out, .{ .flags = 0 });
    var fresh = try parse(testing.allocator, out.items, .{});
    defer fresh.deinit();
    try testing.expectEqual(3, fresh.packets.len);
    try testing.expectEqual(@as(usize, 50), fresh.packets[1].data.len);
    // A granule of -1 says no packet ended: none taken as one.
    out.clearRetainingCapacity();
    try testStream(&out, .{ .granule = -1 });
    var none = try parse(testing.allocator, out.items, .{});
    defer none.deinit();
    try testing.expectEqual(@as(?i64, null), none.packets[2].granule);
}

test "review of #1083: times after a lost page start again from the next page's granule" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const head = "OpusHead\x01\x01\x00\x00\x80\xbb\x00\x00\x00\x00\x00"; // no pre-skip
    const celt: [1]u8 = .{0xF8}; // 20 ms
    try testPage(&out, 7, 0, 2, 0, &.{head.len}, head);
    try testPage(&out, 7, 1, 0, 0, &.{16}, "OpusTags\x00\x00\x00\x00\x00\x00\x00\x00");
    try testPage(&out, 7, 2, 0, 960, &.{1}, &celt);
    // Page 3, the packet ending at 1920, lost.
    try testPage(&out, 7, 4, 4, 2880, &.{1}, &celt);
    var d = try parse(testing.allocator, out.items, .{});
    defer d.deinit();
    try testing.expectEqual(2, d.packets.len);
    try testing.expectEqual(@as(i64, 0), d.packets[0].pts_ns.?);
    try testing.expectEqual(@as(i64, 40 * std.time.ns_per_ms), d.packets[1].pts_ns.?);
}

test "#990: a page going on with nothing begun drops its first part; pages after a stream's end passed over" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testPage(&out, 7, 0, 2, 0, &.{test_head.len}, test_head);
    try testPage(&out, 7, 1, 0, 0, &.{16}, "OpusTags\x00\x00\x00\x00\x00\x00\x00\x00");
    const celt: [40]u8 = @splat(0xF8);
    try testPage(&out, 7, 2, 1, 960 + 312, &.{ 30, 10 }, &celt);
    try testPage(&out, 7, 3, 4, 1920 + 312, &.{12}, celt[0..12]);
    try testPage(&out, 7, 4, 0, 2880 + 312, &.{9}, celt[0..9]);
    var d = try parse(testing.allocator, out.items, .{});
    defer d.deinit();
    try testing.expectEqual(2, d.packets.len);
    try testing.expectEqual(@as(usize, 10), d.packets[0].data.len);
    try testing.expectEqual(@as(usize, 12), d.packets[1].data.len);
}

test "#990: headers: OpusHead's channels for family 0, Theora's granule shift past a byte, old Theora's frames from 0" {
    var t: Track = .{ .serial = 1, .codec = .unknown, .kind = .other, .head = "" };
    header(&t, "OpusHead\x01\x03\x38\x01\x80\xbb\x00\x00\x00\x00\x00");
    try testing.expectEqual(Codec.unknown, t.codec); // family 0 holds at most two
    header(&t, test_head);
    try testing.expectEqual(Codec.opus, t.codec);
    var th: [42]u8 = @splat(0);
    @memcpy(th[0..7], "\x80theora");
    th[7] = 3;
    th[8] = 2;
    th[9] = 0; // 3.2.0: granules count from frame 0
    std.mem.writeInt(u32, th[22..26], 25, .big);
    std.mem.writeInt(u32, th[26..30], 1, .big);
    th[40] = (63 << 2) | (10 >> 3);
    th[41] = (10 & 7) << 5;
    header(&t, &th);
    try testing.expectEqual(Codec.theora, t.codec);
    try testing.expectEqual(@as(u5, 10), t.shift);
    try testing.expect(!t.granule_from_one);
    try testing.expectEqual(@as(i64, (3 + 5) + 1), theoraFrames(&t, (3 << 10) | 5));
}

test "#990: FLAC block sizes by code; Opus code 2; sniffing wants a stream's first page" {
    try testing.expectEqual(@as(?i64, 192), flacBlock(&.{ 0xff, 0xf8, 0x10, 0, 0 }));
    try testing.expectEqual(@as(?i64, 1152), flacBlock(&.{ 0xff, 0xf8, 0x30, 0, 0 }));
    try testing.expectEqual(@as(?i64, 4608), flacBlock(&.{ 0xff, 0xf8, 0x50, 0, 0 }));
    try testing.expectEqual(@as(?i64, 256), flacBlock(&.{ 0xff, 0xf8, 0x80, 0, 0 }));
    try testing.expectEqual(@as(?i64, 100), flacBlock(&.{ 0xff, 0xf9, 0x60, 0, 0x05, 99 }));
    try testing.expectEqual(@as(?i64, 1000), flacBlock(&.{ 0xff, 0xf9, 0x70, 0, 0xc3, 0x80, 0x03, 0xe7 }));
    try testing.expectEqual(@as(?i64, null), flacBlock(&.{ 0xff, 0xf9, 0x70, 0, 0xc3, 0x80, 0x03 }));
    try testing.expectEqual(@as(?i64, null), flacBlock(&.{ 0xff, 0xf8, 0x00, 0, 0 }));
    // Cut before the coded number: none, never a read past the packet.
    try testing.expectEqual(@as(?i64, null), flacBlock(&.{ 0xff, 0xf8, 0x60, 0 }));
    try testing.expectEqual(@as(?i64, null), flacBlock(&.{ 0xff, 0xf8, 0x70, 0 }));
    try testing.expectEqual(@as(?i64, null), flacBlock(&.{ 0xff, 0xf0, 0x10, 0, 0 }));
    try testing.expectEqual(@as(i64, 1920), opusSamples(&.{(31 << 3) | 2}));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testPage(&out, 7, 0, 0, 0, &.{test_head.len}, test_head);
    try testing.expect(!sniff(out.items)); // not a stream's first page
    out.items[5] = 2;
    try testing.expect(sniff(out.items));
    out.items[4] = 1;
    try testing.expect(!sniff(out.items)); // version 1
}
