// SPDX-License-Identifier: MIT

//! `zui.media.opus.Stream` (#1100): Ogg Opus decoded from a `media.Source` as it's played, never whole: a page at a
//! time (its CRC checked; one that fails, or bytes that aren't one, passed over to the next "OggS" within
//! `max_resync` bytes), packets put together across pages (one past `max_packet` dropped), decoded, the pre-skip
//! dropped, the output gain applied, each stream's end trimmed to its last page's granule (RFC 7845 §4.4).
//!
//! Chained streams (RFC 7845 §3: a BOS page after a stream's EOS, an internet radio's next song) play on: each
//! stream's `OpusTags` in `tags`, `chain` counting them; one of another channel count is mapped onto the first's
//! (the nearest channel: mono into both, the first of a wider layout's). Pages of other serials multiplexed in
//! (a video) are passed over.
//!
//! Seeking (RFC 7845 §4.6, as opusfile seeks): a bisection on the pages' granule positions for the last page ending
//! 80 ms (`preroll`) before the target, at most `max_bisect_steps` steps and then forward at most `max_resync` bytes
//! past where it stopped; decoded from the packets that begin on it, and what's before the target dropped. Granules
//! are untrusted: ones that go back or jump can only make a seek land early, never loop.
//!
//! `Pending` from the source passes through with nothing used up: call again once it's there.
//! ponytail: a chained file seeks within the stream being played, and its `frames` is the first stream's length as
//! the file's last page of that serial says; whole-file chain enumeration (opusfile's) when an app needs it.

const std = @import("std");
const source = @import("../source.zig");
const ogg = @import("../ogg.zig");
const file = @import("file.zig");
const opus = @import("opus.zig");
const wav = @import("../wav.zig");

pub const Error = error{ Malformed, Unsupported, OutOfMemory } || source.ReadError;

/// A page's bytes at most: its header, 255 lacing values, 255 segments of 255.
pub const max_page = 27 + 255 + 255 * 255;
/// A packet's bytes at most (an `OpusTags` holding a picture may be bigger: dropped, its tags none).
pub const max_packet = 1 << 20;
/// What a seek decodes and drops before its target (RFC 7845 §4.6: 80 ms at 48 kHz).
pub const preroll = 3840;
/// Bytes looked through for the next page, past one that fails or a seek's last step.
pub const max_resync = 256 << 10;
/// A seek's bisection steps at most.
pub const max_bisect_steps = 64;
/// Tags kept of an `OpusTags` packet.
pub const max_tags = 256;
/// Streams of a chain whose start is kept for `seekIn` (those past it seek only while played).
pub const max_links = 4096;
/// Serials whose last granule in the file's tail is kept (`linkFrames`).
pub const max_tail = 64;
/// Streams of a chain begun in a row with no audio before it's taken as ended (a hostile file of empty ones).
pub const max_empty_links = 64;

/// A stream's `OpusTags` (RFC 7845 §5.2): its vendor and `NAME=value` comments.
pub const Tags = struct {
    vendor: []const u8 = "",
    comments: []const []const u8 = &.{},

    /// The first comment named `name` (case aside), its value.
    pub fn get(t: Tags, name: []const u8) ?[]const u8 {
        for (t.comments) |c| {
            const eq = std.mem.indexOfScalar(u8, c, '=') orelse continue;
            if (std.ascii.eqlIgnoreCase(c[0..eq], name)) return c[eq + 1 ..];
        }
        return null;
    }
};

/// The stream being played of a chain.
const Link = struct {
    serial: u32,
    head: file.Head,
    streams: file.Streams,
    /// Header packets still to come (the tags).
    headers_left: u8 = 1,
    /// Its first audio page: where a seek to the start goes, and its granule (null: none read yet).
    first_page: ?u64 = null,
    first_granule: i64 = 0,
    /// The page its first audio packet begins on (before `first_page` when that packet is carried across pages).
    audio_begin: ?u64 = null,
    /// A page of granule 0 past its BOS seen (its tags ended, RFC 7845 §3): the audio's pages come after.
    tags_ended: bool = false,
    /// The granule of its first sample (RFC 7845 §4.5: past 0 for a stream cut from a live one).
    start: i64 = 0,
    /// Samples decoded so far (the pre-skip among them), counted from `start`.
    decoded: i64 = 0,
    /// Its last granule, once its EOS page is read.
    end: ?i64 = null,
    /// Samples still to drop: the pre-skip, or a seek's way to its target.
    skip: i64 = 0,
    /// Its BOS page's offset: where its pages begin.
    bos: u64 = 0,
    /// Its length in frames, once worked out (`linkFrames`): from the file's last page of its serial (null: not
    /// in the file's tail, or no length).
    frames: ?u64 = null,
    frames_known: bool = false,
    /// The sequence number of its last page read: a gap is a page lost.
    seq: ?u32 = null,
};

/// The page held: its bytes in `Stream.page` and where its packets are read to.
const Held = struct {
    offset: u64,
    len: usize,
    flags: u8,
    granule: i64,
    serial: u32,
    seq: u32,
    lacing: usize,
    body: usize,
    /// The next lacing value and its body offset.
    seg: usize = 0,
    at: usize = 0,
};

