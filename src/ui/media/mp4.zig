// SPDX-License-Identifier: MIT

//! #983: MP4 and QuickTime (`zui.media.mp4`): the ISO base media file format's movie (ISO/IEC 14496-12, 14496-14;
//! Apple's QuickTime File Format) as a player needs it: its tracks (`tkhd`'s id and turn, `mdhd`'s timescale,
//! `hdlr`'s kind, the first sample entry's format, picture or sound and codec configuration box) and every sample
//! as a packet: from the sample tables (`stts` decode times, `ctts` composition offsets, `stsc` samples per chunk,
//! `stsz` or `stz2` sizes, `stco` or `co64` chunk offsets, `stss` sync samples) and from movie fragments (`mvex`'s
//! `trex` defaults, `moof`'s `traf`s: `tfhd`, `tfdt`, `trun`). A track's edit list (`elst`) moves its times: leading
//! empty edits delay it, the first media edit's start is its zero, as ffmpeg plays them.
//!
//! Everything is read once, checked against the bytes: a box larger than what holds it, a table's count past its
//! box, a time past what nanoseconds hold, a timescale of 0: `Malformed`. A sample whose bytes lie past the file's
//! end (a file cut short) is left out; the rest keep their times. Packets borrow the bytes, track by track, each in
//! decode order; raw audio of one sample size (PCM) as ffmpeg gives it, a packet a chunk of at most 1024 samples.
//!
//! ponytail: an edit list's first media edit only (no later edits, rates, or cuts at its end); the first sample
//! entry only; a legacy fragment's second `traf` based at its `moof` too; `sidx`, `mfra` unread (every sample is
//! indexed as it's read); encrypted tracks (`encv`, `enca`) listed, their packets given as they are.
//!
//! Spec: ISO/IEC 14496-12:2022 §§ 8.2–8.8; https://developer.apple.com/documentation/quicktime-file-format

const std = @import("std");
const iso = @import("isobmff.zig");

/// `parse`'s errors: a broken file, another format, past the limits, out of memory.
pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// What a file may hold before `parse` refuses it.
pub const Limits = struct {
    /// Packets at most; past it `TooLarge`.
    max_packets: usize = 1 << 20,
    /// Tracks at most; past it `Malformed`.
    max_tracks: usize = 64,
};

/// Which family a file is, by its `ftyp` or first box.
pub const Flavor = enum { mp4, quicktime };

/// What a track carries (its handler).
pub const Kind = enum { video, audio, subtitle, other };

/// A `trak`: its id, kind, first sample entry and what its codec needs.
pub const Track = struct {
    id: u32,
    kind: Kind,
    /// The first sample entry's type: "avc1", "hvc1", "av01", "vp09", "mp4a", "Opus", "mp4v", "sowt"...
    format: [4]u8 = "    ".*,
    /// Its codec configuration box's body (`avcC`, `hvcC`, `av1C`, `vpcC`, `esds`, `dOps`), borrowed.
    config: []const u8 = "",
    /// Media time units a second (`mdhd`).
    timescale: u32 = 0,
    /// A visual sample entry's picture.
    width: u32 = 0,
    height: u32 = 0,
    /// Degrees counter-clockwise the picture is turned to be shown (`tkhd`'s matrix, ffprobe's rotation): 0,
    /// 90, 180 or 270.
    rotation: u16 = 0,
    /// An audio sample entry's rate and channels.
    sample_rate: u32 = 0,
    channels: u16 = 0,
};

/// A sample: its track, times and bytes (the file's).
pub const Packet = struct {
    /// Its track's id.
    track: u32,
    /// When it's shown and when it's decoded, ns, after the edit list.
    pts_ns: i64,
    dts_ns: i64,
    /// A sync sample.
    keyframe: bool,
    /// The sample's bytes (borrowed).
    data: []const u8,
};

/// A file's tracks and packets; `deinit` frees them.
pub const Demuxed = struct {
    flavor: Flavor,
    tracks: []Track,
    packets: []Packet,
    /// The movie's duration as `mvhd` says (it may lie: use the packets).
    duration_ns: ?i64,
    /// #990: samples came in movie fragments (`moof`): `duration_ns` may leave them out.
    fragmented: bool = false,

    /// Frees the tracks and packets (not the bytes they borrow).
    pub fn deinit(d: *Demuxed, gpa: std.mem.Allocator) void {
        gpa.free(d.tracks);
        gpa.free(d.packets);
    }

    /// The track of a track id, null none.
    pub fn track(d: *const Demuxed, id: u32) ?*const Track {
        for (d.tracks) |*t| if (t.id == id) return t;
        return null;
    }
};

const is = iso.is;

/// MP4's brands (ISO/IEC 14496-12 and -14, 3GPP, Apple's M4V): what `sniff` takes as a movie (HEIF's are
/// `heif.zig`'s, checked before).
const brands = [_]*const [4]u8{ "isom", "iso2", "iso3", "iso4", "iso5", "iso6", "iso7", "iso8", "iso9", "mp41", "mp42", "avc1", "dash", "msdh", "msix", "M4V ", "M4VP", "3gp4", "3gp5", "3gp6", "3g2a", "mmp4", "f4v " };

/// What `bytes` are: an `ftyp` whose major brand is QuickTime's, or naming an MP4 brand; or, with no `ftyp`, an old
/// QuickTime movie starting with one of its boxes.
pub fn sniff(bytes: []const u8) ?Flavor {
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[4..8], "ftyp")) {
        // Review of #1083: the major brand after a 64-bit size when the 32-bit one is 1.
        const head: usize = if (std.mem.readInt(u32, bytes[0..4], .big) == 1) 16 else 8;
        if (bytes.len >= head + 4 and std.mem.eql(u8, bytes[head..][0..4], "qt  ")) return .quicktime;
        return if (iso.ftypNames(bytes, &brands)) .mp4 else null;
    }
    if (bytes.len < 8) return null;
    const size = std.mem.readInt(u32, bytes[0..4], .big);
    if (size != 1 and (size < 8 or size > bytes.len)) return null;
    for ([_]*const [4]u8{ "moov", "mdat", "wide", "free", "skip", "pnot" }) |t| {
        if (std.mem.eql(u8, bytes[4..8], t)) return .quicktime;
    }
    return null;
}

/// A track's defaults for fragments (`trex`).
const Defaults = struct { duration: u32 = 0, size: u32 = 0, flags: u32 = 0 };

/// A track while it's read: its tables (box bodies, borrowed) and where its times go.
const Building = struct {
    track: Track,
    /// The edit list: the media time that is zero, and the delay before it (movie units).
    media_start: i64 = 0,
    delay: u64 = 0,
    stts: []const u8 = "",
    ctts: []const u8 = "",
    stsc: []const u8 = "",
    stsz: []const u8 = "",
    compact: bool = false,
    stco: []const u8 = "",
    wide: bool = false,
    stss: ?[]const u8 = null,
    defaults: Defaults = .{},
    /// The decode time the next fragment's samples start at, media units.
    next_dts: i128 = 0,
};

