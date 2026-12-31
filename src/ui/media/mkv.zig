// SPDX-License-Identifier: MIT

//! #984: Matroska and WebM (`zui.media.mkv`): the EBML structure (RFC 8794) and Matroska's elements (RFC 9559) a
//! player needs: the EBML header's DocType, the Segment's Info (TimestampScale, Duration), its Tracks (number, type,
//! codec ID and private data, codec delay, default duration, a video's pixels, an audio track's rate and channels,
//! content encodings), and its Clusters' SimpleBlocks and BlockGroups, laced or not (Xiph, EBML, fixed), as packets
//! in file order with their times in nanoseconds; live streams' clusters of unknown size.
//!
//! Everything is read once, checked against the bytes: a variable-length integer past 8 bytes, an element larger
//! than what holds it, lacing that doesn't add up, a timestamp past what nanoseconds hold: `Malformed`. Packets
//! borrow the bytes. A track whose content is compressed or encrypted (ContentEncodings) is listed with `encoded`
//! set and its packets left out.
//!
//! ponytail: Cues, SeekHead, Chapters, Tags and Attachments skipped (every packet is indexed as it's read, so seeking
//! needs no cues); one Segment; no EBML MaxIDLength other than 4 or MaxSizeLength other than 8 checked.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc8794, https://www.rfc-editor.org/rfc/rfc9559,
//! https://www.webmproject.org/docs/container/

const std = @import("std");

/// `parse`'s errors: a broken file, another format, past the limits, out of memory.
pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// What a file may hold before `parse` refuses it.
pub const Limits = struct {
    /// Packets at most (laced frames each one); past it `TooLarge`.
    max_packets: usize = 1 << 20,
    /// Tracks at most; past it `Malformed`.
    max_tracks: usize = 64,
};

/// The EBML header's DocType.
pub const DocType = enum { matroska, webm };

/// What a track carries (TrackType).
pub const Kind = enum { video, audio, subtitle, other };

/// A TrackEntry: its number, kind, codec and what the codec needs.
pub const Track = struct {
    number: u64,
    kind: Kind,
    /// "V_VP8", "A_OPUS", "S_TEXT/UTF8"... (borrowed).
    codec_id: []const u8 = "",
    /// CodecPrivate (borrowed): a decoder's setup.
    private: []const u8 = "",
    /// Subtracted from each packet's time (CodecDelay), ns.
    codec_delay_ns: u64 = 0,
    /// A frame's length when every frame lasts as long (DefaultDuration), ns; 0 unknown.
    default_duration_ns: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    sample_rate: f64 = 0,
    channels: u32 = 0,
    /// Compressed or encrypted: its packets aren't given.
    encoded: bool = false,
};

/// A frame: its track, time and bytes (the file's).
pub const Packet = struct {
    /// Its track's number.
    track: u64,
    /// When it's played, ns (the block's time less the track's codec delay).
    pts_ns: i64,
    keyframe: bool,
    /// The frame's bytes (borrowed).
    data: []const u8,
    /// #995: how long it lasts, ns, when its BlockGroup says (BlockDuration): a subtitle's.
    duration_ns: ?i64 = null,
    /// #990: padding at its end to drop, ns, when its BlockGroup says (DiscardPadding): an audio track's last
    /// frame cut to the stream's length.
    discard_ns: i64 = 0,
};

/// A file's tracks and packets; `deinit` frees them.
pub const Demuxed = struct {
    doc_type: DocType,
    tracks: []Track,
    packets: []Packet,
    /// The Segment's Duration in ns, as the file says (it may lie: use the packets).
    duration_ns: ?i64,

    /// Frees the tracks and packets (not the bytes they borrow).
    pub fn deinit(d: *Demuxed, gpa: std.mem.Allocator) void {
        gpa.free(d.tracks);
        gpa.free(d.packets);
    }

    /// The track of a TrackNumber, null none.
    pub fn track(d: *const Demuxed, number: u64) ?*const Track {
        for (d.tracks) |*t| if (t.number == number) return t;
        return null;
    }
};

const id = struct {
    const ebml = 0x1A45DFA3;
    const doc_type = 0x4282;
    const doc_type_read_version = 0x4285;
    const segment = 0x18538067;
    const info = 0x1549A966;
    const timestamp_scale = 0x2AD7B1;
    const duration = 0x4489;
    const tracks = 0x1654AE6B;
    const track_entry = 0xAE;
    const track_number = 0xD7;
    const track_type = 0x83;
    const codec_id = 0x86;
    const codec_private = 0x63A2;
    const codec_delay = 0x56AA;
    const default_duration = 0x23E383;
    const video = 0xE0;
    const pixel_width = 0xB0;
    const pixel_height = 0xBA;
    const audio = 0xE1;
    const sampling_frequency = 0xB5;
    const channels = 0x9F;
    const content_encodings = 0x6D80;
    const cluster = 0x1F43B675;
    const timestamp = 0xE7;
    const simple_block = 0xA3;
    const block_group = 0xA0;
    const block = 0xA1;
    const reference_block = 0xFB;
    const block_duration = 0x9B;
    const discard_padding = 0x75A2;
    const cues = 0x1C53BB6B;
    const seek_head = 0x114D9B74;
    const chapters = 0x1043A770;
    const tags = 0x1254C367;
    const attachments = 0x1941A469;
};