pub const Stream = struct {
    gpa: std.mem.Allocator,
    src: source.Source,
    /// The next page's offset.
    next: u64 = 0,
    page: *[max_page]u8,
    held: ?Held = null,
    link: Link,
    /// Its channels out: the first stream's.
    channels: u8,
    partial: std.ArrayList(u8) = .empty,
    /// The packet begun was cut (a page lost, past `max_packet`): dropped when it ends.
    cut: bool = false,
    /// `partial` holds the packet last handed out: cleared before the next is put together.
    handed: bool = false,
    /// `partial` holds a packet put back (`open` read past the tags it took for them): handed out again next.
    stashed: bool = false,
    /// Decoded frames not yet handed out (`channels` a frame).
    pcm: []f32,
    pcm_at: usize = 0,
    pcm_len: usize = 0,
    tmp: []f32,
    tags_arena: std.heap.ArenaAllocator,
    tags: Tags = .{},
    /// Streams begun, the first 0: the app's sign a song changed.
    chain: u32 = 0,
    /// Frames handed out of this stream (after its pre-skip).
    position: u64 = 0,
    /// Each stream's BOS offset by its `chain` index, as they were begun (at most `max_links`).
    links: std.ArrayList(u64) = .empty,
    /// The last granule of each serial in the file's tail, read once at `open`.
    tail: [max_tail]struct { serial: u32, granule: i64 } = undefined,
    tail_len: usize = 0,
    /// Streams begun in a row with no audio handed out.
    empty_links: u32 = 0,
    /// The first stream's length in frames, from the file's last page of its serial; null unknown.
    frames: ?u64 = null,
    ended: bool = false,
    /// The stream being played ended (its EOS, or a BOS of its serial at `next`): the next begins at the next read.
    at_eos: bool = false,

    /// A stream from `src` (borrowed: it must outlive the `Stream`), its headers read; `Unsupported`: no Opus.
    pub fn open(gpa: std.mem.Allocator, src: source.Source) Error!*Stream {
        const s = try gpa.create(Stream);
        errdefer gpa.destroy(s);
        const page = try gpa.create([max_page]u8);
        errdefer gpa.destroy(page);
        const pcm = try gpa.alloc(f32, opus.max_packet_samples * file.max_channels);
        errdefer gpa.free(pcm);
        const tmp = try gpa.alloc(f32, opus.max_packet_samples * file.max_channels);
        errdefer gpa.free(tmp);
        s.* = .{ .gpa = gpa, .src = src, .page = page, .link = undefined, .channels = 0, .pcm = pcm, .tmp = tmp, .tags_arena = .init(gpa) };
        errdefer s.tags_arena.deinit();
        errdefer s.partial.deinit(gpa);
        errdefer s.links.deinit(gpa);
        const first = (try s.beginLink(0)) orelse return error.Unsupported;
        _ = first;
        errdefer s.link.streams.deinit(gpa);
        s.channels = s.link.head.channels;
        try s.scanTail();
        s.frames = try s.linkFrames();
        // Its tags, so the app has them before it plays.
        try s.readHeaders();
        return s;
    }

    /// The stream begun's `OpusTags` read into `tags`.
    fn readHeaders(s: *Stream) Error!void {
        if (try s.nextPacket()) |pk| {
            if (isTags(pk)) {
                s.link.headers_left -= 1;
                try s.readTags(pk);
            } else {
                // No tags (dropped: past `max_packet`): this is audio, kept for the first read.
                s.link.headers_left = 0;
                s.handed = false;
                s.stashed = true;
            }
        }
    }

    pub fn close(s: *Stream) void {
        s.link.streams.deinit(s.gpa);
        s.partial.deinit(s.gpa);
        s.links.deinit(s.gpa);
        s.tags_arena.deinit();
        s.gpa.free(s.pcm);
        s.gpa.free(s.tmp);
        s.gpa.destroy(s.page);
        s.gpa.destroy(s);
    }

    /// Frames (interleaved, `channels` each) into `out`: how many, fewer only at the end (0 there) or where the
    /// next stream of a chain begins (`chain` moved: the next read is its).
    pub fn read(s: *Stream, out: []f32) Error!usize {
        const ch: usize = s.channels;
        const want = out.len / ch;
        var n: usize = 0;
        while (n < want) {
            if (s.pcm_at < s.pcm_len) {
                const k = @min(want - n, s.pcm_len - s.pcm_at);
                @memcpy(out[n * ch ..][0 .. k * ch], s.pcm[s.pcm_at * ch ..][0 .. k * ch]);
                s.pcm_at += k;
                n += k;
                s.position += k;
                continue;
            }
            if (s.at_eos) {
                // The next stream of a chain: begun at a read of its own, so `chain` and `tags` are what was read.
                if (n > 0) break;
                s.at_eos = false;
                s.empty_links += 1;
                if (s.empty_links > max_empty_links or (try s.beginLink(s.next)) == null) {
                    s.ended = true;
                    break;
                }
                continue;
            }
            if (!try s.decodeNext() and !s.at_eos) break;
        }
        return n;
    }

    /// Plays from `frame` of the chain's stream `chain` (one begun before, within `max_links`: `Unsupported`
    /// past them), as `seek` does.
    pub fn seekIn(s: *Stream, chain: u32, frame: u64) Error!void {
        if (chain != s.chain) {
            if (chain >= s.links.items.len or s.src.len() == null) return error.Unsupported;
            s.held = null;
            _ = (try s.beginLink(s.links.items[chain])) orelse return error.Malformed;
            s.chain = chain;
            try s.readHeaders();
        }
        try s.seek(frame);
    }

    /// Plays from `frame` (of the stream being played, after its pre-skip), held to its length when known.
    /// `Unsupported` for a source of no length (a live stream).
    pub fn seek(s: *Stream, frame: u64) Error!void {
        const total = s.src.len() orelse return error.Unsupported;
        const l = &s.link;
        if (l.first_page == null) if (try s.firstAudio(l)) |fa| {
            l.first_page = fa.offset;
            l.first_granule = fa.granule;
            l.start = fa.start;
            l.audio_begin = fa.begin;
        };
        const first_page = l.first_page orelse return; // no audio page: nothing to seek to
        const t: i64 = @intCast(@min(frame, if (try s.linkFrames()) |f| f else std.math.maxInt(i32)));
        const want = l.start +| l.head.pre_skip +| t;
        const target = want -| preroll;
        // The last page of the stream ending at or before `target`: its offset and granule.
        var best: u64 = first_page;
        var best_granule = l.first_granule;
        if (l.first_granule <= target) {
            var lo = first_page;
            var hi = total;
            var steps: usize = 0;
            while (hi > lo and hi - lo > max_page and steps < max_bisect_steps) : (steps += 1) {
                const mid = lo + (hi - lo) / 2;
                const found = try s.pageFrom(mid, hi, l.serial) orelse {
                    hi = mid;
                    continue;
                };
                if (found.granule <= target) {
                    best = found.offset;
                    best_granule = found.granule;
                    lo = @min(hi, found.offset + found.len);
                } else hi = mid;
            }
            // Forward from there, a bounded way: the last page at or before the target.
            var at = best;
            var looked: u64 = 0;
            while (looked < max_resync) {
                const found = try s.pageFrom(at, total, l.serial) orelse break;
                if (found.offset > best and found.granule > target) break;
                if (found.granule <= target and found.offset >= best) {
                    best = found.offset;
                    best_granule = found.granule;
                }
                looked += found.offset + found.len - at;
                at = found.offset + found.len;
            }
        }
        // Start on `best`: from its first packet that begins on it (one begun on the page before dropped), at
        // the page's granule less what the packets ending on it hold; the stream's first page from its start.
        // Its start from the page its first audio packet begins on, one carried across pages too.
        const at_start = best == first_page;
        if (at_start) best = l.audio_begin orelse first_page;
        const h = (try s.readPage(best)) orelse return error.Malformed;
        var hs = h;
        hs.at = h.body;
        // Never before the stream's start: granules are untrusted.
        const from = if (at_start) l.start else @max(l.start, best_granule -| s.pageSamples(h));
        if (!at_start and h.flags & 1 != 0) {
            // Past the first packet's end: the first lacing value under 255.
            while (hs.seg < h.lacing) {
                const v = s.page[27 + hs.seg];
                hs.seg += 1;
                hs.at += v;
                if (v < 255) break;
            }
        }
        // Committed: nothing below reads the source.
        l.streams.reset();
        l.decoded = from -| l.start;
        l.skip = @max(0, want -| from);
        l.end = null;
        s.held = hs;
        s.next = best + h.len;
        s.partial.clearRetainingCapacity();
        s.handed = false;
        s.stashed = false;
        s.cut = false;
        s.pcm_at = 0;
        s.pcm_len = 0;
        s.ended = false;
        s.at_eos = false;
        s.position = @intCast(t);
        l.seq = h.seq;
        if (hs.flags & 4 != 0) l.end = hs.granule;
    }

    /// One packet decoded into `pcm`; false at the end.
    fn decodeNext(s: *Stream) Error!bool {
        while (true) {
            const pk = (try s.nextPacket()) orelse return false;
            const l = &s.link;
            if (l.headers_left > 0) {
                l.headers_left -= 1;
                // A chain's next stream with its tags dropped: this packet is audio.
                if (isTags(pk)) {
                    try s.readTags(pk);
                    continue;
                }
            }
            var k = l.streams.decode(pk, s.tmp);
            const before = l.decoded;
            l.decoded +|= @intCast(k);
            if (l.end) |e| {
                const allowed = e -| l.start;
                if (before >= allowed) k = 0 else k = @min(k, @as(usize, @intCast(allowed -| before)));
            }
            var from: usize = 0;
            if (l.skip > 0) {
                from = @intCast(@min(l.skip, @as(i64, @intCast(k))));
                l.skip -= @intCast(from);
            }
            if (k <= from) continue;
            s.emit(s.tmp[from * l.head.channels .. k * l.head.channels], k - from);
            return true;
        }
    }

    /// Decoded frames of the link's channels into `pcm` as the stream's channels, gain applied.
    fn emit(s: *Stream, frames: []f32, n: usize) void {
        const h = s.link.head;
        const from: usize = h.channels;
        const ch: usize = s.channels;
        if (h.family == 1) wav.toWaveOrder(frames, from, &wav.vorbis_order);
        const g: f32 = if (h.gain_q8 == 0) 1 else @floatCast(std.math.pow(f64, 10, @as(f64, @floatFromInt(h.gain_q8)) / (20.0 * 256.0)));
        for (0..n) |i| for (0..ch) |c| {
            s.pcm[i * ch + c] = frames[i * from + @min(c, from - 1)] * g;
        };
        s.pcm_at = 0;
        s.pcm_len = n;
        if (n > 0) s.empty_links = 0;
    }

    /// The stream's next packet (its bytes valid until the next call); null at its end.
    fn nextPacket(s: *Stream) Error!?[]const u8 {
        if (s.stashed) {
            s.stashed = false;
            s.handed = true;
            return s.partial.items;
        }
        if (s.handed) {
            s.partial.clearRetainingCapacity();
            s.handed = false;
        }
        while (true) {
            if (s.held) |*h| {
                while (h.seg < h.lacing) {
                    const v = s.page[27 + h.seg];
                    const bytes = s.page[h.at..][0..v];
                    h.seg += 1;
                    h.at += v;
                    if (!s.cut) {
                        if (s.partial.items.len + v > max_packet) {
                            s.cut = true;
                        } else try s.partial.appendSlice(s.gpa, bytes);
                    }
                    if (v < 255) {
                        const was_cut = s.cut;
                        s.cut = false;
                        if (was_cut) {
                            s.partial.clearRetainingCapacity();
                            continue;
                        }
                        s.handed = true;
                        return s.partial.items;
                    }
                }
                if (h.flags & 4 != 0) {
                    // Its EOS: the next stream of a chain, or the end, at the next read.
                    s.held = null;
                    s.at_eos = true;
                    return null;
                }
                s.held = null;
            }
            const p = (try s.nextPage()) orelse {
                s.ended = true;
                return null;
            };
            const l = &s.link;
            if (p.serial != l.serial) continue; // another stream multiplexed in
            if (p.flags & 2 != 0) {
                // A BOS of our serial again: a chain reusing it, with no EOS before.
                s.held = null;
                s.next = p.offset;
                s.at_eos = true;
                return null;
            }
            // A page lost (a sequence number skipped) drops the packet it cut; a page that goes on with nothing
            // begun drops its first part.
            const lost = if (l.seq) |q| p.seq != q +% 1 else false;
            l.seq = p.seq;
            if (lost or (s.partial.items.len > 0 and p.flags & 1 == 0)) s.partial.clearRetainingCapacity();
            if (s.partial.items.len == 0 and p.flags & 1 != 0 and (lost or l.first_page != null)) s.cut = true;
            if (p.granule == 0) l.tags_ended = true else if (l.audio_begin == null and l.tags_ended) l.audio_begin = p.offset;
            // Its first audio page: the first whose granule says a packet ended (headers' are 0); the packet it
            // finishes counted too (begun on the page before: its first bytes in `partial`).
            if (l.first_page == null and p.granule > 0) {
                l.first_page = p.offset;
                l.first_granule = p.granule;
                l.start = startOf(p.granule, s.pageSamples(p), if (p.flags & 1 != 0) s.partial.items else "");
            }
            if (p.flags & 4 != 0) l.end = p.granule;
            s.held = p;
        }
    }

    /// What the packets ending on a page hold, in samples (a page's first packet begun before it left out).
    fn pageSamples(s: *Stream, p: Held) i64 {
        var total: i64 = 0;
        var at = p.body;
        var begin = at;
        var skip = p.flags & 1 != 0;
        for (s.page[27..][0..p.lacing]) |v| {
            at += v;
            if (v < 255) {
                if (!skip) total += ogg.opusSamples(s.page[begin..at]);
                skip = false;
                begin = at;
            }
        }
        return total;
    }

    /// A stream's first granule (RFC 7845 §4.5): its first audio page's less what the packets ending on it hold,
    /// `carried` the first bytes of one begun before it.
    fn startOf(granule: i64, samples: i64, carried: []const u8) i64 {
        const more: i64 = if (carried.len > 0) ogg.opusSamples(carried) else 0;
        return @max(0, granule -| samples -| more);
    }

    const First = struct { offset: u64, granule: i64, start: i64, begin: u64 };

    /// The stream begun's first page whose granule is past 0, and its start: looked for from its BOS, at most 64
    /// pages; null none (the page buffer used).
    fn firstAudio(s: *Stream, l: *const Link) Error!?First {
        const total = s.src.len() orelse return null;
        // The first audio page begins a fresh packet (RFC 7845 §3): its first bytes, for a packet carried on.
        var toc: [2]u8 = undefined;
        var toc_len: usize = 0;
        var begin: ?u64 = null;
        var tags_ended = false;
        var off = l.bos;
        var seen: u32 = 0;
        while (seen < 64) : (seen += 1) {
            const h = try s.pageAny(off, total, l.serial) orelse return null;
            off = h.offset + h.len;
            if (h.flags & 2 != 0) continue;
            if (h.granule == 0) {
                tags_ended = true;
                continue;
            }
            // A page of granule -1 before the tags end is theirs, not the audio's.
            if (begin == null and (tags_ended or h.granule > 0)) begin = h.offset;
            if (toc_len == 0 and begin != null and h.flags & 1 == 0) {
                toc_len = @min(2, h.len - h.body);
                @memcpy(toc[0..toc_len], s.page[h.body..][0..toc_len]);
            }
            if (h.granule > 0) return .{
                .offset = h.offset,
                .granule = h.granule,
                .start = startOf(h.granule, s.pageSamples(h), if (h.flags & 1 != 0) toc[0..toc_len] else ""),
                .begin = begin.?,
            };
            if (h.granule < 0 and h.granule != -1) return null;
        }
        return null;
    }

    /// A new stream begun at `offset` (a BOS page and its `OpusHead`): null at the file's end, or where there's no
    /// Opus stream to begin. Other streams' BOS pages (a video's) passed over.
    fn beginLink(s: *Stream, offset: u64) Error!?void {
        s.next = offset;
        var looked: usize = 0;
        while (looked < 16) : (looked += 1) {
            const p = (try s.nextPage()) orelse return null;
            if (p.flags & 2 == 0) continue;
            if (p.lacing == 0 or s.page[27] >= 255) continue;
            const body = s.page[p.body..][0..s.page[27]];
            const head = file.parseHead(body) catch continue;
            var streams = file.Streams.init(s.gpa, head) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Malformed,
            };
            errdefer streams.deinit(s.gpa);
            const nl: Link = .{ .serial = p.serial, .head = head, .streams = streams, .skip = head.pre_skip, .bos = p.offset };
            try s.links.ensureUnusedCapacity(s.gpa, 1);
            // Nothing fails past here.
            if (s.channels != 0) {
                s.link.streams.deinit(s.gpa);
                s.chain += 1;
            }
            s.link = nl;
            // A stream's start kept once, in the order begun (one begun again by `seekIn` is there already).
            const known = s.links.items.len > 0 and p.offset <= s.links.items[s.links.items.len - 1];
            if (!known and s.links.items.len == s.chain and s.links.items.len < max_links) s.links.appendAssumeCapacity(p.offset);
            s.tags = .{};
            _ = s.tags_arena.reset(.retain_capacity);
            s.position = 0;
            s.held = null;
            s.partial.clearRetainingCapacity();
            s.handed = false;
            s.stashed = false;
            s.cut = false;
            s.at_eos = false;
            return {};
        }
        return null;
    }

    fn isTags(p: []const u8) bool {
        return std.mem.startsWith(u8, p, "OpusTags");
    }

    /// `OpusTags` kept in `tags`; anything else, or a broken one, leaves them none (a cut one: those before).
    fn readTags(s: *Stream, p: []const u8) error{OutOfMemory}!void {
        if (p.len < 16 or !std.mem.eql(u8, p[0..8], "OpusTags")) return;
        const a = s.tags_arena.allocator();
        var at: usize = 8;
        const vendor = field(p, &at) orelse return;
        if (p.len - at < 4) return;
        const count = std.mem.readInt(u32, p[at..][0..4], .little);
        at += 4;
        var list: std.ArrayList([]const u8) = .empty;
        var i: u32 = 0;
        while (i < count and list.items.len < max_tags) : (i += 1) {
            const c = field(p, &at) orelse break;
            try list.append(a, try a.dupe(u8, c));
        }
        s.tags = .{ .vendor = try a.dupe(u8, vendor), .comments = list.items };
    }

    fn field(p: []const u8, at: *usize) ?[]const u8 {
        if (p.len - at.* < 4) return null;
        const n = std.mem.readInt(u32, p[at.*..][0..4], .little);
        at.* += 4;
        if (n > p.len - at.*) return null;
        defer at.* += n;
        return p[at.*..][0..n];
    }

    /// The next page from `next` on (ones that fail passed over within `max_resync`); null at the end.
    fn nextPage(s: *Stream) Error!?Held {
        const total = s.src.len();
        var looked: u64 = 0;
        while (true) {
            if (total) |t| if (s.next >= t) return null;
            if (try s.readPage(s.next)) |h| {
                s.next = h.offset + h.len;
                return h;
            }
            // Not a page here: the next "OggS" after it, `max_resync` bytes looked through at most a call.
            if (looked >= max_resync) return null;
            const found = try s.find(s.next + 1, s.next + 1 + (max_resync - looked)) orelse return null;
            looked += found - s.next;
            s.next = found;
        }
    }

    /// The first page of `serial` at or after `from` (before `limit`), read into `page`; null: none within
    /// `max_resync`.
    fn pageFrom(s: *Stream, from: u64, limit: u64, serial: u32) Error!?Held {
        return s.pageOf(from, limit, serial, false);
    }

    /// `pageFrom`, a granule under 0 too.
    fn pageAny(s: *Stream, from: u64, limit: u64, serial: u32) Error!?Held {
        return s.pageOf(from, limit, serial, true);
    }

    fn pageOf(s: *Stream, from: u64, limit: u64, serial: u32, any: bool) Error!?Held {
        var at = from;
        while (at < limit and at - from < max_resync) {
            const o = try s.find(at, @min(limit, from + max_resync)) orelse return null;
            if (try s.readPage(o)) |h| {
                // A granule under 0 says nothing (-1: no packet ends here; others: broken).
                if (h.serial == serial and (any or h.granule >= 0)) return h;
                at = o + h.len;
            } else at = o + 1;
        }
        return null;
    }

    /// The offset of the next "OggS" in `from..to`, null: none.
    fn find(s: *Stream, from: u64, to: u64) Error!?u64 {
        var buf: [4096]u8 = undefined;
        var at = from;
        while (at < to) {
            const n = try s.src.read(at, buf[0..@intCast(@min(buf.len, to - at + 3))]);
            if (n < 4) return null;
            if (std.mem.indexOf(u8, buf[0..n], "OggS")) |i| return at + i;
            at += n - 3;
        }
        return null;
    }

    /// The page at `offset`, whole and its CRC right, into `page`; null: none there.
    fn readPage(s: *Stream, offset: u64) Error!?Held {
        const hdr = s.page[0..27];
        if (try s.src.read(offset, hdr) < 27) return null;
        if (!std.mem.eql(u8, hdr[0..4], "OggS") or hdr[4] != 0) return null;
        const segs: usize = hdr[26];
        if (try s.src.read(offset + 27, s.page[27..][0..segs]) < segs) return null;
        var size: usize = 0;
        for (s.page[27..][0..segs]) |v| size += v;
        const len = 27 + segs + size;
        if (try s.src.read(offset + 27 + segs, s.page[27 + segs ..][0..size]) < size) return null;
        const p = ogg.pageAt(s.page[0..len], 0) orelse return null;
        return .{ .offset = offset, .len = len, .flags = p.flags, .granule = p.granule, .serial = p.serial, .seq = p.seq, .lacing = segs, .body = 27 + segs, .at = 27 + segs };
    }

    /// The stream being played's length in frames, worked out once: its serial's last granule in the file's tail
    /// less its start (the page buffer used then; `next` kept). Null: unknown.
    pub fn linkFrames(s: *Stream) Error!?u64 {
        const l = &s.link;
        if (l.frames_known) return l.frames;
        const saved = s.next;
        defer s.next = saved;
        const g = for (s.tail[0..s.tail_len]) |t| {
            if (t.serial == l.serial) break t.granule;
        } else null;
        l.frames = if (g) |last| blk: {
            const start = if (l.first_page != null) l.start else if (try s.firstAudio(l)) |fa| fa.start else 0;
            const n = last -| start -| l.head.pre_skip;
            break :blk if (n <= 0) 0 else @intCast(n);
        } else null;
        l.frames_known = true;
        return l.frames;
    }

    /// Each serial's last granule in the file's last `max_resync` bytes, at most `max_tail` serials.
    fn scanTail(s: *Stream) Error!void {
        const total = s.src.len() orelse return;
        const saved = s.next;
        defer s.next = saved;
        var at = total -| max_resync;
        while (at < total) {
            const o = try s.find(at, total) orelse break;
            const h = try s.readPage(o) orelse {
                at = o + 1;
                continue;
            };
            at = o + h.len;
            if (h.granule < 0) continue;
            for (s.tail[0..s.tail_len]) |*t| {
                if (t.serial == h.serial) {
                    t.granule = h.granule;
                    break;
                }
            } else if (s.tail_len < max_tail) {
                s.tail[s.tail_len] = .{ .serial = h.serial, .granule = h.granule };
                s.tail_len += 1;
            }
        }
    }
};