const Parser = struct {
    gpa: std.mem.Allocator,
    bytes: []const u8,
    limits: Limits,
    movie_timescale: u32 = 0,
    duration: ?i64 = null,
    tracks: std.ArrayList(Building) = .empty,
    packets: std.ArrayList(Packet) = .empty,
    /// Samples looked at, kept or not: what `max_packets` bounds, so samples past the file don't spin.
    tried: usize = 0,

    fn find(p: *Parser, id: u32) ?*Building {
        for (p.tracks.items) |*b| if (b.track.id == id) return b;
        return null;
    }

    fn moov(p: *Parser, body: []const u8) Error!void {
        // Review of #1083: the order of `moov`'s children is recommended, not required, so the movie header is
        // read first (edit lists need its timescale) and `mvex` last (its `trex` defaults need their tracks).
        var it: iso.Boxes = .{ .bytes = body };
        var mvex_body: ?[]const u8 = null;
        while (try it.next()) |b| {
            if (is(b.kind, "mvhd")) {
                var f = try iso.full(b.body);
                const long = f.version == 1;
                _ = try f.r.sized(if (long) 8 else 4);
                _ = try f.r.sized(if (long) 8 else 4);
                p.movie_timescale = try f.r.int(u32);
                const d = try f.r.sized(if (long) 8 else 4);
                const all_ones: u64 = if (long) std.math.maxInt(u64) else std.math.maxInt(u32);
                if (p.movie_timescale != 0 and d != all_ones) p.duration = nsOf(d, p.movie_timescale) catch null;
            } else if (is(b.kind, "mvex") and mvex_body == null) mvex_body = b.body;
        }
        it = .{ .bytes = body };
        while (try it.next()) |b| if (is(b.kind, "trak")) {
            if (p.tracks.items.len >= p.limits.max_tracks) return error.Malformed;
            try p.tracks.append(p.gpa, try p.trak(b.body));
        };
        if (mvex_body) |m| try p.mvex(m);
    }

    fn mvex(p: *Parser, body: []const u8) Error!void {
        var it: iso.Boxes = .{ .bytes = body };
        while (try it.next()) |b| if (is(b.kind, "trex")) {
            var f = try iso.full(b.body);
            const id = try f.r.int(u32);
            _ = try f.r.int(u32); // sample description index
            const d: Defaults = .{ .duration = try f.r.int(u32), .size = try f.r.int(u32), .flags = try f.r.int(u32) };
            // Read after every `trak`, whatever their order; a `trex` of no track is passed over.
            if (p.find(id)) |t| t.defaults = d;
        };
    }

    fn trak(p: *Parser, body: []const u8) Error!Building {
        var t: Building = .{ .track = .{ .id = 0, .kind = .other } };
        var it: iso.Boxes = .{ .bytes = body };
        var edits: ?[]const u8 = null;
        var edits_version: u8 = 0;
        while (try it.next()) |b| {
            if (is(b.kind, "tkhd")) {
                var f = try iso.full(b.body);
                const long = f.version == 1;
                _ = try f.r.sized(if (long) 8 else 4);
                _ = try f.r.sized(if (long) 8 else 4);
                t.track.id = try f.r.int(u32);
                _ = try f.r.int(u32);
                _ = try f.r.sized(if (long) 8 else 4); // duration
                _ = try f.r.int(u64); // reserved
                _ = try f.r.int(u32); // layer, alternate group
                _ = try f.r.int(u32); // volume, reserved
                var m: [9]i32 = undefined;
                for (&m) |*x| x.* = @bitCast(try f.r.int(u32));
                t.track.rotation = rotationOf(m);
            } else if (is(b.kind, "edts")) {
                var e: iso.Boxes = .{ .bytes = b.body };
                while (try e.next()) |x| if (is(x.kind, "elst")) {
                    const f = try iso.full(x.body);
                    edits = f.r.buf;
                    edits_version = f.version;
                };
            } else if (is(b.kind, "mdia")) try p.mdia(&t, b.body);
        }
        if (t.track.id == 0) return error.Malformed;
        if (edits) |e| try p.editsOf(&t, e, edits_version);
        return t;
    }

    /// The edit list: leading empty edits a delay, the first media edit's start the media's zero.
    fn editsOf(p: *Parser, t: *Building, body: []const u8, version: u8) Error!void {
        var r: iso.Reader = .{ .buf = body };
        const n = try r.int(u32);
        const entry: u64 = if (version == 1) 20 else 12;
        if (@as(u64, n) * entry > body.len - 4) return error.Malformed;
        for (0..n) |_| {
            const dur = try r.sized(if (version == 1) 8 else 4);
            const start: i64 = if (version == 1) @bitCast(try r.int(u64)) else try r.int(i32);
            _ = try r.int(u32); // rate
            if (start == -1) {
                t.delay +|= dur;
                continue;
            }
            if (start < 0) return error.Malformed;
            t.media_start = start;
            break;
        }
        if (t.delay != 0 and p.movie_timescale == 0) return error.Malformed;
    }

    fn mdia(p: *Parser, t: *Building, body: []const u8) Error!void {
        // Review of #1083: the handler first, whatever the order: the sample entries are read by the track's kind.
        var h: iso.Boxes = .{ .bytes = body };
        while (try h.next()) |b| if (is(b.kind, "hdlr")) {
            var f = try iso.full(b.body);
            _ = try f.r.int(u32); // pre_defined (QuickTime: component type)
            const k = try f.r.tag();
            t.track.kind = if (is(k, "vide")) .video else if (is(k, "soun")) .audio else if (is(k, "subt") or is(k, "text") or is(k, "sbtl") or is(k, "clcp")) .subtitle else .other;
            break;
        };
        var it: iso.Boxes = .{ .bytes = body };
        while (try it.next()) |b| {
            if (is(b.kind, "mdhd")) {
                var f = try iso.full(b.body);
                const long = f.version == 1;
                _ = try f.r.sized(if (long) 8 else 4);
                _ = try f.r.sized(if (long) 8 else 4);
                t.track.timescale = try f.r.int(u32);
                if (t.track.timescale == 0) return error.Malformed;
            } else if (is(b.kind, "minf")) {
                var m: iso.Boxes = .{ .bytes = b.body };
                while (try m.next()) |x| if (is(x.kind, "stbl")) try p.stbl(t, x.body);
            }
        }
    }

    fn stbl(p: *Parser, t: *Building, body: []const u8) Error!void {
        _ = p;
        var it: iso.Boxes = .{ .bytes = body };
        while (try it.next()) |b| {
            const f = try iso.full(b.body);
            if (is(b.kind, "stsd")) try sampleEntry(t, f.r.buf) else if (is(b.kind, "stts")) {
                t.stts = f.r.buf;
            } else if (is(b.kind, "ctts")) {
                t.ctts = f.r.buf;
            } else if (is(b.kind, "stsc")) {
                t.stsc = f.r.buf;
            } else if (is(b.kind, "stsz")) {
                t.stsz = f.r.buf;
                t.compact = false;
            } else if (is(b.kind, "stz2")) {
                t.stsz = f.r.buf;
                t.compact = true;
            } else if (is(b.kind, "stco")) {
                t.stco = f.r.buf;
                t.wide = false;
            } else if (is(b.kind, "co64")) {
                t.stco = f.r.buf;
                t.wide = true;
            } else if (is(b.kind, "stss")) t.stss = f.r.buf;
        }
    }

    /// A packet of `track` at media decode time `dts` with composition offset `cto`, its bytes at `at`; left out
    /// when they lie past the file.
    fn add(p: *Parser, t: *const Building, dts: i128, cto: i64, at: u64, len: u64, key: bool) Error!void {
        if (p.tried >= p.limits.max_packets) return error.TooLarge;
        p.tried += 1;
        const end = std.math.add(u64, at, len) catch return;
        if (end > p.bytes.len) return;
        const delay: i64 = if (t.delay == 0) 0 else try nsOf(t.delay, p.movie_timescale);
        const ts = t.track.timescale;
        const dts_ns = try timeNs(dts - t.media_start, ts);
        const pts_ns = try timeNs(dts + cto - t.media_start, ts);
        try p.packets.append(p.gpa, .{
            .track = t.track.id,
            .pts_ns = std.math.add(i64, pts_ns, delay) catch return error.Malformed,
            .dts_ns = std.math.add(i64, dts_ns, delay) catch return error.Malformed,
            .keyframe = key,
            .data = p.bytes[@intCast(at)..@intCast(end)],
        });
    }

    /// A track's samples from its sample tables, in decode order. Audio of one constant sample size (PCM) as
    /// ffmpeg gives it: a packet a chunk, at most `pcm_samples` samples each.
    fn samples(p: *Parser, t: *Building) Error!void {
        if (t.stsz.len == 0 and t.stco.len == 0) return;
        if (t.track.timescale == 0) return error.Malformed;
        var sz: iso.Reader = .{ .buf = t.stsz };
        var fixed: u32 = 0;
        var field: u8 = 32;
        if (t.compact) {
            field = @truncate(try sz.int(u32)); // 24 reserved bits, then the field size
            if (field != 4 and field != 8 and field != 16) return error.Malformed;
        } else fixed = try sz.int(u32);
        var n = try sz.int(u32);
        if (fixed == 0 and (@as(u64, n) * field + 7) / 8 > t.stsz.len - sz.at) return error.Malformed;
        const sizes = t.stsz[sz.at..];
        // Review of #1083: one size for every sample says nothing of PCM; only raw audio's formats go by the chunk.
        const chunked = fixed != 0 and t.track.kind == .audio and isPcm(t.track.format);
        // Raw audio's samples have bytes of their own: no more than the file holds (a packet takes up to
        // `pcm_samples` of them, so `max_packets` alone doesn't bound the walk).
        if (chunked) n = @intCast(@min(n, p.bytes.len / fixed));
        if (!chunked and n > p.limits.max_packets - @min(p.limits.max_packets, p.tried)) return error.TooLarge;

        var co: iso.Reader = .{ .buf = t.stco };
        const chunks = try co.int(u32);
        const csize: u64 = if (t.wide) 8 else 4;
        if (@as(u64, chunks) * csize > t.stco.len - co.at) return error.Malformed;
        var sc: iso.Reader = .{ .buf = t.stsc };
        const runs = try sc.int(u32);
        if (@as(u64, runs) * 12 > t.stsc.len - sc.at) return error.Malformed;
        var w = try Walk.init(t);

        // stsc: the run in force and where the next begins.
        var run_first: u32 = 0;
        var per_chunk: u32 = 0;
        var next_first: u64 = std.math.maxInt(u64);
        var runs_read: u32 = 0;
        if (runs > 0) {
            next_first = try sc.int(u32);
            if (next_first == 0) return error.Malformed;
        }
        var sample: u32 = 0;
        var chunk: u32 = 1;
        while (chunk <= chunks and sample < n) : (chunk += 1) {
            while (chunk >= next_first) {
                run_first = @intCast(next_first);
                per_chunk = try sc.int(u32);
                _ = try sc.int(u32); // sample description
                runs_read += 1;
                if (runs_read < runs) {
                    next_first = try sc.int(u32);
                    if (next_first <= run_first) return error.Malformed;
                } else next_first = std.math.maxInt(u64);
            }
            var at: u64 = if (t.wide) try co.int(u64) else try co.int(u32);
            var left = @min(per_chunk, n - sample);
            while (left > 0) {
                const m: u32 = if (chunked) @min(left, pcm_samples) else 1;
                const s0 = try w.next();
                for (1..m) |_| _ = try w.next();
                const len: u64 = if (chunked) @as(u64, m) * fixed else if (fixed != 0) fixed else sizeAt(sizes, field, sample);
                try p.add(t, s0.dts, s0.cto, at, len, s0.key);
                at +|= len;
                sample += m;
                left -= m;
            }
        }
        t.next_dts = w.dts;
    }

    /// A movie fragment's track fragments (`traf`): their runs' samples.
    fn moof(p: *Parser, body: []const u8, start: u64) Error!void {
        var it: iso.Boxes = .{ .bytes = body };
        while (try it.next()) |b| if (is(b.kind, "traf")) try p.traf(b.body, start);
    }

    fn traf(p: *Parser, body: []const u8, moof_start: u64) Error!void {
        var it: iso.Boxes = .{ .bytes = body };
        var t: ?*Building = null;
        var base: u64 = moof_start;
        var d: Defaults = .{};
        // The data the next run without an offset of its own starts at.
        var pos: ?u64 = null;
        while (try it.next()) |b| {
            if (is(b.kind, "tfhd")) {
                var f = try iso.full(b.body);
                const id = try f.r.int(u32);
                t = p.find(id) orelse return error.Malformed;
                d = t.?.defaults;
                if (f.flags & 0x1 != 0) base = try f.r.int(u64);
                if (f.flags & 0x2 != 0) _ = try f.r.int(u32);
                if (f.flags & 0x8 != 0) d.duration = try f.r.int(u32);
                if (f.flags & 0x10 != 0) d.size = try f.r.int(u32);
                if (f.flags & 0x20 != 0) d.flags = try f.r.int(u32);
            } else if (is(b.kind, "tfdt")) {
                const tr = t orelse return error.Malformed;
                var f = try iso.full(b.body);
                tr.next_dts = try f.r.sized(if (f.version == 1) 8 else 4);
            } else if (is(b.kind, "trun")) {
                const tr = t orelse return error.Malformed;
                if (tr.track.timescale == 0) return error.Malformed;
                var f = try iso.full(b.body);
                const n = try f.r.int(u32);
                if (f.flags & 0x1 != 0) {
                    const rel: i32 = @bitCast(try f.r.int(u32));
                    const abs = @as(i128, base) + rel;
                    if (abs < 0 or abs > std.math.maxInt(u64)) return error.Malformed;
                    pos = @intCast(abs);
                }
                var first_flags: ?u32 = null;
                if (f.flags & 0x4 != 0) first_flags = try f.r.int(u32);
                const each: u64 = 4 * @as(u64, @popCount(f.flags & 0xf00));
                if (@as(u64, n) * each > f.r.buf.len - f.r.at) return error.Malformed;
                var at = pos orelse base;
                for (0..n) |i| {
                    const dur = if (f.flags & 0x100 != 0) try f.r.int(u32) else d.duration;
                    const len = if (f.flags & 0x200 != 0) try f.r.int(u32) else d.size;
                    var flags = if (f.flags & 0x400 != 0) try f.r.int(u32) else d.flags;
                    if (i == 0) if (first_flags) |ff| {
                        flags = ff;
                    };
                    const cto: i64 = if (f.flags & 0x800 == 0) 0 else if (f.version == 1) try f.r.int(i32) else @as(i32, @bitCast(try f.r.int(u32)));
                    // Not a sync sample: sample_is_non_sync_sample (§ 8.8.3.1).
                    try p.add(tr, tr.next_dts, cto, at, len, flags & 0x10000 == 0);
                    at +|= len;
                    tr.next_dts += dur;
                }
                pos = at;
            }
        }
    }
};