/// The Segment's own children: one of these ends a cluster of unknown size.
fn segmentLevel(e: u32) bool {
    return switch (e) {
        id.cluster, id.info, id.tracks, id.cues, id.seek_head, id.chapters, id.tags, id.attachments => true,
        else => false,
    };
}

/// Whether `bytes` start with an EBML header naming Matroska or WebM.
pub fn sniff(bytes: []const u8) ?DocType {
    var r: Reader = .{ .bytes = bytes };
    const e = r.element(bytes.len) catch return null;
    if (e.id != id.ebml) return null;
    return docTypeOf(bytes[e.start..e.end]) catch null;
}

fn docTypeOf(header: []const u8) Error!DocType {
    var r: Reader = .{ .bytes = header };
    var found: ?DocType = null;
    while (r.at < header.len) {
        const e = try r.element(header.len);
        switch (e.id) {
            id.doc_type => {
                // A string, NUL padding allowed at its end.
                const s = std.mem.trimEnd(u8, header[e.start..e.end], "\x00");
                found = if (std.mem.eql(u8, s, "webm")) .webm else if (std.mem.eql(u8, s, "matroska")) .matroska else return error.Unsupported;
            },
            // Versions past 4 may change what elements mean.
            id.doc_type_read_version => if (try uint(header[e.start..e.end]) > 4) return error.Unsupported,
            else => {},
        }
        r.at = e.end;
    }
    return found orelse error.Malformed;
}

const Element = struct { id: u32, start: usize, end: usize, unknown: bool };

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    /// A variable-length integer: its length from its first byte's leading zeros (at most 8), the marker bit kept
    /// for an ID and taken off for a size. `all_ones`: a size of every value bit set, "unknown".
    fn vint(r: *Reader, comptime keep_marker: bool) Error!struct { value: u64, len: u4, all_ones: bool } {
        if (r.at >= r.bytes.len) return error.Malformed;
        const first = r.bytes[r.at];
        if (first == 0) return error.Malformed; // past 8 bytes
        const len: u4 = @intCast(@clz(first) + 1);
        if (r.bytes.len - r.at < len) return error.Malformed;
        var v: u64 = if (keep_marker) first else first & (@as(u8, 0x7F) >> @intCast(len - 1));
        for (r.bytes[r.at + 1 ..][0 .. len - 1]) |b| v = v << 8 | b;
        r.at += len;
        const ones: u64 = (@as(u64, 1) << @intCast(7 * @as(u6, len))) - 1;
        return .{ .value = v, .len = len, .all_ones = !keep_marker and v == ones };
    }

    /// The element at `at`, ending at most at `limit`; one of unknown size runs to `limit`.
    fn element(r: *Reader, limit: usize) Error!Element {
        const i = try r.vint(true);
        if (i.len > 4) return error.Malformed; // IDs are at most 4 bytes
        const s = try r.vint(false);
        const start = r.at;
        if (start > limit) return error.Malformed;
        if (s.all_ones) return .{ .id = @intCast(i.value), .start = start, .end = limit, .unknown = true };
        if (s.value > limit - start) return error.Malformed;
        return .{ .id = @intCast(i.value), .start = start, .end = start + @as(usize, @intCast(s.value)), .unknown = false };
    }
};

fn uint(b: []const u8) Error!u64 {
    if (b.len > 8) return error.Malformed;
    var v: u64 = 0;
    for (b) |x| v = v << 8 | x;
    return v;
}

/// A signed integer element: big-endian two's complement, at most 8 bytes, none 0.
fn sint(b: []const u8) Error!i64 {
    if (b.len == 0) return 0;
    const v = try uint(b);
    const bits: u7 = @intCast(b.len * 8);
    if (bits == 64) return @bitCast(v);
    const sign = @as(u64, 1) << @intCast(bits - 1);
    return @as(i64, @intCast(v ^ sign)) - @as(i64, @intCast(sign));
}

fn float(b: []const u8) Error!f64 {
    return switch (b.len) {
        0 => 0,
        4 => @as(f32, @bitCast(std.mem.readInt(u32, b[0..4], .big))),
        8 => @bitCast(std.mem.readInt(u64, b[0..8], .big)),
        else => error.Malformed,
    };
}

/// Reads `bytes`: the EBML header, then the first Segment's tracks and packets.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!Demuxed {
    var r: Reader = .{ .bytes = bytes };
    const head = try r.element(bytes.len);
    if (head.id != id.ebml or head.unknown) return error.Malformed;
    const doc_type = try docTypeOf(bytes[head.start..head.end]);
    r.at = head.end;
    // The Segment, past any other top-level element (Void).
    const seg = while (r.at < bytes.len) {
        const e = try r.element(bytes.len);
        if (e.id == id.segment) break e;
        if (e.unknown) return error.Malformed;
        r.at = e.end;
    } else return error.Malformed;

    var p: Parser = .{ .gpa = gpa, .bytes = bytes, .limits = limits };
    errdefer {
        p.tracks.deinit(gpa);
        p.packets.deinit(gpa);
    }
    // Review of #1083: RFC 9559 §6.1 lets Info and Tracks follow the first Cluster (a SeekHead says where), so
    // a first pass reads them, clusters walked past, and a second turns clusters into packets.
    inline for (.{ true, false }) |first_pass| {
        p.walking = first_pass;
        r.at = seg.start;
        while (r.at < seg.end) {
            const e = try r.element(seg.end);
            switch (e.id) {
                id.info => if (first_pass) try p.info(e),
                id.tracks => if (first_pass) try p.trackList(e),
                id.cluster => {
                    const end = try p.cluster(e);
                    r.at = end;
                    continue;
                },
                else => if (e.unknown) return error.Malformed,
            }
            r.at = e.end;
        }
    }
    const tracks = try p.tracks.toOwnedSlice(gpa);
    errdefer gpa.free(tracks);
    return .{
        .doc_type = doc_type,
        .tracks = tracks,
        .packets = try p.packets.toOwnedSlice(gpa),
        .duration_ns = p.duration_ns,
    };
}