const testing = std.testing;

const long = @embedFile("../testdata/opus_stream/long.opus");
const chained = @embedFile("../testdata/opus_stream/chained.opus");
const mono = @embedFile("../testdata/opus_stream/mono.opus");

fn readAll(s: *Stream, gpa: std.mem.Allocator) ![]f32 {
    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(gpa);
    var buf: [1000 * 2]f32 = undefined;
    while (true) {
        const n = try s.read(buf[0 .. 997 * @as(usize, s.channels)]);
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0 .. n * s.channels]);
    }
    return out.toOwnedSlice(gpa);
}

test "#1100: a stream decodes what the whole-file decoder does, sample for sample" {
    const gpa = testing.allocator;
    inline for (.{ long, mono }) |f| {
        var whole = try file.decode(gpa, f, .{});
        defer whole.deinit(gpa);
        const s = try Stream.open(gpa, .{ .memory = f });
        defer s.close();
        try testing.expectEqual(whole.channels, s.channels);
        const got = try readAll(s, gpa);
        defer gpa.free(got);
        try testing.expectEqualSlices(f32, whole.samples, got);
        try testing.expectEqual(@as(?u64, whole.frames()), s.frames);
    }
}

test "#1100: a seek lands on its sample, what the whole decode has there after the pre-roll" {
    const gpa = testing.allocator;
    var whole = try file.decode(gpa, long, .{});
    defer whole.deinit(gpa);
    const s = try Stream.open(gpa, .{ .memory = long });
    defer s.close();
    var buf: [480 * 2]f32 = undefined;
    _ = try s.read(&buf);
    for ([_]u64{ 0, 17, 100, 48000, 3 * 48000 + 17, 7 * 48000 + 960 * 3, 11 * 48000 }) |t| {
        try s.seek(t);
        try testing.expectEqual(t, s.position);
        const n = try s.read(&buf);
        try testing.expectEqual(@as(usize, 480), n);
        // Decoded from a page before: the pre-roll makes it what a decode from the start has, closely.
        var worst: f32 = 0;
        for (0..n * 2) |i| worst = @max(worst, @abs(buf[i] - whole.samples[@as(usize, @intCast(t)) * 2 + i]));
        try testing.expect(worst < 0.02);
    }
    // Past the end: held there, nothing more.
    try s.seek(1 << 40);
    try testing.expectEqual(@as(usize, 0), try s.read(&buf));
}