/// QuickTime's and ISO's raw audio formats: their samples are PCM frames, a packet a chunk.
fn isPcm(format: [4]u8) bool {
    for ([_]*const [4]u8{ "raw ", "twos", "sowt", "in24", "in32", "fl32", "fl64", "lpcm", "ipcm", "fpcm", "NONE", "ulaw", "alaw" }) |f| {
        if (std.mem.eql(u8, &format, f)) return true;
    }
    return false;
}

/// A raw audio packet's samples at most (ffmpeg's, for PCM in chunks).
const pcm_samples = 1024;

/// A run-length table of (count, value) entries (stts, ctts), walked a sample at a time.
const Runs = struct {
    r: iso.Reader,
    total: u32,
    read: u32 = 0,
    left: u32 = 0,
    value: i64 = 0,
    signed: bool,

    fn init(body: []const u8, signed: bool) Error!Runs {
        if (body.len == 0) return .{ .r = .{ .buf = body }, .total = 0, .signed = signed };
        var r: iso.Reader = .{ .buf = body };
        const n = try r.int(u32);
        if (@as(u64, n) * 8 > body.len - 4) return error.Malformed;
        return .{ .r = r, .total = n, .signed = signed };
    }

    /// The value for the next sample: the last run's carried on past the table, 0 with none.
    fn next(x: *Runs) Error!i64 {
        while (x.left == 0 and x.read < x.total) {
            x.left = try x.r.int(u32);
            const v = try x.r.int(u32);
            x.value = if (x.signed) @as(i32, @bitCast(v)) else v;
            x.read += 1;
        }
        x.left -|= 1;
        return x.value;
    }
};