const Parser = struct {
    gpa: std.mem.Allocator,
    bytes: []const u8,
    limits: Limits,
    scale: u64 = 1_000_000,
    duration_ns: ?i64 = null,
    duration_ticks: ?f64 = null,
    tracks: std.ArrayList(Track) = .empty,
    packets: std.ArrayList(Packet) = .empty,
    /// The first pass over the Segment: clusters walked for their ends, their blocks not read.
    walking: bool = false,

    fn info(p: *Parser, e: Element) Error!void {
        var r: Reader = .{ .bytes = p.bytes, .at = e.start };
        while (r.at < e.end) {
            const c = try r.element(e.end);
            const b = p.bytes[c.start..c.end];
            switch (c.id) {
                id.timestamp_scale => {
                    const s = try uint(b);
                    if (s == 0) return error.Malformed;
                    p.scale = s;
                },
                id.duration => p.duration_ticks = try float(b),
                else => {},
            }
            r.at = c.end;
        }
        // Duration counts in the scale, whichever came first.
        if (p.duration_ticks) |d| {
            const ns = d * @as(f64, @floatFromInt(p.scale));
            p.duration_ns = if (std.math.isFinite(ns) and ns >= 0 and ns < 9e18) @intFromFloat(ns) else null;
        }
    }

    fn trackList(p: *Parser, e: Element) Error!void {
        var r: Reader = .{ .bytes = p.bytes, .at = e.start };
        while (r.at < e.end) {
            const c = try r.element(e.end);
            if (c.id == id.track_entry) {
                if (p.tracks.items.len >= p.limits.max_tracks) return error.Malformed;
                const t = try p.trackEntry(c);
                for (p.tracks.items) |o| if (o.number == t.number) return error.Malformed;
                try p.tracks.append(p.gpa, t);
            }
            r.at = c.end;
        }
    }

    fn trackEntry(p: *Parser, e: Element) Error!Track {
        var t: Track = .{ .number = 0, .kind = .other };
        var r: Reader = .{ .bytes = p.bytes, .at = e.start };
        while (r.at < e.end) {
            const c = try r.element(e.end);
            const b = p.bytes[c.start..c.end];
            switch (c.id) {
                id.track_number => t.number = try uint(b),
                id.track_type => t.kind = switch (try uint(b)) {
                    1 => .video,
                    2 => .audio,
                    0x11 => .subtitle,
                    else => .other,
                },
                id.codec_id => t.codec_id = std.mem.trimEnd(u8, b, "\x00"),
                id.codec_private => t.private = b,
                id.codec_delay => t.codec_delay_ns = try uint(b),
                id.default_duration => t.default_duration_ns = try uint(b),
                id.content_encodings => t.encoded = true,
                id.video => try p.sub(c, &t, video),
                id.audio => try p.sub(c, &t, audio),
                else => {},
            }
            r.at = c.end;
        }
        if (t.number == 0) return error.Malformed;
        return t;
    }

    fn sub(p: *Parser, e: Element, t: *Track, comptime f: fn (*Track, u32, []const u8) Error!void) Error!void {
        var r: Reader = .{ .bytes = p.bytes, .at = e.start };
        while (r.at < e.end) {
            const c = try r.element(e.end);
            try f(t, c.id, p.bytes[c.start..c.end]);
            r.at = c.end;
        }
    }

    fn video(t: *Track, e: u32, b: []const u8) Error!void {
        switch (e) {
            id.pixel_width => t.width = std.math.cast(u32, try uint(b)) orelse return error.Malformed,
            id.pixel_height => t.height = std.math.cast(u32, try uint(b)) orelse return error.Malformed,
            else => {},
        }
    }

    fn audio(t: *Track, e: u32, b: []const u8) Error!void {
        switch (e) {
            id.sampling_frequency => {
                const f = try float(b);
                t.sample_rate = if (std.math.isFinite(f) and f > 0) f else 0;
            },
            id.channels => t.channels = std.math.cast(u32, try uint(b)) orelse return error.Malformed,
            else => {},
        }
    }

    /// A cluster's blocks; where it ends (an unknown size: at the next Segment-level element).
    fn cluster(p: *Parser, e: Element) Error!usize {
        var r: Reader = .{ .bytes = p.bytes, .at = e.start };
        var ts: ?u64 = null;
        while (r.at < e.end) {
            const here = r.at;
            const c = try r.element(e.end);
            if (e.unknown and segmentLevel(c.id)) return here;
            if (c.unknown) return error.Malformed;
            const b = p.bytes[c.start..c.end];
            if (!p.walking) switch (c.id) {
                id.timestamp => ts = try uint(b),
                id.simple_block => try p.block(b, ts orelse return error.Malformed, null),
                id.block_group => try p.group(c, ts orelse return error.Malformed),
                else => {},
            };
            r.at = c.end;
        }
        return e.end;
    }

    fn group(p: *Parser, e: Element, ts: u64) Error!void {
        var r: Reader = .{ .bytes = p.bytes, .at = e.start };
        var body: ?[]const u8 = null;
        var referenced = false;
        var ticks: ?u64 = null;
        var discard: i64 = 0;
        while (r.at < e.end) {
            const c = try r.element(e.end);
            switch (c.id) {
                id.block => body = p.bytes[c.start..c.end],
                id.reference_block => referenced = true,
                id.block_duration => ticks = try uint(p.bytes[c.start..c.end]),
                id.discard_padding => discard = try sint(p.bytes[c.start..c.end]),
                else => {},
            }
            r.at = c.end;
        }
        const first = p.packets.items.len;
        // A Block's keyframe: no ReferenceBlock in its group.
        try p.block(body orelse return error.Malformed, ts, !referenced);
        // Its duration (in the scale), past an i64 of ns none.
        // Its padding: the block's last frame's.
        if (discard != 0 and p.packets.items.len > first) p.packets.items[p.packets.items.len - 1].discard_ns = discard;
        if (ticks) |d| {
            const ns = std.math.cast(i64, std.math.mul(u128, d, p.scale) catch return) orelse return;
            for (p.packets.items[first..]) |*pk| pk.duration_ns = ns;
        }
    }

    /// A block's frames as packets; `keyframe` a BlockGroup's (null: the SimpleBlock's flag).
    fn block(p: *Parser, b: []const u8, cluster_ts: u64, keyframe: ?bool) Error!void {
        var r: Reader = .{ .bytes = b };
        const number = (try r.vint(false)).value;
        if (b.len - r.at < 3) return error.Malformed;
        const rel = std.mem.readInt(i16, b[r.at..][0..2], .big);
        const flags = b[r.at + 2];
        r.at += 3;
        const t = for (p.tracks.items) |*t| {
            if (t.number == number) break t;
        } else return; // a block of a track not listed: skipped
        if (t.encoded) return;
        // Review of #984: a timestamp and a scale each up to 2^64 overflow even an i128 when multiplied.
        const ticks: i128 = @as(i128, cluster_ts) + rel;
        const scaled = std.math.mul(i128, ticks, p.scale) catch return error.Malformed;
        const ns = std.math.cast(i64, scaled - t.codec_delay_ns) orelse return error.Malformed;
        const key = keyframe orelse (flags & 0x80 != 0);
        const lacing: u2 = @intCast(flags >> 1 & 3);
        const rest = b[r.at..];
        if (lacing == 0) return p.add(.{ .track = number, .pts_ns = ns, .keyframe = key, .data = rest });
        if (rest.len < 1) return error.Malformed;
        const n = @as(usize, rest[0]) + 1;
        // Review of #984: one frame laced has no sizes; it's the rest.
        if (n == 1) return p.add(.{ .track = number, .pts_ns = ns, .keyframe = key, .data = rest[1..] });
        var sizes: [256]usize = undefined;
        var lr: Reader = .{ .bytes = rest, .at = 1 };
        switch (lacing) {
            1 => for (sizes[0 .. n - 1]) |*s| { // Xiph: each size in bytes of 255 and a last under it
                s.* = 0;
                while (true) {
                    if (lr.at >= rest.len) return error.Malformed;
                    const x = rest[lr.at];
                    lr.at += 1;
                    s.* += x;
                    if (x != 255) break;
                }
            },
            3 => { // EBML: the first size, then signed differences
                const first = try lr.vint(false);
                sizes[0] = std.math.cast(usize, first.value) orelse return error.Malformed;
                for (sizes[1 .. n - 1], 0..) |*s, k| {
                    const d = try lr.vint(false);
                    const bias: i64 = (@as(i64, 1) << @intCast(7 * @as(u6, d.len) - 1)) - 1;
                    const v = @as(i64, @intCast(d.value)) - bias + @as(i64, @intCast(sizes[k]));
                    s.* = std.math.cast(usize, v) orelse return error.Malformed;
                }
            },
            2 => { // fixed: the rest in equal parts
                const left = rest.len - 1;
                if (left % n != 0) return error.Malformed;
                for (sizes[0 .. n - 1]) |*s| s.* = left / n;
            },
            0 => unreachable,
        }
        var at = lr.at;
        // Review of #1083: each frame a DefaultDuration after the one before (none: all at the block's time,
        // ponytail: a BlockDuration over the frames not spread).
        // Review of #1083: the last frame's time checked first: past an i64 of ns `Malformed`, never clamped.
        const step: i128 = t.default_duration_ns;
        _ = std.math.cast(i64, @as(i128, ns) + step * @as(i128, @intCast(n - 1))) orelse return error.Malformed;
        for (sizes[0 .. n - 1], 0..) |s, k| {
            if (rest.len - at < s) return error.Malformed;
            try p.add(.{ .track = number, .pts_ns = @intCast(@as(i128, ns) + step * @as(i128, @intCast(k))), .keyframe = key, .data = rest[at..][0..s] });
            at += s;
        }
        try p.add(.{ .track = number, .pts_ns = @intCast(@as(i128, ns) + step * @as(i128, @intCast(n - 1))), .keyframe = key, .data = rest[at..] });
    }

    fn add(p: *Parser, pk: Packet) Error!void {
        if (p.packets.items.len >= p.limits.max_packets) return error.TooLarge;
        try p.packets.append(p.gpa, pk);
    }
};