test "#1100: a chain plays on, each stream's tags given, other channel counts mapped onto the first's" {
    const gpa = testing.allocator;
    const s = try Stream.open(gpa, .{ .memory = chained });
    defer s.close();
    try testing.expectEqual(@as(u8, 2), s.channels);
    try testing.expectEqualStrings("First", s.tags.get("title") orelse "");
    var titles: std.ArrayList(u8) = .empty;
    defer titles.deinit(gpa);
    var chain: ?u32 = null;
    var total: usize = 0;
    var buf: [960 * 2]f32 = undefined;
    while (true) {
        const n = try s.read(&buf);
        if (n == 0) break;
        if (chain != s.chain) {
            chain = s.chain;
            try titles.appendSlice(gpa, s.tags.get("TITLE") orelse "?");
            try titles.append(gpa, ' ');
        }
        // The mono stream into both channels.
        if (s.chain == 1) for (0..n) |i| try testing.expectEqual(buf[2 * i], buf[2 * i + 1]);
        total += n;
    }
    try testing.expectEqualStrings("First Second First ", titles.items);
    try testing.expectEqual(@as(u32, 2), s.chain);
    // 1.5 s + 1 s + 1.5 s, each trimmed to its last granule.
    try testing.expectEqual(@as(usize, 48000 * 4), total);
}