/// A track's samples' times and sync flags, in decode order.
const Walk = struct {
    deltas: Runs,
    offsets: Runs,
    sync: ?iso.Reader,
    syncs: u32 = 0,
    syncs_read: u32 = 0,
    next_sync: u64 = 0,
    sample: u64 = 0,
    dts: i128 = 0,
    /// ctts's runs: an offset only while one covers the sample.
    offset_runs: bool,

    fn init(t: *const Building) Error!Walk {
        var w: Walk = .{
            .deltas = try Runs.init(t.stts, false),
            // Version 0 offsets read as signed too, as ffmpeg does (QuickTime writes negative ones).
            .offsets = try Runs.init(t.ctts, true),
            .sync = null,
            .offset_runs = t.ctts.len != 0,
        };
        if (t.stss) |b| {
            var r: iso.Reader = .{ .buf = b };
            w.syncs = try r.int(u32);
            if (@as(u64, w.syncs) * 4 > b.len - 4) return error.Malformed;
            w.sync = r;
        }
        return w;
    }

    const Sample = struct { dts: i128, cto: i64, key: bool };

    fn next(w: *Walk) Error!Sample {
        const n = w.sample + 1;
        var key = true;
        if (w.sync) |*r| {
            while (w.next_sync < n and w.syncs_read < w.syncs) {
                w.next_sync = try r.int(u32);
                w.syncs_read += 1;
            }
            key = w.next_sync == n;
        }
        const cto: i64 = if (w.offset_runs) try w.offsets.next() else 0;
        const s: Sample = .{ .dts = w.dts, .cto = cto, .key = key };
        w.dts += try w.deltas.next();
        w.sample = n;
        return s;
    }
};

fn sizeAt(sizes: []const u8, field: u8, i: u32) u32 {
    return switch (field) {
        32 => std.mem.readInt(u32, sizes[4 * @as(usize, i) ..][0..4], .big),
        16 => std.mem.readInt(u16, sizes[2 * @as(usize, i) ..][0..2], .big),
        8 => sizes[i],
        else => if (i & 1 == 0) sizes[i / 2] >> 4 else sizes[i / 2] & 0xf,
    };
}

/// The first sample entry of `stsd`'s body (after its version and flags).
fn sampleEntry(t: *Building, body: []const u8) Error!void {
    var r: iso.Reader = .{ .buf = body };
    if (try r.int(u32) == 0) return;
    var it: iso.Boxes = .{ .bytes = body[4..] };
    const e = (try it.next()) orelse return error.Malformed;
    t.track.format = e.kind;
    // SampleEntry: 6 reserved bytes, the data reference index.
    var s: iso.Reader = .{ .buf = e.body };
    _ = try s.int(u32);
    _ = try s.int(u32);
    var children: []const u8 = "";
    switch (t.track.kind) {
        .video => {
            // VisualSampleEntry: 16 bytes, width, height, 50 more (§ 12.1.3).
            if (e.body.len < 78) return error.Malformed;
            t.track.width = std.mem.readInt(u16, e.body[24..26], .big);
            t.track.height = std.mem.readInt(u16, e.body[26..28], .big);
            children = e.body[78..];
        },
        .audio => {
            // AudioSampleEntry (§ 12.2.3), QuickTime's sound description version 1 and 2 longer.
            if (e.body.len < 28) return error.Malformed;
            const version = std.mem.readInt(u16, e.body[8..10], .big);
            t.track.channels = std.mem.readInt(u16, e.body[16..18], .big);
            t.track.sample_rate = std.mem.readInt(u32, e.body[24..28], .big) >> 16;
            const fixed: usize = switch (version) {
                1 => 44,
                2 => 64,
                else => 28,
            };
            if (e.body.len < fixed) return error.Malformed;
            if (version == 2) {
                const rate: f64 = @bitCast(std.mem.readInt(u64, e.body[32..40], .big));
                t.track.channels = @intCast(@min(std.mem.readInt(u32, e.body[40..44], .big), std.math.maxInt(u16)));
                t.track.sample_rate = if (std.math.isFinite(rate) and rate >= 0 and rate < 1e9) @intFromFloat(rate) else 0;
            }
            children = e.body[fixed..];
        },
        else => return,
    }
    // The codec's configuration box among the entry's children; a broken child list leaves it out.
    var c: iso.Boxes = .{ .bytes = children };
    while (c.next() catch null) |b| {
        for ([_]*const [4]u8{ "avcC", "hvcC", "av1C", "vpcC", "esds", "dOps", "dfLa", "dac3", "dec3" }) |k| {
            if (std.mem.eql(u8, &b.kind, k)) {
                t.track.config = b.body;
                return;
            }
        }
    }
}

/// tkhd's matrix as degrees counter-clockwise (ffmpeg's av_display_rotation_get, at right angles only).
fn rotationOf(m: [9]i32) u16 {
    const a = m[0];
    const b = m[1];
    if (a == 0 and b < 0) return 90;
    if (a == 0 and b > 0) return 270;
    if (a < 0 and b == 0) return 180;
    return 0;
}

fn nsOf(units: u64, timescale: u32) Error!i64 {
    return timeNs(units, timescale);
}

/// `units` of 1/`timescale` s in ns, rounded toward zero; past an i64 `Malformed`.
fn timeNs(units: i128, timescale: u32) Error!i64 {
    if (timescale == 0) return error.Malformed;
    // At most 2^65 · 10^9: within an i128.
    if (@abs(units) > std.math.maxInt(u65)) return error.Malformed;
    const ns = @divTrunc(units * std.time.ns_per_s, timescale);
    return std.math.cast(i64, ns) orelse error.Malformed;
}