const testing = std.testing;

test "#990: signed integer elements: two's complement of any width" {
    try testing.expectEqual(@as(i64, 0), try sint(""));
    try testing.expectEqual(@as(i64, -1), try sint("\xff"));
    try testing.expectEqual(@as(i64, 127), try sint("\x7f"));
    try testing.expectEqual(@as(i64, -32768), try sint("\x80\x00"));
    try testing.expectEqual(@as(i64, 6_500_000), try sint("\x63\x2e\xa0"));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try sint("\x80\x00\x00\x00\x00\x00\x00\x00"));
    try testing.expectError(error.Malformed, sint("\x00\x00\x00\x00\x00\x00\x00\x00\x00"));
}

/// The fixture's packets as ffprobe listed them (`testdata/mkv/packets.txt`), for `name`'s.
fn expectLikeFfprobe(d: *const Demuxed, name: []const u8) !void {
    const listing = @embedFile("testdata/mkv/packets.txt");
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    // ffprobe numbers streams from 0 in track order; its packets are in file order as ours.
    var i: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, f.next().?, name)) continue;
        const stream = try std.fmt.parseInt(usize, f.next().?, 10);
        const pts_ms = try std.fmt.parseInt(i64, f.next().?, 10);
        const key = f.next().?[0] == '1';
        const size = try std.fmt.parseInt(usize, f.next().?, 10);
        try testing.expect(i < d.packets.len);
        const pk = d.packets[i];
        try testing.expectEqual(d.tracks[stream].number, pk.track);
        // ffmpeg takes the codec delay off in whole milliseconds, rounded half away from zero (6.5 ms is 7): ours
        // is exact, so compared as it would be.
        const t = d.track(pk.track).?;
        const block_ms = @divTrunc(pk.pts_ns + @as(i64, @intCast(t.codec_delay_ns)), std.time.ns_per_ms);
        const delay_ms: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(t.codec_delay_ns)) / std.time.ns_per_ms));
        try testing.expectEqual(pts_ms, block_ms - delay_ms);
        try testing.expectEqual(key, pk.keyframe);
        // A WebVTT block is its cue's identifier, settings and payload, a line each (RFC 9559's codec mapping);
        // ffprobe counts the payload. The subtitles story parses them (#995).
        var data = pk.data;
        if (std.mem.indexOf(u8, t.codec_id, "WEBVTT") != null) for (0..2) |_| {
            data = data[(std.mem.indexOfScalar(u8, data, '\n') orelse return error.TestUnexpectedResult) + 1 ..];
        };
        try testing.expectEqual(size, data.len);
        i += 1;
    }
    try testing.expectEqual(i, d.packets.len);
}