test "#1100: hostile streams: every prefix and byte flips play or fail, a seek in each; out of memory leaks nothing" {
    const gpa = testing.allocator;
    var buf: [960 * 2]f32 = undefined;
    inline for (.{ mono, chained }) |f| {
        var n: usize = 0;
        while (n < f.len) : (n += if (f.len < 16000) 7 else 61) {
            const s = Stream.open(gpa, .{ .memory = f[0..n] }) catch continue;
            defer s.close();
            var reads: usize = 0;
            while (reads < 400) : (reads += 1) if ((s.read(&buf) catch break) == 0) break;
            s.seek(24000) catch {};
            _ = s.read(&buf) catch {};
        }
    }
    var copy = long.*;
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for (0..60) |_| {
        copy = long.*;
        for (0..1 + r.uintLessThan(usize, 12)) |_| copy[r.uintLessThan(usize, copy.len)] ^= @as(u8, 1) << r.int(u3);
        const s = Stream.open(gpa, .{ .memory = &copy }) catch continue;
        defer s.close();
        var reads: usize = 0;
        while (reads < 800) : (reads += 1) {
            const k = s.read(&buf) catch break;
            if (k == 0) break;
            for (buf[0 .. k * s.channels]) |v| try testing.expect(std.math.isFinite(v));
        }
        s.seek(r.uintLessThan(u64, 12 * 48000)) catch {};
        _ = s.read(&buf) catch {};
    }
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator) !void {
            const s = try Stream.open(a, .{ .memory = chained });
            defer s.close();
            var b: [960 * 2]f32 = undefined;
            while (try s.read(&b) > 0) {}
        }
    }.run, .{});
}