/// Reads a movie: its tracks and every sample of theirs, from the movie box and the fragments after it.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!Demuxed {
    const flavor = sniff(bytes) orelse return error.Unsupported;
    var p: Parser = .{ .gpa = gpa, .bytes = bytes, .limits = limits };
    defer p.tracks.deinit(gpa);
    errdefer p.packets.deinit(gpa);
    var it: iso.Boxes = .{ .bytes = bytes };
    var seen_moov = false;
    var fragmented = false;
    while (true) {
        const start = it.at;
        const b = (try it.next()) orelse break;
        if (is(b.kind, "moov")) {
            if (seen_moov) return error.Malformed;
            seen_moov = true;
            try p.moov(b.body);
            for (p.tracks.items) |*t| try p.samples(t);
        } else if (is(b.kind, "moof")) {
            // Before the movie box (§ 8.8.4: it comes first) a fragment names no track known: `Malformed`.
            try p.moof(b.body, start);
            fragmented = true;
        }
    }
    if (!seen_moov) return error.Malformed;
    const tracks = try gpa.alloc(Track, p.tracks.items.len);
    errdefer gpa.free(tracks);
    for (tracks, p.tracks.items) |*t, b| t.* = b.track;
    // Track by track, each in decode order (fragments add theirs after the tables').
    std.sort.block(Packet, p.packets.items, tracks, struct {
        fn lt(ts: []const Track, x: Packet, y: Packet) bool {
            return indexOf(ts, x.track) < indexOf(ts, y.track);
        }
    }.lt);
    return .{ .flavor = flavor, .tracks = tracks, .packets = try p.packets.toOwnedSlice(gpa), .duration_ns = p.duration, .fragmented = fragmented };
}

fn indexOf(ts: []const Track, id: u32) usize {
    for (ts, 0..) |t, i| if (t.id == id) return i;
    return ts.len;
}

const testing = std.testing;

/// Each track's packets against ffprobe's (`testdata/mp4/packets.txt`: stream, pts and dts in µs, key, size).
fn expectListing(comptime name: []const u8) !void {
    var d = try parse(testing.allocator, @embedFile("testdata/mp4/" ++ name), .{});
    defer d.deinit(testing.allocator);
    for (d.tracks, 0..) |t, si| {
        var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/mp4/packets.txt"), '\n');
        var got: usize = 0;
        for (d.packets) |pk| {
            if (pk.track != t.id) continue;
            const want = while (lines.next()) |line| {
                var f = std.mem.tokenizeScalar(u8, line, ' ');
                if (!std.mem.eql(u8, f.next().?, name)) continue;
                if (try std.fmt.parseInt(usize, f.next().?, 10) != si) continue;
                break f;
            } else return error.TestUnexpectedResult;
            var f = want;
            const us = struct {
                fn of(ns: i64) i64 {
                    return @intFromFloat(@round(@as(f64, @floatFromInt(ns)) / 1000));
                }
            }.of;
            try testing.expectEqual(try std.fmt.parseInt(i64, f.next().?, 10), us(pk.pts_ns));
            try testing.expectEqual(try std.fmt.parseInt(i64, f.next().?, 10), us(pk.dts_ns));
            try testing.expectEqual(f.next().?[0] == '1', pk.keyframe);
            try testing.expectEqual(try std.fmt.parseInt(usize, f.next().?, 10), pk.data.len);
            got += 1;
        }
        // None of ffprobe's left over.
        while (lines.next()) |line| {
            var f = std.mem.tokenizeScalar(u8, line, ' ');
            if (std.mem.eql(u8, f.next().?, name) and try std.fmt.parseInt(usize, f.next().?, 10) == si) return error.TestUnexpectedResult;
        }
        try testing.expect(got > 0);
    }
}

test "#983: every packet as ffprobe lists it: times after edit lists, B-frames' offsets, fragments, PCM in chunks" {
    try expectListing("h264_aac.mp4");
    try expectListing("frag.mp4");
    try expectListing("frag_base.mp4");
    try expectListing("rot.mov");
    try expectListing("vp9_opus.mp4");
    try expectListing("av1.mp4");
    try expectListing("faststart.mp4");
}

test "#983: tracks: kind, format, configuration, picture, turn, sound" {
    const gpa = testing.allocator;
    var a = try parse(gpa, @embedFile("testdata/mp4/h264_aac.mp4"), .{});
    defer a.deinit(gpa);
    try testing.expectEqual(Flavor.mp4, a.flavor);
    try testing.expectEqual(Kind.video, a.tracks[0].kind);
    try testing.expectEqualStrings("avc1", &a.tracks[0].format);
    try testing.expectEqual(@as(u32, 64), a.tracks[0].width);
    try testing.expectEqual(@as(u32, 48), a.tracks[0].height);
    try testing.expectEqual(@as(u8, 1), a.tracks[0].config[0]); // avcC's configurationVersion
    try testing.expectEqual(Kind.audio, a.tracks[1].kind);
    try testing.expectEqualStrings("mp4a", &a.tracks[1].format);
    try testing.expectEqual(@as(u32, 44100), a.tracks[1].sample_rate);
    try testing.expect(a.tracks[1].config.len > 0);
    try testing.expectEqual(@as(?i64, 1_000_000_000), a.duration_ns);
    var r = try parse(gpa, @embedFile("testdata/mp4/rot.mov"), .{});
    defer r.deinit(gpa);
    try testing.expectEqual(Flavor.quicktime, r.flavor);
    try testing.expectEqual(@as(u16, 90), r.tracks[0].rotation);
    try testing.expectEqualStrings("mp4v", &r.tracks[0].format);
    try testing.expectEqualStrings("sowt", &r.tracks[1].format);
    try testing.expectEqual(@as(u32, 22050), r.tracks[1].sample_rate);
    try testing.expectEqual(@as(u16, 1), r.tracks[1].channels);
    var v = try parse(gpa, @embedFile("testdata/mp4/vp9_opus.mp4"), .{});
    defer v.deinit(gpa);
    try testing.expectEqualStrings("vp09", &v.tracks[0].format);
    try testing.expectEqualStrings("Opus", &v.tracks[1].format);
    try testing.expect(v.tracks[0].config.len > 0 and v.tracks[1].config.len > 0);
    var av = try parse(gpa, @embedFile("testdata/mp4/av1.mp4"), .{});
    defer av.deinit(gpa);
    try testing.expectEqualStrings("av01", &av.tracks[0].format);
    try testing.expectEqual(@as(u8, 0x81), av.tracks[0].config[0]); // av1C's marker and version
}

test "#983: what sniffs as a movie" {
    try testing.expectEqual(Flavor.mp4, sniff(@embedFile("testdata/mp4/av1.mp4")).?);
    try testing.expectEqual(Flavor.quicktime, sniff(@embedFile("testdata/mp4/rot.mov")).?);
    try testing.expectEqual(null, sniff(@embedFile("testdata/heif/basic.avif")));
    try testing.expectEqual(Flavor.quicktime, sniff("\x00\x00\x00\x08moov"));
    try testing.expectEqual(null, sniff("\x00\x00\x00\x09moov"));
    try testing.expectEqual(null, sniff("\x00\x00\x00\x08moo"));
}

const test_mp4 = @import("test_mp4.zig");

/// Test-only: seven samples of every size a 4-bit field holds, offsets either way, a sync sample of three.
const test_samples = [_]test_mp4.Sample{
    .{ .data = "a", .duration = 40, .key = true },
    .{ .data = "bbbbbbbbbbbbbbb", .duration = 40, .offset = 80, .key = false },
    .{ .data = "cc", .duration = 20, .offset = -20, .key = false },
    .{ .data = "ddd", .duration = 20, .key = true },
    .{ .data = "eeeeeeeeee", .duration = 40, .offset = 40, .key = false },
    .{ .data = "ffffff", .duration = 40, .key = false },
    .{ .data = "g", .duration = 40, .key = true },
};