test "#984: a WebM of VP8 and Opus: its tracks, and its packets as ffprobe lists them" {
    const bytes = @embedFile("testdata/mkv/vp8_opus.webm");
    try testing.expectEqual(DocType.webm, sniff(bytes).?);
    var d = try parse(testing.allocator, bytes, .{});
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), d.tracks.len);
    try testing.expectEqual(Kind.video, d.tracks[0].kind);
    try testing.expectEqualStrings("V_VP8", d.tracks[0].codec_id);
    try testing.expectEqual(@as(u32, 64), d.tracks[0].width);
    try testing.expectEqual(@as(u32, 48), d.tracks[0].height);
    try testing.expectEqual(Kind.audio, d.tracks[1].kind);
    try testing.expectEqualStrings("A_OPUS", d.tracks[1].codec_id);
    try testing.expectEqual(@as(f64, 48000), d.tracks[1].sample_rate);
    try testing.expect(std.mem.startsWith(u8, d.tracks[1].private, "OpusHead"));
    try expectLikeFfprobe(&d, "vp8_opus.webm");
}

test "#984: subtitles in Matroska (SRT) and WebM (WebVTT); a live stream's clusters of unknown size" {
    inline for (.{ .{ "srt.mkv", "S_TEXT/UTF8", DocType.matroska }, .{ "vtt.webm", "D_WEBVTT/SUBTITLES", DocType.webm }, .{ "live.webm", "", DocType.webm } }) |c| {
        const bytes = @embedFile("testdata/mkv/" ++ c[0]);
        var d = try parse(testing.allocator, bytes, .{});
        defer d.deinit(testing.allocator);
        try testing.expectEqual(c[2], d.doc_type);
        if (c[1].len > 0) {
            try testing.expectEqual(Kind.subtitle, d.tracks[1].kind);
            try testing.expectEqualStrings(c[1], d.tracks[1].codec_id);
        }
        try expectLikeFfprobe(&d, c[0]);
    }
    var d = try parse(testing.allocator, @embedFile("testdata/mkv/srt.mkv"), .{});
    defer d.deinit(testing.allocator);
    for (d.packets) |pk| if (pk.track == d.tracks[1].number) {
        try testing.expectEqualStrings("Hello <i>there</i>", pk.data);
        break;
    };
}