test "#1100: granules that go back or jump make a seek land early, never loop; it stays bounded" {
    const gpa = testing.allocator;
    var copy = long.*;
    // Every page's granule scrambled (CRCs made again): bisection has nothing to go on.
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, &copy, at, "OggS")) |i| : (at = i + 4) {
        const p = ogg.pageAt(&copy, i) orelse continue;
        if (p.flags & 2 != 0 or std.mem.readInt(i64, copy[i + 6 ..][0..8], .little) == 0) continue;
        std.mem.writeInt(i64, copy[i + 6 ..][0..8], r.int(i32), .little);
        const total = p.next - i;
        std.mem.writeInt(u32, copy[i + 22 ..][0..4], 0, .little);
        var c = std.hash.crc.Generic(u32, .{ .polynomial = 0x04c11db7, .initial = 0, .reflect_input = false, .reflect_output = false, .xor_output = 0 }).init();
        c.update(copy[i..][0..total]);
        std.mem.writeInt(u32, copy[i + 22 ..][0..4], c.final(), .little);
    }
    const s = try Stream.open(gpa, .{ .memory = &copy });
    defer s.close();
    var buf: [960 * 2]f32 = undefined;
    for ([_]u64{ 0, 48000, 5 * 48000, 11 * 48000, 1 << 30 }) |t| {
        s.seek(t) catch continue;
        _ = try s.read(&buf);
    }
}

test "#1100 review: granules at i64's ends and negative ones never overflow a seek or the end's trim" {
    const gpa = testing.allocator;
    const extremes = [_]i64{ std.math.minInt(i64), std.math.maxInt(i64), -2, std.math.maxInt(i64) - 1, std.math.minInt(i64) + 1 };
    // Each extreme on every page between the first audio one and the last, then on every other page.
    for (0..2 * extremes.len) |round| {
        var copy = long.*;
        var at: usize = 0;
        var audio: usize = 0;
        while (ogg.pageAt(&copy, at)) |p| : (at = p.next) {
            if (p.flags & 2 != 0 or std.mem.readInt(i64, copy[at + 6 ..][0..8], .little) == 0) continue;
            audio += 1;
            // The first and the last kept: the stream's start and length stand, seeks reach into it.
            if (audio == 1 or p.flags & 4 != 0) continue;
            if (round >= extremes.len and audio % 2 == 0) continue;
            std.mem.writeInt(i64, copy[at + 6 ..][0..8], extremes[round % extremes.len], .little);
            std.mem.writeInt(u32, copy[at + 22 ..][0..4], 0, .little);
            var c = oggCrc.init();
            c.update(copy[at..p.next]);
            std.mem.writeInt(u32, copy[at + 22 ..][0..4], c.final(), .little);
        }
        const s = Stream.open(gpa, .{ .memory = &copy }) catch continue;
        defer s.close();
        var buf: [960 * 2]f32 = undefined;
        for ([_]u64{ 0, 48000, 5 * 48000, 11 * 48000, 1 << 30, std.math.maxInt(u64) }) |t| {
            s.seek(t) catch continue;
            for (0..4) |_| _ = s.read(&buf) catch break;
        }
    }
}

const oggCrc = std.hash.crc.Generic(u32, .{ .polynomial = 0x04c11db7, .initial = 0, .reflect_input = false, .reflect_output = false, .xor_output = 0 });

/// A page with its CRC.
fn testPage(out: *std.ArrayList(u8), gpa: std.mem.Allocator, serial: u32, seq: u32, flags: u8, granule: i64, lacing: []const u8, body: []const u8) !void {
    const at = out.items.len;
    try out.appendSlice(gpa, "OggS\x00");
    try out.append(gpa, flags);
    var b8: [8]u8 = undefined;
    std.mem.writeInt(i64, &b8, granule, .little);
    try out.appendSlice(gpa, &b8);
    var b4: [4]u8 = undefined;
    std.mem.writeInt(u32, &b4, serial, .little);
    try out.appendSlice(gpa, &b4);
    std.mem.writeInt(u32, &b4, seq, .little);
    try out.appendSlice(gpa, &b4);
    try out.appendSlice(gpa, &.{ 0, 0, 0, 0 });
    try out.append(gpa, @intCast(lacing.len));
    try out.appendSlice(gpa, lacing);
    try out.appendSlice(gpa, body);
    var c = oggCrc.init();
    c.update(out.items[at..]);
    std.mem.writeInt(u32, out.items[at + 22 ..][0..4], c.final(), .little);
}