test "#983: the sample tables' variants read alike: offsets 32 or 64 bits, sizes full or compact, any chunking" {
    const gpa = testing.allocator;
    const Want = struct { pts: i64, dts: i64, key: bool };
    var want: [test_samples.len]Want = undefined;
    var dts: i64 = 0;
    for (test_samples, &want) |s, *w| {
        w.* = .{ .pts = (dts + s.offset) * std.time.ns_per_ms, .dts = dts * std.time.ns_per_ms, .key = s.key };
        dts += s.duration;
    }
    const variants = [_]struct { test_mp4.Options, u32 }{
        .{ .{}, 2 },               .{ .{ .co64 = true }, 2 },    .{ .{ .compact = 16 }, 3 },              .{ .{ .compact = 8 }, 1 },
        .{ .{ .compact = 4 }, 4 }, .{ .{ .ctts_v1 = true }, 7 }, .{ .{ .co64 = true, .compact = 4 }, 5 },
    };
    for (variants) |v| {
        const file = try test_mp4.write(gpa, &.{.{ .samples = &test_samples, .per_chunk = v[1] }}, v[0]);
        defer gpa.free(file);
        var d = try parse(gpa, file, .{});
        defer d.deinit(gpa);
        try testing.expectEqual(test_samples.len, d.packets.len);
        for (d.packets, test_samples, want) |pk, s, w| {
            try testing.expectEqualStrings(s.data, pk.data);
            try testing.expectEqual(w.pts, pk.pts_ns);
            try testing.expectEqual(w.dts, pk.dts_ns);
            try testing.expectEqual(w.key, pk.keyframe);
        }
    }
}

test "#983: an edit list: an empty edit delays the track, the media edit's start is its zero" {
    const gpa = testing.allocator;
    const file = try test_mp4.write(gpa, &.{.{ .samples = &test_samples, .edit = .{ .delay = 500, .start = 40 } }}, .{});
    defer gpa.free(file);
    var d = try parse(gpa, file, .{});
    defer d.deinit(gpa);
    // The first sample at 0 - 40 + 500 ms; the second shown at 40 + 80 - 40 + 500.
    try testing.expectEqual(@as(i64, 460 * std.time.ns_per_ms), d.packets[0].pts_ns);
    try testing.expectEqual(@as(i64, 580 * std.time.ns_per_ms), d.packets[1].pts_ns);
    try testing.expectEqual(@as(i64, 500 * std.time.ns_per_ms), d.packets[1].dts_ns);
    // A media edit starting before 0 (but -1, the empty one): malformed.
    const bad = try test_mp4.write(gpa, &.{.{ .samples = &test_samples, .edit = .{ .start = -2 } }}, .{});
    defer gpa.free(bad);
    try testing.expectError(error.Malformed, parse(gpa, bad, .{}));
}

test "review of #1083: an odd delay split across two empty edits sums to all of it" {
    const gpa = testing.allocator;
    const one = try test_mp4.write(gpa, &.{.{ .samples = &test_samples, .edit = .{ .delay = 501 } }}, .{});
    defer gpa.free(one);
    const two = try test_mp4.write(gpa, &.{.{ .samples = &test_samples, .edit = .{ .delay = 501, .split = true } }}, .{});
    defer gpa.free(two);
    var a = try parse(gpa, one, .{});
    defer a.deinit(gpa);
    var b = try parse(gpa, two, .{});
    defer b.deinit(gpa);
    try testing.expectEqual(a.packets[0].pts_ns, b.packets[0].pts_ns);
}

test "review of #1083: an extended-size ftyp's major brand read after its 64-bit size" {
    var b: [24]u8 = @splat(0);
    std.mem.writeInt(u32, b[0..4], 1, .big);
    @memcpy(b[4..8], "ftyp");
    std.mem.writeInt(u64, b[8..16], 24, .big);
    @memcpy(b[16..20], "qt  ");
    try testing.expectEqual(@as(?Flavor, .quicktime), sniff(&b));
}

test "review of #1083: compressed audio of one sample size keeps a packet a sample; PCM alone goes by the chunk" {
    const gpa = testing.allocator;
    const opus = try test_mp4.write(gpa, &.{.{ .handler = "soun", .format = "Opus", .fixed = true, .samples = &.{ .{ .data = "ab", .duration = 1 }, .{ .data = "cd", .duration = 1 } } }}, .{});
    defer gpa.free(opus);
    var d = try parse(gpa, opus, .{});
    defer d.deinit(gpa);
    try testing.expectEqual(2, d.packets.len);
    const pcm = try test_mp4.write(gpa, &.{.{ .handler = "soun", .format = "sowt", .fixed = true, .samples = &.{ .{ .data = "ab", .duration = 1 }, .{ .data = "cd", .duration = 1 } } }}, .{});
    defer gpa.free(pcm);
    var e = try parse(gpa, pcm, .{});
    defer e.deinit(gpa);
    try testing.expectEqual(1, e.packets.len);
    try testing.expectEqualStrings("abcd", e.packets[0].data);
}

/// Test-only: `file` with the 4 bytes after the first `tag` set to `v`.
fn patched(buf: []u8, file: []const u8, tag: []const u8, skip: usize, v: u32) []u8 {
    const b = buf[0..file.len];
    @memcpy(b, file);
    const at = std.mem.indexOf(u8, b, tag).? + tag.len + skip;
    std.mem.writeInt(u32, b[at..][0..4], v, .big);
    return b;
}

test "#983: hostile tables: counts past their boxes, chunks past the file, a timescale of 0, huge times" {
    const gpa = testing.allocator;
    const file = try test_mp4.write(gpa, &.{.{ .samples = &test_samples }}, .{});
    defer gpa.free(file);
    var buf: [4096]u8 = undefined;
    // stsz's count (after version, flags and the size) far past its entries.
    try testing.expectError(error.Malformed, parse(gpa, patched(&buf, file, "stsz", 8, 0x7fffffff), .{}));
    // stco's count, stsc's, stts's, stss's.
    try testing.expectError(error.Malformed, parse(gpa, patched(&buf, file, "stco", 4, 0x40000000), .{}));
    try testing.expectError(error.Malformed, parse(gpa, patched(&buf, file, "stsc", 4, 0x40000000), .{}));
    try testing.expectError(error.Malformed, parse(gpa, patched(&buf, file, "stts", 4, 0x40000000), .{}));
    try testing.expectError(error.Malformed, parse(gpa, patched(&buf, file, "stss", 4, 0x40000000), .{}));
    // mdhd's timescale 0 (after version, flags and the two 32-bit times).
    try testing.expectError(error.Malformed, parse(gpa, patched(&buf, file, "mdhd", 12, 0), .{}));
    // The first chunk past the file: its samples left out, the rest kept with their times.
    {
        var d = try parse(gpa, patched(&buf, file, "stco", 8, 0xfffffff0), .{});
        defer d.deinit(gpa);
        try testing.expectEqual(test_samples.len - 2, d.packets.len);
        try testing.expectEqual(@as(i64, 80 * std.time.ns_per_ms), d.packets[0].dts_ns);
    }
    // A sample's size past the file: it and the one after it in its chunk (which starts where it ends) left out.
    {
        var d = try parse(gpa, patched(&buf, file, "stsz", 12, 0xffffffff), .{});
        defer d.deinit(gpa);
        try testing.expectEqual(test_samples.len - 2, d.packets.len);
        try testing.expectEqualStrings("cc", d.packets[0].data);
    }
    // Too many packets for the caller.
    try testing.expectError(error.TooLarge, parse(gpa, file, .{ .max_packets = 3 }));
    // A duration whose times pass an i64 of nanoseconds: stts's delta 2^32 - 1 at a timescale of 1.
    {
        const long = try test_mp4.write(gpa, &.{.{ .samples = &.{ .{ .data = "a", .duration = 0xffffffff }, .{ .data = "b", .duration = 1 }, .{ .data = "c", .duration = 1 } }, .timescale = 1 }}, .{});
        defer gpa.free(long);
        var d = try parse(gpa, long, .{});
        defer d.deinit(gpa);
        try testing.expectEqual(@as(i64, 0xffffffff * std.time.ns_per_s), d.packets[1].dts_ns);
    }
}