/// Test-only: EBML elements by hand.
fn el(gpa: std.mem.Allocator, out: *std.ArrayList(u8), e: u32, body: []const u8) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, e, .big);
    const skip: usize = if (e > 0xFFFFFF) 0 else if (e > 0xFFFF) 1 else if (e > 0xFF) 2 else 3;
    try out.appendSlice(gpa, b[skip..]);
    // Sizes as 8 bytes: 0x01 then 7.
    var s: [8]u8 = undefined;
    std.mem.writeInt(u64, &s, body.len, .big);
    s[0] = 0x01;
    try out.appendSlice(gpa, &s);
    try out.appendSlice(gpa, body);
}

/// Test-only: how `lacedFile` writes its track and Segment.
const Laced = struct {
    /// The track's DefaultDuration in ns (0: none).
    default_ns: u64 = 0,
    /// Tracks and an Info (a timestamp scale of 2 ms) after the cluster, as RFC 9559 allows with a SeekHead.
    late: bool = false,
};

fn lacedFile(gpa: std.mem.Allocator, block: []const u8, how: Laced) ![]u8 {
    var tracks: std.ArrayList(u8) = .empty;
    defer tracks.deinit(gpa);
    var entry: std.ArrayList(u8) = .empty;
    defer entry.deinit(gpa);
    try el(gpa, &entry, id.track_number, &.{1});
    try el(gpa, &entry, id.track_type, &.{2});
    try el(gpa, &entry, id.codec_id, "A_VORBIS");
    if (how.default_ns != 0) {
        var d: [8]u8 = undefined;
        std.mem.writeInt(u64, &d, how.default_ns, .big);
        try el(gpa, &entry, id.default_duration, &d);
    }
    try el(gpa, &tracks, id.track_entry, entry.items);
    var cluster: std.ArrayList(u8) = .empty;
    defer cluster.deinit(gpa);
    try el(gpa, &cluster, id.timestamp, &.{10});
    try el(gpa, &cluster, id.simple_block, block);
    var seg: std.ArrayList(u8) = .empty;
    defer seg.deinit(gpa);
    if (!how.late) try el(gpa, &seg, id.tracks, tracks.items);
    try el(gpa, &seg, id.cluster, cluster.items);
    if (how.late) {
        var info: std.ArrayList(u8) = .empty;
        defer info.deinit(gpa);
        try el(gpa, &info, id.timestamp_scale, &.{ 0x1E, 0x84, 0x80 }); // 2,000,000 ns
        try el(gpa, &seg, id.info, info.items);
        try el(gpa, &seg, id.tracks, tracks.items);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try el(gpa, &out, id.ebml, &.{ 0x42, 0x82, 0x88, 'm', 'a', 't', 'r', 'o', 's', 'k', 'a' });
    try el(gpa, &out, id.segment, seg.items);
    return out.toOwnedSlice(gpa);
}

test "review of #1083: a lace's frames each a DefaultDuration after the one before" {
    const gpa = testing.allocator;
    const blk = [_]u8{ 0x81, 0, 2, 0x80 | 0b100, 2, 7, 7, 7, 7, 7, 7, 7, 7, 7 };
    const bytes = try lacedFile(gpa, &blk, .{ .default_ns = 40 * std.time.ns_per_ms });
    defer gpa.free(bytes);
    var d = try parse(gpa, bytes, .{});
    defer d.deinit(gpa);
    try testing.expectEqual(3, d.packets.len);
    for (d.packets, 0..) |pk, k| try testing.expectEqual(@as(i64, @intCast((12 + 40 * k) * std.time.ns_per_ms)), pk.pts_ns);
}

test "review of #1083: a lace whose DefaultDuration takes a frame past an i64 of ns refused" {
    const gpa = testing.allocator;
    const blk = [_]u8{ 0x81, 0, 2, 0x80 | 0b100, 1, 7, 7 };
    for ([_]u64{ std.math.maxInt(i64), std.math.maxInt(u64) }) |dd| {
        const bytes = try lacedFile(gpa, &blk, .{ .default_ns = dd });
        defer gpa.free(bytes);
        try testing.expectError(error.Malformed, parse(gpa, bytes, .{}));
    }
}

test "review of #1083: Tracks and Info after the first Cluster: its blocks kept, timed by the final scale" {
    const gpa = testing.allocator;
    const blk = [_]u8{ 0x81, 0, 2, 0x80, 1, 2, 3 };
    const bytes = try lacedFile(gpa, &blk, .{ .late = true });
    defer gpa.free(bytes);
    var d = try parse(gpa, bytes, .{});
    defer d.deinit(gpa);
    try testing.expectEqual(1, d.tracks.len);
    try testing.expectEqual(1, d.packets.len);
    try testing.expectEqual(@as(i64, 24 * std.time.ns_per_ms), d.packets[0].pts_ns); // (10 + 2) × 2 ms
}

test "#984: lacing: Xiph, EBML and fixed, each frame a packet; sizes that don't add up refused" {
    const gpa = testing.allocator;
    const Case = struct { head: []const u8, fill: usize, sizes: []const usize };
    // Track 1 (0x81), time +2, flags: keyframe and the lacing.
    const cases = [_]Case{
        // Xiph: 3 frames, sizes 300 (255 + 45) and 2, the rest 1.
        .{ .head = &.{ 0x81, 0, 2, 0x80 | 0b010, 2, 255, 45, 2 }, .fill = 303, .sizes = &.{ 300, 2, 1 } },
        // EBML: 3 frames, the first 4 (0x84), the second 4 - 1 (0xBE: 62 - 63), the rest 2.
        .{ .head = &.{ 0x81, 0, 2, 0x80 | 0b110, 2, 0x84, 0xBE }, .fill = 9, .sizes = &.{ 4, 3, 2 } },
        // Fixed: 4 frames of 3.
        .{ .head = &.{ 0x81, 0, 2, 0x80 | 0b100, 3 }, .fill = 12, .sizes = &.{ 3, 3, 3, 3 } },
    };
    for (cases) |c| {
        const blk = try gpa.alloc(u8, c.head.len + c.fill);
        defer gpa.free(blk);
        @memcpy(blk[0..c.head.len], c.head);
        @memset(blk[c.head.len..], 7);
        const bytes = try lacedFile(gpa, blk, .{});
        defer gpa.free(bytes);
        var d = try parse(gpa, bytes, .{});
        defer d.deinit(gpa);
        try testing.expectEqual(c.sizes.len, d.packets.len);
        for (c.sizes, d.packets) |s, pk| {
            try testing.expectEqual(s, pk.data.len);
            try testing.expectEqual(@as(i64, 12 * std.time.ns_per_ms), pk.pts_ns);
            try testing.expect(pk.keyframe);
        }
    }
    // Xiph sizes past the block; fixed sizes that don't divide it.
    for ([_][]const u8{ &.{ 0x81, 0, 0, 0x02, 1, 200, 1, 2 }, &.{ 0x81, 0, 0, 0x04, 1, 1, 2, 3 } }) |bad| {
        const bytes = try lacedFile(gpa, bad, .{});
        defer gpa.free(bytes);
        try testing.expectError(error.Malformed, parse(gpa, bytes, .{}));
    }
}

test "#984: hostile files: vints past 8 bytes, sizes lying, too many packets; every prefix and byte flip; out of memory" {
    const gpa = testing.allocator;
    try testing.expectEqual(@as(?DocType, null), sniff(&.{ 0x1A, 0x45, 0xDF, 0xA3, 0x00 }));
    var r: Reader = .{ .bytes = &.{ 0x00, 0x01 } };
    try testing.expectError(error.Malformed, r.vint(false));
    r = .{ .bytes = &.{ 0x81, 0x85, 1, 2 } }; // an element of 5 bytes in 2
    try testing.expectError(error.Malformed, r.element(4));
    const bytes = @embedFile("testdata/mkv/vp8_opus.webm");
    try testing.expectError(error.TooLarge, parse(gpa, bytes, .{ .max_packets = 10 }));
    for (0..bytes.len) |n| {
        var d = parse(gpa, bytes[0..n], .{}) catch continue;
        d.deinit(gpa);
    }
    const flipped = try gpa.dupe(u8, bytes);
    defer gpa.free(flipped);
    for (0..flipped.len) |i| for ([_]u8{ 0x01, 0x80, 0xFF }) |m| {
        flipped[i] ^= m;
        if (parse(gpa, flipped, .{})) |dd| {
            var d = dd;
            for (d.packets) |pk| _ = pk.data.len;
            d.deinit(gpa);
        } else |_| {}
        flipped[i] ^= m;
    };
    // Out of memory at each allocation, every resize failing too: whether a list grows in place depends on what
    // the allocator did before (the loops above), so `checkAllAllocationFailures` counts differently each run.
    var n: usize = 0;
    while (true) : (n += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = n, .resize_fail_index = 0 });
        var d = parse(failing.allocator(), @embedFile("testdata/mkv/srt.mkv"), .{}) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        d.deinit(failing.allocator());
        try testing.expect(!failing.has_induced_failure);
        break;
    }
}