/// `bytes`' pages, each as `ogg.pageAt` reads it and its offset.
fn testPages(bytes: []const u8, gpa: std.mem.Allocator) !std.ArrayList(ogg.Page) {
    var list: std.ArrayList(ogg.Page) = .empty;
    var at: usize = 0;
    while (ogg.pageAt(bytes, at)) |p| : (at = p.next) try list.append(gpa, p);
    return list;
}

test "#1100: pages of another stream multiplexed in (a video's) are passed over" {
    const gpa = testing.allocator;
    const f = @embedFile("../testdata/opus_stream/theora_opus.ogg");
    var whole = try file.decode(gpa, f, .{ .with_video = true });
    defer whole.deinit(gpa);
    const s = try Stream.open(gpa, .{ .memory = f });
    defer s.close();
    const got = try readAll(s, gpa);
    defer gpa.free(got);
    try testing.expectEqualSlices(f32, whole.samples, got);
}

test "#1100: a stream whose granules start past 0 (cut from a live one) plays and ends as one from 0" {
    const gpa = testing.allocator;
    var copy = mono.*;
    var pages = try testPages(&copy, gpa);
    defer pages.deinit(gpa);
    var at: usize = 0;
    for (pages.items) |p| {
        const total = p.next - at;
        const g = std.mem.readInt(i64, copy[at + 6 ..][0..8], .little);
        if (g > 0) {
            std.mem.writeInt(i64, copy[at + 6 ..][0..8], g + 100_000, .little);
            std.mem.writeInt(u32, copy[at + 22 ..][0..4], 0, .little);
            var c = oggCrc.init();
            c.update(copy[at..][0..total]);
            std.mem.writeInt(u32, copy[at + 22 ..][0..4], c.final(), .little);
        }
        at = p.next;
    }
    var whole = try file.decode(gpa, mono, .{});
    defer whole.deinit(gpa);
    const s = try Stream.open(gpa, .{ .memory = &copy });
    defer s.close();
    try testing.expectEqual(@as(?u64, whole.frames()), s.frames);
    const got = try readAll(s, gpa);
    defer gpa.free(got);
    try testing.expectEqualSlices(f32, whole.samples, got);
}

test "#1120 review: a seek before anything's read goes where it's asked" {
    const gpa = testing.allocator;
    var whole = try file.decode(gpa, long, .{});
    defer whole.deinit(gpa);
    const s = try Stream.open(gpa, .{ .memory = long });
    defer s.close();
    try s.seek(48000);
    try testing.expectEqual(@as(u64, 48000), s.position);
    var buf: [480 * 2]f32 = undefined;
    try testing.expectEqual(@as(usize, 480), try s.read(&buf));
    var worst: f32 = 0;
    for (0..480 * 2) |i| worst = @max(worst, @abs(buf[i] - whole.samples[48000 * 2 + i]));
    try testing.expect(worst < 0.02);
}

test "#1120 review: a read stops where a chain's next stream begins; each seeks in its own length, an earlier one again" {
    const gpa = testing.allocator;
    const s = try Stream.open(gpa, .{ .memory = chained });
    defer s.close();
    var buf: [4096 * 2]f32 = undefined;
    var first: usize = 0;
    while (true) {
        const n = try s.read(&buf);
        if (s.chain != 0) break;
        first += n;
    }
    try testing.expectEqual(@as(usize, 72000), first);
    // The second stream: 1 s, its own length, not the first's 1.5 s.
    try testing.expectEqual(@as(u32, 1), s.chain);
    try testing.expectEqual(@as(?u64, 48000), try s.linkFrames());
    try testing.expectEqualStrings("Second", s.tags.get("TITLE") orelse "");
    try s.seek(1 << 30);
    try testing.expectEqual(@as(u64, 48000), s.position);
    // Back into the first: its tags again, the song played from there.
    try s.seekIn(0, 24000);
    try testing.expectEqual(@as(u32, 0), s.chain);
    try testing.expectEqual(@as(u64, 24000), s.position);
    try testing.expectEqualStrings("First", s.tags.get("TITLE") orelse "");
    var rest: usize = 0;
    while (true) {
        const n = try s.read(&buf);
        if (n == 0 or s.chain != 0) break;
        rest += n;
    }
    try testing.expectEqual(@as(usize, 72000 - 24000), rest);
    try testing.expectError(error.Unsupported, s.seekIn(9, 0));
}

test "#1120 review: a page lost in the middle of a packet drops it, never joins what's either side" {
    const gpa = testing.allocator;
    var pages = try testPages(mono, gpa);
    defer pages.deinit(gpa);
    const serial = pages.items[0].serial;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, mono[0..pages.items[1].next]);
    // A packet begun on page 2; page 3 (its middle) lost; page 4 goes on with its end.
    const a: [255]u8 = @splat('a');
    try testPage(&out, gpa, serial, 2, 0, -1, &.{255}, &a);
    try testPage(&out, gpa, serial, 4, 1, -1, &.{10}, "bbbbbbbbbb");
    var seq: u32 = 5;
    for (pages.items[2..]) |p| {
        try testPage(&out, gpa, serial, seq, p.flags, p.granule, p.lacing, p.body);
        seq += 1;
    }
    const s = try Stream.open(gpa, .{ .memory = out.items });
    defer s.close();
    const pk = (try s.nextPacket()).?;
    try testing.expectEqualSlices(u8, pages.items[2].body[0..pages.items[2].lacing[0]], pk);
}