test "#983: every prefix and byte flips of a movie parse or fail, and out of memory leaves nothing behind" {
    const gpa = testing.allocator;
    const file = try test_mp4.write(gpa, &.{ .{ .samples = &test_samples, .edit = .{ .delay = 10, .start = 20 } }, .{ .id = 2, .handler = "soun", .format = "Opus", .samples = &test_samples, .per_chunk = 3 } }, .{ .co64 = true });
    defer gpa.free(file);
    var buf: [4096]u8 = undefined;
    for (0..file.len) |n| {
        if (parse(gpa, file[0..n], .{})) |d| {
            var x = d;
            x.deinit(gpa);
        } else |_| {}
        @memcpy(buf[0..file.len], file);
        buf[n] ^= 0x5a;
        if (parse(gpa, buf[0..file.len], .{})) |d| {
            var x = d;
            x.deinit(gpa);
        } else |_| {}
    }
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, f: []const u8) !void {
            var d = try parse(a, f, .{});
            d.deinit(a);
        }
    }.run, .{file});
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, f: []const u8) !void {
            var d = try parse(a, f, .{});
            d.deinit(a);
        }
    }.run, .{@as([]const u8, @embedFile("testdata/mp4/frag.mp4"))});
}

test "#983: a fragment before the movie box is malformed; a second movie box too" {
    const gpa = testing.allocator;
    const frag = @embedFile("testdata/mp4/frag.mp4");
    // Its boxes in turn: ftyp, moov, then moof/mdat pairs.
    var spans: [3][]const u8 = undefined;
    var it: iso.Boxes = .{ .bytes = frag };
    for (&spans) |*sp| {
        const at = it.at;
        _ = (try it.next()).?;
        sp.* = frag[at..it.at];
    }
    try testing.expectEqualStrings("moof", spans[2][4..8]);
    const swapped = try std.mem.concat(gpa, u8, &.{ spans[0], spans[2], spans[1] });
    defer gpa.free(swapped);
    try testing.expectError(error.Malformed, parse(gpa, swapped, .{}));
    const twice = try std.mem.concat(gpa, u8, &.{ spans[0], spans[1], spans[1] });
    defer gpa.free(twice);
    try testing.expectError(error.Malformed, parse(gpa, twice, .{}));
}

test "#983: two empty edits add up; an 8-bit size past 127; a sample ending at the file's end; stsc out of order" {
    const gpa = testing.allocator;
    {
        const file = try test_mp4.write(gpa, &.{.{ .samples = &test_samples, .edit = .{ .delay = 500, .split = true } }}, .{});
        defer gpa.free(file);
        var d = try parse(gpa, file, .{});
        defer d.deinit(gpa);
        try testing.expectEqual(@as(i64, 500 * std.time.ns_per_ms), d.packets[0].pts_ns);
    }
    {
        const big: [200]u8 = @splat('x');
        const file = try test_mp4.write(gpa, &.{.{ .samples = &.{ .{ .data = &big, .duration = 1 }, .{ .data = "y", .duration = 1 } } }}, .{ .compact = 8 });
        defer gpa.free(file);
        var d = try parse(gpa, file, .{});
        defer d.deinit(gpa);
        try testing.expectEqualStrings(&big, d.packets[0].data);
        try testing.expectEqualStrings("y", d.packets[1].data);
    }
    const file = try test_mp4.write(gpa, &.{.{ .samples = &test_samples }}, .{});
    defer gpa.free(file);
    var buf: [4096]u8 = undefined;
    // The last chunk ("g", one byte, the 4th) moved to the file's last byte: kept; a byte later: left out.
    for ([_]u32{ 1, 0 }, [_]usize{ test_samples.len, test_samples.len - 1 }) |back, want| {
        var d = try parse(gpa, patched(&buf, file, "stco", 20, @intCast(file.len - back)), .{});
        defer d.deinit(gpa);
        try testing.expectEqual(want, d.packets.len);
    }
    // stsc's second run starting at the first's chunk.
    try testing.expectError(error.Malformed, parse(gpa, patched(&buf, file, "stsc", 20, 1), .{}));
}

/// Test-only: a box of `kind` around `parts`.
fn testBox(gpa: std.mem.Allocator, kind: *const [4]u8, parts: []const []const u8) ![]u8 {
    const body = try std.mem.concat(gpa, u8, parts);
    defer gpa.free(body);
    const out = try gpa.alloc(u8, 8 + body.len);
    std.mem.writeInt(u32, out[0..4], @intCast(out.len), .big);
    out[4..8].* = kind.*;
    @memcpy(out[8..], body);
    return out;
}

test "#983: a fragment by hand: an explicit base offset, a second run going on where the first ended, the first sample's flags" {
    const gpa = testing.allocator;
    const frag = @embedFile("testdata/mp4/frag.mp4");
    // frag.mp4's ftyp and moov (its track 1, 10 per second), then a fragment of ours.
    var it: iso.Boxes = .{ .bytes = frag };
    _ = (try it.next()).?;
    _ = (try it.next()).?;
    const head = frag[0..it.at];
    const be = struct {
        fn u(v: u32) [4]u8 {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .big);
            return b;
        }
    }.u;
    const mdat_at: u32 = @intCast(head.len); // the mdat first, then the moof: offsets from the file's start
    const mdat = try testBox(gpa, "mdat", &.{"aabbbcccc"});
    defer gpa.free(mdat);
    // tfhd: base-data-offset (0x1), default duration (0x8) and flags (0x20): every sample not sync.
    const tfhd = try testBox(gpa, "tfhd", &.{ &be(0x29), &be(1), &be(0), &be(mdat_at + 8), &be(512), &be(0x10000) });
    defer gpa.free(tfhd);
    const tfdt = try testBox(gpa, "tfdt", &.{ &be(0), &be(5120) });
    defer gpa.free(tfdt);
    // A run with its data offset (0x1), first-sample flags (0x4: sync) and sizes (0x200)...
    const run1 = try testBox(gpa, "trun", &.{ &be(0x205), &be(2), &be(0), &be(0), &be(2), &be(3) });
    defer gpa.free(run1);
    // ...and one without an offset: right after it.
    const run2 = try testBox(gpa, "trun", &.{ &be(0x200), &be(1), &be(4) });
    defer gpa.free(run2);
    const traf = try testBox(gpa, "traf", &.{ tfhd, tfdt, run1, run2 });
    defer gpa.free(traf);
    const moof = try testBox(gpa, "moof", &.{traf});
    defer gpa.free(moof);
    const file = try std.mem.concat(gpa, u8, &.{ head, mdat, moof });
    defer gpa.free(file);
    var d = try parse(gpa, file, .{});
    defer d.deinit(gpa);
    const ours = d.packets[d.packets.len - 3 ..];
    try testing.expectEqualStrings("aa", ours[0].data);
    try testing.expectEqualStrings("bbb", ours[1].data);
    try testing.expectEqualStrings("cccc", ours[2].data);
    try testing.expectEqual([3]bool{ true, false, false }, [3]bool{ ours[0].keyframe, ours[1].keyframe, ours[2].keyframe });
    // 5120 then 512 a sample at frag.mp4's 10240 a second, less its edit list's start.
    const start = ours[0].dts_ns;
    try testing.expectEqual(start + 50 * std.time.ns_per_ms, ours[1].dts_ns);
    try testing.expectEqual(start + 100 * std.time.ns_per_ms, ours[2].dts_ns);
}