/// Test-only: an element of unknown size (a 1-byte all-ones size).
fn unknownEl(gpa: std.mem.Allocator, out: *std.ArrayList(u8), e: u32, body: []const u8) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, e, .big);
    try out.appendSlice(gpa, &b);
    try out.append(gpa, 0xFF);
    try out.appendSlice(gpa, body);
}

test "#984: unknown sizes end at the next cluster; a BlockGroup's reference; another timestamp scale; encoded tracks left out" {
    const gpa = testing.allocator;
    var tracks: std.ArrayList(u8) = .empty;
    defer tracks.deinit(gpa);
    for ([_]u8{ 1, 2 }) |n| {
        var entry: std.ArrayList(u8) = .empty;
        defer entry.deinit(gpa);
        try el(gpa, &entry, id.track_number, &.{n});
        try el(gpa, &entry, id.track_type, &.{1});
        try el(gpa, &entry, id.codec_id, "V_VP8");
        if (n == 2) try el(gpa, &entry, id.content_encodings, &.{});
        try el(gpa, &tracks, id.track_entry, entry.items);
    }
    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(gpa);
    try el(gpa, &info, id.timestamp_scale, &.{ 0x03, 0xE8 }); // 1000 ns: microseconds
    var seg: std.ArrayList(u8) = .empty;
    defer seg.deinit(gpa);
    try el(gpa, &seg, id.info, info.items);
    try el(gpa, &seg, id.tracks, tracks.items);
    for ([_]u8{ 0, 100 }) |ts| {
        var cluster: std.ArrayList(u8) = .empty;
        defer cluster.deinit(gpa);
        try el(gpa, &cluster, id.timestamp, &.{ts});
        try el(gpa, &cluster, id.simple_block, &.{ 0x81, 0, 5, 0x80, 'k' });
        try el(gpa, &cluster, id.simple_block, &.{ 0x82, 0, 6, 0x80, 'x' }); // the encoded track's
        var grp: std.ArrayList(u8) = .empty;
        defer grp.deinit(gpa);
        try el(gpa, &grp, id.block, &.{ 0x81, 0, 7, 0x00, 'd' });
        try el(gpa, &grp, id.reference_block, &.{0xFB});
        try el(gpa, &cluster, id.block_group, grp.items);
        var grp2: std.ArrayList(u8) = .empty;
        defer grp2.deinit(gpa);
        try el(gpa, &grp2, id.block, &.{ 0x81, 0, 8, 0x00, 'g' });
        try el(gpa, &cluster, id.block_group, grp2.items);
        try unknownEl(gpa, &seg, id.cluster, cluster.items);
    }
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    try el(gpa, &file, id.ebml, &.{ 0x42, 0x82, 0x84, 'w', 'e', 'b', 'm' });
    try unknownEl(gpa, &file, id.segment, seg.items);
    var d = try parse(gpa, file.items, .{});
    defer d.deinit(gpa);
    try testing.expect(d.track(2).?.encoded);
    // Both clusters' blocks (the first's end found at the second), none of the encoded track's.
    try testing.expectEqual(@as(usize, 6), d.packets.len);
    const want = [_]struct { t: i64, key: bool, c: u8 }{
        .{ .t = 5, .key = true, .c = 'k' },   .{ .t = 7, .key = false, .c = 'd' },   .{ .t = 8, .key = true, .c = 'g' },
        .{ .t = 105, .key = true, .c = 'k' }, .{ .t = 107, .key = false, .c = 'd' }, .{ .t = 108, .key = true, .c = 'g' },
    };
    for (want, d.packets) |w, pk| {
        try testing.expectEqual(w.t * 1000, pk.pts_ns);
        try testing.expectEqual(w.key, pk.keyframe);
        try testing.expectEqual(w.c, pk.data[0]);
    }
}