test "#1120 review: a first audio packet carried across pages counts in the stream's start" {
    const gpa = testing.allocator;
    var pages = try testPages(mono, gpa);
    defer pages.deinit(gpa);
    const serial = pages.items[0].serial;
    const p2 = pages.items[2];
    // Its first packet made longer than a page's segment by Opus padding (code 3, one frame; RFC 6716 §3.2.5).
    const first = p2.body[0..p2.lacing[0]];
    try testing.expectEqual(@as(u8, 0), first[0] & 3);
    var padded: std.ArrayList(u8) = .empty;
    defer padded.deinit(gpa);
    try padded.appendSlice(gpa, &.{ first[0] | 3, 0x41, 200 });
    try padded.appendSlice(gpa, first[1..]);
    try padded.appendNTimes(gpa, 0, 200);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, mono[0..pages.items[1].next]);
    try testPage(&out, gpa, serial, 2, 0, -1, &.{255}, padded.items[0..255]);
    var lacing: std.ArrayList(u8) = .empty;
    defer lacing.deinit(gpa);
    try lacing.append(gpa, @intCast(padded.items.len - 255));
    try lacing.appendSlice(gpa, p2.lacing[1..]);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, padded.items[255..]);
    try body.appendSlice(gpa, p2.body[first.len..]);
    try testPage(&out, gpa, serial, 3, 1, p2.granule, lacing.items, body.items);
    var seq: u32 = 4;
    for (pages.items[3..]) |p| {
        try testPage(&out, gpa, serial, seq, p.flags, p.granule, p.lacing, p.body);
        seq += 1;
    }
    var whole = try file.decode(gpa, mono, .{});
    defer whole.deinit(gpa);
    const s = try Stream.open(gpa, .{ .memory = out.items });
    defer s.close();
    try testing.expectEqual(@as(?u64, whole.frames()), s.frames);
    const got = try readAll(s, gpa);
    defer gpa.free(got);
    try testing.expectEqualSlices(f32, whole.samples, got);
    try testing.expectEqual(@as(i64, 0), s.link.start);
    // A seek to its start plays that packet whole again, sample for sample; so does one before anything's read.
    try s.seek(0);
    const again = try readAll(s, gpa);
    defer gpa.free(again);
    try testing.expectEqualSlices(f32, whole.samples, again);
    const fresh = try Stream.open(gpa, .{ .memory = out.items });
    defer fresh.close();
    try fresh.seek(0);
    const first_read = try readAll(fresh, gpa);
    defer gpa.free(first_read);
    try testing.expectEqualSlices(f32, whole.samples, first_read);
}

test "#1120 review: tags across two pages (the first of granule -1) aren't a seek's audio start" {
    const gpa = testing.allocator;
    var pages = try testPages(mono, gpa);
    defer pages.deinit(gpa);
    const serial = pages.items[0].serial;
    const tags = pages.items[1];
    try testing.expectEqual(@as(usize, 1), tags.lacing.len);
    // The tags made 300 bytes longer (what follows the comments is read past, RFC 7845 §5.2) and split 255 | rest.
    var grown: std.ArrayList(u8) = .empty;
    defer grown.deinit(gpa);
    try grown.appendSlice(gpa, tags.body);
    try grown.appendNTimes(gpa, 0, 300);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, mono[0..pages.items[0].next]);
    try testPage(&out, gpa, serial, 1, 0, -1, &.{255}, grown.items[0..255]);
    var rest: [3]u8 = undefined;
    var left = grown.items.len - 255;
    var n: usize = 0;
    while (true) : (n += 1) {
        rest[n] = @intCast(@min(left, 255));
        if (left < 255) break;
        left -= 255;
    }
    try testPage(&out, gpa, serial, 2, 1, 0, rest[0 .. n + 1], grown.items[255..]);
    var seq: u32 = 3;
    for (pages.items[2..]) |p| {
        try testPage(&out, gpa, serial, seq, p.flags, p.granule, p.lacing, p.body);
        seq += 1;
    }
    var whole = try file.decode(gpa, mono, .{});
    defer whole.deinit(gpa);
    const s = try Stream.open(gpa, .{ .memory = out.items });
    defer s.close();
    const got = try readAll(s, gpa);
    defer gpa.free(got);
    try testing.expectEqualSlices(f32, whole.samples, got);
    try s.seek(0);
    const again = try readAll(s, gpa);
    defer gpa.free(again);
    try testing.expectEqualSlices(f32, whole.samples, again);
    const fresh = try Stream.open(gpa, .{ .memory = out.items });
    defer fresh.close();
    try fresh.seek(0);
    const first_read = try readAll(fresh, gpa);
    defer gpa.free(first_read);
    try testing.expectEqualSlices(f32, whole.samples, first_read);
}

test "#1120 review: a chain of streams with no audio ends after max_empty_links, its work bounded" {
    const gpa = testing.allocator;
    var pages = try testPages(mono, gpa);
    defer pages.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // The first stream whole, then empty ones: a BOS and its tags ending it, each a serial of its own.
    try out.appendSlice(gpa, mono);
    for (0..max_empty_links * 3) |i| {
        const serial: u32 = @intCast(0x1000 + i);
        try testPage(&out, gpa, serial, 0, 2, 0, &.{@intCast(pages.items[0].body.len)}, pages.items[0].body);
        try testPage(&out, gpa, serial, 1, 4, 0, &.{@intCast(pages.items[1].body.len)}, pages.items[1].body);
    }
    const s = try Stream.open(gpa, .{ .memory = out.items });
    defer s.close();
    const got = try readAll(s, gpa);
    defer gpa.free(got);
    try testing.expect(s.ended);
    try testing.expect(s.chain <= max_empty_links + 1);
}

test "#1100: a packet past max_packet (tags with a huge picture) is dropped, never held whole" {
    const gpa = testing.allocator;
    var pages = try testPages(mono, gpa);
    defer pages.deinit(gpa);
    const serial = pages.items[0].serial;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // The BOS page as it is, then tags of 3 MiB across pages of 255 segments, then the audio renumbered.
    try out.appendSlice(gpa, mono[0..pages.items[0].next]);
    const full: [255]u8 = @splat(255);
    const body: [255 * 255]u8 = @splat('x');
    var seq: u32 = 1;
    const tags_pages = 3 * max_packet / body.len;
    for (0..tags_pages) |i| {
        try testPage(&out, gpa, serial, seq, if (i == 0) 0 else 1, if (i + 1 == tags_pages) 0 else -1, if (i + 1 == tags_pages) &(full[0..254].* ++ [1]u8{3}) else &full, if (i + 1 == tags_pages) body[0 .. 254 * 255 + 3] else &body);
        seq += 1;
    }
    for (pages.items[2..]) |p| {
        try testPage(&out, gpa, serial, seq, p.flags, p.granule, p.lacing, p.body);
        seq += 1;
    }
    const s = try Stream.open(gpa, .{ .memory = out.items });
    defer s.close();
    try testing.expectEqual(@as(usize, 0), s.tags.comments.len);
    // Held to the cap (the list grows past its length at most twice over): never the 3 MiB whole.
    try testing.expect(s.partial.capacity <= 2 * max_packet);
    var whole = try file.decode(gpa, mono, .{});
    defer whole.deinit(gpa);
    const got = try readAll(s, gpa);
    defer gpa.free(got);
    try testing.expectEqualSlices(f32, whole.samples, got);
}