/// Test-only: `file` with the child `kind` of the box at `path` (each a child of the one before, the first at the
/// top) moved first or last among its siblings, every size on the way rewritten. 32-bit sizes only.
fn testMoved(gpa: std.mem.Allocator, file: []const u8, path: []const *const [4]u8, kind: *const [4]u8, first: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var moved: ?[]const u8 = null;
    var it: iso.Boxes = .{ .bytes = file };
    var rest: std.ArrayList(u8) = .empty;
    defer rest.deinit(gpa);
    while (try it.next()) |b| {
        const whole = file[b.body.ptr - file.ptr - 8 ..][0 .. b.body.len + 8];
        if (path.len > 0 and std.mem.eql(u8, &b.kind, path[0])) {
            const inner = try testMoved(gpa, b.body, path[1..], kind, first);
            defer gpa.free(inner);
            const re = try testBox(gpa, path[0], &.{inner});
            defer gpa.free(re);
            try rest.appendSlice(gpa, re);
        } else if (path.len == 0 and std.mem.eql(u8, &b.kind, kind) and moved == null) {
            moved = whole;
        } else try rest.appendSlice(gpa, whole);
    }
    if (first) if (moved) |m| try out.appendSlice(gpa, m);
    try out.appendSlice(gpa, rest.items);
    if (!first) if (moved) |m| try out.appendSlice(gpa, m);
    return out.toOwnedSlice(gpa);
}

test "review of #1083: mvhd after the tracks and hdlr after minf read as if first" {
    const gpa = testing.allocator;
    const file = try test_mp4.write(gpa, &.{.{ .samples = &test_samples, .edit = .{ .delay = 500 } }}, .{});
    defer gpa.free(file);
    var want = try parse(gpa, file, .{});
    defer want.deinit(gpa);
    const late_mvhd = try testMoved(gpa, file, &.{"moov"}, "mvhd", false);
    defer gpa.free(late_mvhd);
    var a = try parse(gpa, late_mvhd, .{});
    defer a.deinit(gpa);
    try testing.expectEqual(want.packets[0].pts_ns, a.packets[0].pts_ns);
    const late_hdlr = try testMoved(gpa, file, &.{ "moov", "trak", "mdia" }, "hdlr", false);
    defer gpa.free(late_hdlr);
    var b = try parse(gpa, late_hdlr, .{});
    defer b.deinit(gpa);
    try testing.expectEqual(want.tracks[0].width, b.tracks[0].width);
    try testing.expectEqual(Kind.video, b.tracks[0].kind);
}

test "review of #1083: trex defaults kept when mvex comes before the tracks" {
    const gpa = testing.allocator;
    const frag = @embedFile("testdata/mp4/frag.mp4");
    var it: iso.Boxes = .{ .bytes = frag };
    _ = (try it.next()).?;
    _ = (try it.next()).?;
    const head = try gpa.dupe(u8, frag[0..it.at]);
    defer gpa.free(head);
    // Track 1's trex: a default duration of 512 and size of 2.
    const at = std.mem.indexOf(u8, head, "trex").? + 4 + 4;
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, head[at..][0..4], .big));
    std.mem.writeInt(u32, head[at + 8 ..][0..4], 512, .big);
    std.mem.writeInt(u32, head[at + 12 ..][0..4], 2, .big);
    const mvex_first = try testMoved(gpa, head, &.{"moov"}, "mvex", true);
    defer gpa.free(mvex_first);
    for ([_][]const u8{ head, mvex_first }) |h| {
        var w: [4]u8 = undefined;
        std.mem.writeInt(u32, &w, @intCast(h.len + 8), .big);
        const mdat = try testBox(gpa, "mdat", &.{"aabbcc"});
        defer gpa.free(mdat);
        // tfhd: the base offset alone; trun: three samples at it, nothing of their own.
        const tfhd = try testBox(gpa, "tfhd", &.{ "\x00\x00\x00\x01", "\x00\x00\x00\x01", "\x00\x00\x00\x00", &w });
        defer gpa.free(tfhd);
        const trun = try testBox(gpa, "trun", &.{ "\x00\x00\x00\x00", "\x00\x00\x00\x03" });
        defer gpa.free(trun);
        const traf = try testBox(gpa, "traf", &.{ tfhd, trun });
        defer gpa.free(traf);
        const moof = try testBox(gpa, "moof", &.{traf});
        defer gpa.free(moof);
        const file = try std.mem.concat(gpa, u8, &.{ h, mdat, moof });
        defer gpa.free(file);
        var d = try parse(gpa, file, .{});
        defer d.deinit(gpa);
        const ours = d.packets[d.packets.len - 3 ..];
        for (ours, [_][]const u8{ "aa", "bb", "cc" }) |pk, want| try testing.expectEqualStrings(want, pk.data);
        try testing.expectEqual(ours[0].dts_ns + 50 * std.time.ns_per_ms, ours[1].dts_ns);
    }
}

test "#983: hostile counts don't spin: a run of 2^32 samples past the file, PCM of 2^32 samples in one chunk" {
    const gpa = testing.allocator;
    const frag = @embedFile("testdata/mp4/frag.mp4");
    var it: iso.Boxes = .{ .bytes = frag };
    _ = (try it.next()).?;
    _ = (try it.next()).?;
    const head = frag[0..it.at];
    var w: [4]u8 = undefined;
    std.mem.writeInt(u32, &w, 0xffffffff, .big);
    // tfhd: default size (0x10) 2^32 - 1; trun: 2^32 - 1 samples, no fields of their own.
    const tfhd = try testBox(gpa, "tfhd", &.{ "\x00\x02\x00\x10", "\x00\x00\x00\x01", &w });
    defer gpa.free(tfhd);
    const trun = try testBox(gpa, "trun", &.{ "\x00\x00\x00\x00", &w });
    defer gpa.free(trun);
    const traf = try testBox(gpa, "traf", &.{ tfhd, trun });
    defer gpa.free(traf);
    const moof = try testBox(gpa, "moof", &.{traf});
    defer gpa.free(moof);
    const file = try std.mem.concat(gpa, u8, &.{ head, moof });
    defer gpa.free(file);
    try testing.expectError(error.TooLarge, parse(gpa, file, .{}));
    // A sound track of one sample size (2 bytes) said to hold 2^32 - 1 samples, all in its first chunk.
    const pcm = try test_mp4.write(gpa, &.{.{ .handler = "soun", .format = "sowt", .samples = &.{ .{ .data = "ab", .duration = 1 }, .{ .data = "cd", .duration = 1 } } }}, .{});
    defer gpa.free(pcm);
    var b1: [4096]u8 = undefined;
    var b2: [4096]u8 = undefined;
    const one = patched(&b1, pcm, "stsz", 4, 2);
    const many = patched(&b2, one, "stsz", 8, 0xffffffff);
    const hostile = patched(&b1, many, "stsc", 12, 0xffffffff);
    var d = try parse(gpa, hostile, .{});
    defer d.deinit(gpa);
    try testing.expect(d.packets.len <= 1);
}