test "#984 review: a lace of one frame, a timestamp and scale past what nanoseconds hold, refused or read, never a panic" {
    const gpa = testing.allocator;
    // EBML and Xiph lacing of a single frame (count byte 0): the frame is the rest.
    for ([_]u8{ 0b110, 0b010, 0b100 }) |lacing| {
        const bytes = try lacedFile(gpa, &.{ 0x81, 0, 0, 0x80 | lacing, 0, 'a', 'b' }, .{});
        defer gpa.free(bytes);
        var d = try parse(gpa, bytes, .{});
        defer d.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), d.packets.len);
        try testing.expectEqualStrings("ab", d.packets[0].data);
    }
    // TimestampScale and the cluster's Timestamp both all ones: far past i64.
    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(gpa);
    try el(gpa, &info, id.timestamp_scale, &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF });
    var cluster: std.ArrayList(u8) = .empty;
    defer cluster.deinit(gpa);
    try el(gpa, &cluster, id.timestamp, &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF });
    try el(gpa, &cluster, id.simple_block, &.{ 0x81, 0x7F, 0xFF, 0x80, 'x' });
    var tracks: std.ArrayList(u8) = .empty;
    defer tracks.deinit(gpa);
    var entry: std.ArrayList(u8) = .empty;
    defer entry.deinit(gpa);
    try el(gpa, &entry, id.track_number, &.{1});
    try el(gpa, &tracks, id.track_entry, entry.items);
    var seg: std.ArrayList(u8) = .empty;
    defer seg.deinit(gpa);
    try el(gpa, &seg, id.info, info.items);
    try el(gpa, &seg, id.tracks, tracks.items);
    try el(gpa, &seg, id.cluster, cluster.items);
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    try el(gpa, &file, id.ebml, &.{ 0x42, 0x82, 0x84, 'w', 'e', 'b', 'm' });
    try el(gpa, &file, id.segment, seg.items);
    try testing.expectError(error.Malformed, parse(gpa, file.items, .{}));
}

test "#995: a text track's packets carry their BlockDuration; others none" {
    inline for (.{ "srt.mkv", "vtt.webm" }) |name| {
        var d = try parse(testing.allocator, @embedFile("testdata/mkv/" ++ name), .{});
        defer d.deinit(testing.allocator);
        var texts: usize = 0;
        for (d.packets) |pk| {
            if (d.track(pk.track).?.kind == .subtitle) {
                texts += 1;
                try testing.expect(pk.duration_ns != null);
            }
        }
        try testing.expectEqual(2, texts);
        const first = for (d.packets) |pk| {
            if (d.track(pk.track).?.kind == .subtitle) break pk;
        } else unreachable;
        try testing.expectEqual(@as(?i64, 400 * std.time.ns_per_ms), first.duration_ns);
        try testing.expectEqual(@as(i64, 100 * std.time.ns_per_ms), first.pts_ns);
    }
}
