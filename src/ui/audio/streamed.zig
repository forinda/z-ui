// SPDX-License-Identifier: MIT

//! `zui.audio.Streamed` (#1100): a long sound played as it's decoded, never whole: a `media.opus.Stream` read
//! ahead into a ring of 48 kHz stereo frames (`Options.ring_ms`, 2 s), which `Audio.stream`'s callback takes
//! from on the audio thread. The decoding is a task on `run`'s `Io` (`useIo`), started by `update` when the ring
//! is under half full or a seek waits, and ending once it's full; with no `Io`, `update` decodes on the caller's
//! thread. The ring is shared under a spin lock held only to copy frames in or out, so the callback never waits
//! on a read or a decode: short of frames it plays silence (the mixer takes fewer frames than asked as the end).
//!
//! Channels: mono into both, a wider stream's first two (WAVE's front pair). Where it's heard (`position`): the
//! frames the callback took since the last seek, less the output's latency, as `Audio.position` says it for a
//! loaded sound. A chained file's songs are told apart in the ring (`Mark`s), so `position`, `length`, `chain`
//! and `seek` are the song being heard's, whichever one the decoding has reached. A pause goes back to what was
//! heard: the mixer drops what it had queued, and the ring's already gone past it.
//!
//! ponytail: `stream.tags` are the song being decoded's, up to `ring_ms` ahead of the one heard; tags kept per
//! `Mark` when an app shows the title of what's playing.
//!
//! ponytail: Opus only (`media.opus.Stream`); another format's streamed decoder plugs in as another variant.

const std = @import("std");
const audio = @import("audio.zig");
const stream_mod = @import("../media/opus/stream.zig");

const channels = 2;
const rate = 48000;

pub const Options = struct {
    /// How far ahead it decodes, in ms.
    ring_ms: u32 = 2000,
};

/// Where a song of a chain begins in the ring's frames.
const Mark = struct {
    /// The ring's frame (counted since the last seek) it begins at.
    at: u64,
    /// Its `Stream.chain`.
    chain: u32,
    /// Its frame there (a seek's target, else 0).
    base: u64,
    /// Its length, when known.
    frames: ?u64,
};

/// Songs told apart in the ring at most (past it the last is written over: a position off for a moment).
const max_marks = 16;

pub const Streamed = struct {
    gpa: std.mem.Allocator,
    audio: *audio.Audio,
    stream: *stream_mod.Stream,
    ring: []f32,
    /// Frames written and taken, counted since the last seek; `taken <= written <= taken + ring`.
    written: u64 = 0,
    taken: u64 = 0,
    lock: std.atomic.Value(bool) = .init(false),
    /// A seek asked for, a song's frame; `gen` moved by every seek, so a decode begun before one is dropped.
    seek_to: ?Seek = null,
    gen: u64 = 0,
    /// The songs in the ring, oldest first, the first the one heard (`audible`).
    marks: [max_marks]Mark = undefined,
    mark_len: usize = 1,
    /// The stream ran out (its end, or an error): once the ring's taken, the callback ends.
    done: bool = false,
    /// Nothing of it queued in the mix past `taken` (its end taken): what's heard is all that's taken. ponytail:
    /// shown so a latency early, as the queue plays out.
    drained: bool = false,
    /// Paused: where, on the mix's clock (`Audio.pauseAt`). `play` asks how much of what it had queued the server
    /// played before dropping it, and goes on from there.
    paused: bool = false,
    /// Paused: frames of the mix the server played past the pause (`Audio.pausedPlayed`), read by `holdHeard`.
    played: u64 = 0,
    /// Heard at the last resume without a drop. ponytail: held there until `taken` less the latency passes it
    /// again, though the server plays the rest of the old queue first: a little behind meanwhile.
    floor: u64 = 0,
    /// `play` between letting the voice go and seeking: the callback gives silence and takes nothing.
    resuming: bool = false,
    /// Frames the callback gave the mix, silence too, and the silence among the last of them (newest last,
    /// those a latency old dropped): what of the server's queue is ours.
    given: u64 = 0,
    gaps: [max_gaps]Gap = undefined,
    gap_len: usize = 0,
    /// Silence given while `resuming`, added to `given` and `gaps` once `play` has worked out what was heard
    /// at the pause: the timeline it reads stays as it was then.
    pending_gap: u64 = 0,
    failed: bool = false,
    voice: ?audio.Voice = null,
    sync: ?*Sync = null,
    /// Decodes made (tests).
    decodes: u64 = 0,

    const Sync = struct {
        io: std.Io,
        group: std.Io.Group = .init,
        running: std.atomic.Value(bool) = .init(false),
        launched: bool = false,
        stopping: std.atomic.Value(bool) = .init(false),
        started: u32 = 0,
    };

    /// A player of `stream` (borrowed: it, and its source, outlive this) on `a`; nothing plays until `play`.
    pub fn init(gpa: std.mem.Allocator, a: *audio.Audio, stream: *stream_mod.Stream, opts: Options) error{OutOfMemory}!*Streamed {
        const s = try gpa.create(Streamed);
        errdefer gpa.destroy(s);
        const frames = @max(@as(usize, 960), @as(usize, opts.ring_ms) * rate / 1000);
        s.* = .{ .gpa = gpa, .audio = a, .stream = stream, .ring = try gpa.alloc(f32, frames * channels) };
        s.marks[0] = .{ .at = 0, .chain = stream.chain, .base = stream.position, .frames = stream.linkFrames() catch null };
        return s;
    }

    const Seek = struct { chain: u32, frame: u64 };

    /// The song heard (the lock held): marks of those before it dropped.
    fn audible(s: *Streamed) Mark {
        const h = s.heard();
        while (s.mark_len > 1 and s.marks[1].at <= h) {
            std.mem.copyForwards(Mark, s.marks[0 .. s.mark_len - 1], s.marks[1..s.mark_len]);
            s.mark_len -= 1;
        }
        return s.marks[0];
    }

    /// Frames heard of those taken (the lock held): paused, those the server played since (`played`); never
    /// back before what was heard at the last resume (`floor`).
    fn heard(s: *Streamed) u64 {
        if (s.drained) return s.taken;
        return s.heardAfter(if (s.paused) s.played else 0);
    }

    /// What was heard of those taken once the server played `played` frames past the pause (the lock held):
    /// of the output it still holds, the silence it was given isn't ours.
    fn heardAfter(s: *Streamed, played: u64) u64 {
        const window = @min(s.given, s.latencyFrames() -| played);
        const from = s.given - window;
        return @max(s.floor, s.taken -| (window - @min(window, s.silenceAfter(from))));
    }

    /// The lock taken with `played` read first: the audio's lock comes before ours (the callback holds it
    /// while it takes ours).
    fn holdHeard(s: *Streamed) void {
        const p = if (s.paused) if (s.voice) |v| s.audio.pausedPlayed(v) else 0 else 0;
        s.hold();
        s.played = p;
    }

    /// The song ring frame `h` is in (the lock held; at or past what `audible` kept).
    fn markAt(s: *Streamed, h: u64) Mark {
        var i = s.mark_len - 1;
        while (i > 0 and s.marks[i].at > h) i -= 1;
        return s.marks[i];
    }

    const Gap = struct { start: u64, len: u64 };
    /// ponytail: past it the oldest two merged (the silence between them counted as silence): a callback
    /// starved that often reads a little ahead.
    const max_gaps = 16;

    /// Silence given after output frame `from` (the lock held).
    fn silenceAfter(s: *Streamed, from: u64) u64 {
        var n: u64 = 0;
        for (s.gaps[0..s.gap_len]) |g| {
            const end = g.start + g.len;
            if (end > from) n += end - @max(g.start, from);
        }
        return n;
    }

    /// `len` frames of silence given (the lock held).
    fn noteGap(s: *Streamed, len: u64) void {
        if (len == 0) return;
        const lat = s.latencyFrames();
        // Those the server has played past matter no more.
        var keep: usize = 0;
        for (s.gaps[0..s.gap_len]) |g| {
            if (g.start + g.len + lat > s.given) {
                s.gaps[keep] = g;
                keep += 1;
            }
        }
        s.gap_len = keep;
        if (s.gap_len > 0 and s.gaps[s.gap_len - 1].start + s.gaps[s.gap_len - 1].len == s.given) {
            s.gaps[s.gap_len - 1].len += len;
        } else {
            if (s.gap_len == max_gaps) {
                s.gaps[1] = .{ .start = s.gaps[0].start, .len = s.gaps[1].start + s.gaps[1].len - s.gaps[0].start };
                std.mem.copyForwards(Gap, s.gaps[0 .. max_gaps - 1], s.gaps[1..max_gaps]);
                s.gap_len -= 1;
            }
            s.gaps[s.gap_len] = .{ .start = s.given, .len = len };
            s.gap_len += 1;
        }
        s.given += len;
    }

    fn latencyFrames(s: *Streamed) u64 {
        return s.audio.latencyNs() * rate / std.time.ns_per_s;
    }

    /// Stops it, waits for its decoding task, frees what it holds (not the stream).
    pub fn deinit(s: *Streamed) void {
        if (s.voice) |v| s.audio.stop(v);
        if (s.sync) |sy| {
            sy.stopping.store(true, .release);
            if (sy.launched) sy.group.await(sy.io) catch {};
            s.gpa.destroy(sy);
        }
        s.gpa.free(s.ring);
        s.gpa.destroy(s);
    }

    /// From now on decoded in tasks on `io`; no memory for it: decoded by `update` as before. The stream is the
    /// task's then: its `tags` change as a chain reaches its next song, so read them only while no task runs
    /// (paused, before `play`). The audio player calls it with its frame's Io.
    pub fn useIo(s: *Streamed, io: std.Io) void {
        if (s.sync != null) return;
        const sy = s.gpa.create(Sync) catch return;
        sy.* = .{ .io = io };
        s.sync = sy;
    }

    fn hold(s: *Streamed) void {
        var spins: u32 = 0;
        while (s.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins % 128 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }
    fn release(s: *Streamed) void {
        s.lock.store(false, .release);
    }

    /// Plays from where it is at `volume` (0..`audio.max_volume`, set before it sounds); false with no sound
    /// output.
    pub fn play(s: *Streamed, volume: f32) bool {
        if (s.voice) |v| {
            if (s.audio.playing(v)) {
                s.audio.setVolume(v, volume);
                s.hold();
                const was = s.paused;
                s.paused = false;
                s.resuming = was;
                s.release();
                if (!was) {
                    s.audio.pause(v, false);
                    return true;
                }
                // Let go, and told in the same breath what the server did with what it held since the pause.
                const r = s.audio.resumeFrom(v);
                s.hold();
                s.resuming = false;
                // What it had queued was heard up to where the server stopped playing it, on the output as it
                // was at the pause; the silence given since comes after.
                const h = s.heardAfter(r.played);
                // Then the mix the server was given while it was paused (none of it ours), and the silence since.
                s.noteGap(@min(r.played, s.latencyFrames()));
                s.noteGap(s.pending_gap);
                s.pending_gap = 0;
                if (!r.dropped or h == s.taken) {
                    s.floor = h;
                    s.release();
                    return true;
                }
                // Decoded again from what was heard.
                const m = s.markAt(h);
                s.seekTo(m, m.base + (h - m.at));
                return true;
            }
            s.voice = null;
        }
        s.update();
        s.voice = s.audio.stream(.{ .ctx = s, .fill = fill }, .{ .volume = volume }) catch return false;
        return true;
    }

    /// Pauses. Whether the server then drops what it had queued (nothing else playing) or plays it out (another
    /// voice keeps it going), and when, is the audio thread's: `play` asks it (`Audio.resumeFrom`).
    pub fn pause(s: *Streamed) void {
        const v = s.voice orelse return;
        s.hold();
        const paused = s.paused;
        s.paused = true;
        s.played = 0;
        s.release();
        if (!paused) s.audio.pauseAt(v);
    }

    /// Goes to `t` seconds (NaN the start) of the song heard, held to its length, the frames decoded ahead
    /// dropped; decoded from there as `update` next runs.
    pub fn seek(s: *Streamed, t: f64) void {
        s.holdHeard();
        const m = s.audible();
        const max_f: f64 = @floatFromInt(m.frames orelse std.math.maxInt(u32) * @as(u64, rate));
        const f: u64 = if (!(t > 0)) 0 else @intFromFloat(@min(t * rate, max_f));
        s.seekTo(m, f);
    }

    /// A seek to frame `f` of song `m` (the lock held; let go here).
    fn seekTo(s: *Streamed, m: Mark, f: u64) void {
        s.seek_to = .{ .chain = m.chain, .frame = f };
        s.gen +%= 1;
        s.marks[0] = .{ .at = 0, .chain = m.chain, .base = f, .frames = m.frames };
        s.mark_len = 1;
        s.written = 0;
        s.taken = 0;
        s.done = false;
        s.failed = false;
        s.drained = false;
        s.paused = false;
        s.floor = 0;
        s.release();
        s.update();
    }

    /// Where it's heard in its song, in seconds.
    pub fn position(s: *Streamed) f64 {
        s.holdHeard();
        defer s.release();
        const m = s.audible();
        return @as(f64, @floatFromInt(m.base + (s.heard() -| m.at))) / rate;
    }

    /// The song heard's length in seconds, when the stream knows it.
    pub fn length(s: *Streamed) ?f64 {
        s.holdHeard();
        defer s.release();
        const f = s.audible().frames orelse return null;
        return @as(f64, @floatFromInt(f)) / rate;
    }

    /// The song heard's `Stream.chain` (its tags are the stream's once the decoding's there too).
    pub fn chain(s: *Streamed) u32 {
        s.holdHeard();
        defer s.release();
        return s.audible().chain;
    }

    /// How often `update` should run, in ms: a quarter of the ring, so it's refilled before it runs dry.
    pub fn refillMs(s: *const Streamed) u32 {
        return @intCast(@max(1, s.ring.len / channels * 1000 / rate / 4));
    }

    /// Whether it played to its end (its voice gone).
    pub fn ended(s: *Streamed) bool {
        const v = s.voice orelse return false;
        return !s.audio.playing(v);
    }

    /// Decoding kept ahead: a task started when the ring's under half full or a seek waits (none running), or,
    /// with no `Io`, decoded here. Called each frame while it plays.
    pub fn update(s: *Streamed) void {
        s.hold();
        const need = s.seek_to != null or (!s.done and s.written - s.taken < s.ring.len / channels / 2);
        s.release();
        if (!need) return;
        const sy = s.sync orelse return s.work();
        if (sy.running.load(.acquire)) return;
        if (sy.launched) {
            sy.group.await(sy.io) catch {};
            sy.launched = false;
        }
        sy.running.store(true, .release);
        sy.group.concurrent(sy.io, task, .{s}) catch {
            sy.running.store(false, .release);
            return s.work();
        };
        sy.launched = true;
        sy.started += 1;
    }

    fn task(s: *Streamed) void {
        s.work();
        s.sync.?.running.store(false, .release);
    }

    /// Decodes until the ring is full, the stream ends, or (a task's) it's stopped.
    fn work(s: *Streamed) void {
        var buf: [960 * 8]f32 = undefined;
        var out: [960 * channels]f32 = undefined;
        while (true) {
            if (s.sync) |sy| if (sy.stopping.load(.acquire)) return;
            s.hold();
            const asked = s.seek_to;
            s.seek_to = null;
            const gen = s.gen;
            const room = s.ring.len / channels - @as(usize, @intCast(s.written - s.taken));
            const done = s.done;
            s.release();
            if (asked) |a| s.stream.seekIn(a.chain, a.frame) catch |e| switch (e) {
                error.Pending => {
                    s.hold();
                    if (s.gen == gen) s.seek_to = a;
                    s.release();
                    return;
                },
                else => {
                    s.finish(gen, true);
                    return;
                },
            };
            if (asked != null) {
                // Where the seek landed (held to the song's length); its length, which may read the file, before
                // the lock the audio thread takes.
                const len = s.stream.linkFrames() catch null;
                s.hold();
                if (s.gen == gen) s.marks[0] = .{ .at = 0, .chain = s.stream.chain, .base = s.stream.position, .frames = len };
                s.release();
            }
            if (asked == null and (done or room < 960)) return;
            const ch: usize = s.stream.channels;
            const n = s.stream.read(buf[0 .. 960 * ch]) catch |e| {
                if (e != error.Pending) s.finish(gen, true);
                return;
            };
            s.decodes += 1;
            if (n == 0) {
                s.finish(gen, false);
                return;
            }
            for (0..n) |i| {
                out[i * 2] = buf[i * ch];
                out[i * 2 + 1] = buf[i * ch + @min(1, ch - 1)];
            }
            // The song's length before the lock: worked out once a song, it may read the file.
            const len = s.stream.linkFrames() catch null;
            s.hold();
            defer s.release();
            if (s.gen != gen) continue; // a seek came meanwhile: what was decoded goes
            if (s.stream.chain != s.marks[s.mark_len - 1].chain) {
                // The next song of a chain: a read holds one song's frames.
                _ = s.audible();
                if (s.mark_len == max_marks) s.mark_len -= 1;
                s.marks[s.mark_len] = .{ .at = s.written, .chain = s.stream.chain, .base = s.stream.position -| n, .frames = len };
                s.mark_len += 1;
            }
            const frames = s.ring.len / channels;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                const at: usize = @intCast((s.written + k) % frames);
                s.ring[at * 2] = out[k * 2];
                s.ring[at * 2 + 1] = out[k * 2 + 1];
            }
            s.written += n;
        }
    }

    /// Whether the stream stopped for an error (a read, a decode) rather than at its end: playback ended
    /// partway. A seek tries again.
    pub fn failedPartway(s: *Streamed) bool {
        s.hold();
        defer s.release();
        return s.failed;
    }

    fn finish(s: *Streamed, gen: u64, failed: bool) void {
        s.hold();
        defer s.release();
        if (s.gen != gen) return;
        s.done = true;
        s.failed = failed;
    }

    /// The audio thread's: frames from the ring, silence where it's short, fewer (the end) only once the stream
    /// ran out and the ring's empty.
    fn fill(ctx: *anyopaque, out: []f32) usize {
        const s: *Streamed = @ptrCast(@alignCast(ctx));
        const want = out.len / channels;
        s.hold();
        defer s.release();
        if (s.resuming) {
            @memset(out, 0);
            s.pending_gap += want;
            return want;
        }
        const frames = s.ring.len / channels;
        const have: usize = @intCast(@min(want, s.written - s.taken));
        for (0..have) |k| {
            const at: usize = @intCast((s.taken + k) % frames);
            out[k * 2] = s.ring[at * 2];
            out[k * 2 + 1] = s.ring[at * 2 + 1];
        }
        s.taken += have;
        s.given += have;
        if (have < want) {
            if (s.done and s.seek_to == null) {
                s.drained = true;
                return have;
            }
            @memset(out[have * channels .. want * channels], 0);
            s.noteGap(want - have);
        }
        return want;
    }
};

const testing = std.testing;
const opus_file = @import("../media/opus/file.zig");

test "#1100: a streamed sound plays through the mixer what the whole decode holds, then ends" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../media/testdata/opus_stream/mono.opus");
    var whole = try opus_file.decode(gpa, bytes, .{});
    defer whole.deinit(gpa);
    const st = try stream_mod.Stream.open(gpa, .{ .memory = bytes });
    defer st.close();
    var a = audio.Audio.init(gpa, .{ .backend = .manual });
    defer a.deinit();
    a.start();
    const s = try Streamed.init(gpa, &a, st, .{ .ring_ms = 100 });
    defer s.deinit();
    try testing.expect(s.play(1));
    var got: std.ArrayList(f32) = .empty;
    defer got.deinit(gpa);
    var out: [480 * 2]f32 = undefined;
    var rounds: usize = 0;
    while (!s.ended() and rounds < 1000) : (rounds += 1) {
        s.update();
        a.render(&out);
        for (0..480) |i| try got.append(gpa, out[2 * i]);
    }
    try testing.expect(s.ended());
    // Mono into both channels; every sample the whole decode has, in order, then silence.
    try testing.expect(got.items.len >= whole.samples.len);
    for (whole.samples, 0..) |v, i| try testing.expectApproxEqAbs(v, got.items[i], 1e-6);
    try testing.expect(s.decodes > 0);
}

test "#1100: a seek drops what was decoded ahead; the position counts from it" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../media/testdata/opus_stream/long.opus");
    var whole = try opus_file.decode(gpa, bytes, .{});
    defer whole.deinit(gpa);
    const st = try stream_mod.Stream.open(gpa, .{ .memory = bytes });
    defer st.close();
    var a = audio.Audio.init(gpa, .{ .backend = .manual });
    defer a.deinit();
    a.start();
    const s = try Streamed.init(gpa, &a, st, .{});
    defer s.deinit();
    try testing.expect(s.play(1));
    var out: [480 * 2]f32 = undefined;
    a.render(&out);
    s.seek(5);
    try testing.expectEqual(@as(f64, 5), s.position());
    a.render(&out);
    try testing.expectApproxEqAbs(@as(f64, 5.01), s.position(), 1e-9);
    // Close to the whole decode at 5 s, the pre-roll done.
    var worst: f32 = 0;
    for (0..480 * 2) |i| worst = @max(worst, @abs(out[i] - whole.samples[5 * 48000 * 2 + i]));
    try testing.expect(worst < 0.02);
    try testing.expectApproxEqAbs(@as(f64, 12), s.length().?, 0.001);
}

test "#1100: decoded ahead in a task; an empty ring plays silence, never ends the voice" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../media/testdata/opus_stream/long.opus");
    const st = try stream_mod.Stream.open(gpa, .{ .memory = bytes });
    defer st.close();
    var a = audio.Audio.init(gpa, .{ .backend = .manual });
    defer a.deinit();
    a.start();
    const s = try Streamed.init(gpa, &a, st, .{ .ring_ms = 200 });
    defer s.deinit();
    // Nothing decoded yet (no update): silence, and it keeps playing.
    s.voice = try a.stream(.{ .ctx = s, .fill = Streamed.fill }, .{});
    var out: [480 * 2]f32 = undefined;
    a.render(&out);
    for (out) |v| try testing.expectEqual(@as(f32, 0), v);
    try testing.expect(!s.ended());
    s.useIo(testing.io);
    s.update();
    // The task fills the ring: wait for it.
    if (s.sync.?.launched) s.sync.?.group.await(testing.io) catch {};
    s.sync.?.launched = false;
    try testing.expect(s.sync.?.started > 0);
    try testing.expect(s.written >= 9000);
    a.render(&out);
    var loud = false;
    for (out) |v| loud = loud or v != 0;
    try testing.expect(loud);
}

test "#1120 review: a seek past the end is held to the length; the volume's set before a frame sounds" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../media/testdata/opus_stream/long.opus");
    const st = try stream_mod.Stream.open(gpa, .{ .memory = bytes });
    defer st.close();
    var a = audio.Audio.init(gpa, .{ .backend = .manual });
    defer a.deinit();
    a.start();
    const s = try Streamed.init(gpa, &a, st, .{});
    defer s.deinit();
    try testing.expect(s.play(0));
    var out: [480 * 2]f32 = undefined;
    a.render(&out);
    for (out) |v| try testing.expectEqual(@as(f32, 0), v);
    s.seek(30);
    try testing.expectApproxEqAbs(@as(f64, 12), s.position(), 1e-9);
    try testing.expectEqual(@as(u32, 500), s.refillMs());
}

test "#1120 review: a chain's songs heard in turn, each its own position, length and seeks" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../media/testdata/opus_stream/chained.opus");
    const st = try stream_mod.Stream.open(gpa, .{ .memory = bytes });
    defer st.close();
    var a = audio.Audio.init(gpa, .{ .backend = .manual });
    defer a.deinit();
    a.start();
    const s = try Streamed.init(gpa, &a, st, .{ .ring_ms = 2000 });
    defer s.deinit();
    try testing.expect(s.play(1));
    try testing.expectApproxEqAbs(@as(f64, 1.5), s.length().?, 1e-9);
    var out: [480 * 2]f32 = undefined;
    var rounds: usize = 0;
    // The decoding runs ahead into the second song; the first is still heard until its frames are.
    while (s.chain() == 0 and rounds < 1000) : (rounds += 1) {
        s.update();
        a.render(&out);
        if (s.chain() == 0) try testing.expect(s.position() <= 1.5);
    }
    try testing.expectEqual(@as(u32, 1), s.chain());
    try testing.expect(s.position() < 0.011);
    try testing.expectApproxEqAbs(@as(f64, 1), s.length().?, 1e-9);
    // A seek in the song heard, though the decoding may be in the next.
    s.seek(0.5);
    try testing.expectEqual(@as(u32, 1), s.chain());
    a.render(&out);
    try testing.expectEqual(@as(u32, 1), s.chain());
    try testing.expectApproxEqAbs(@as(f64, 0.51), s.position(), 1e-9);
    // Paused in the second song, it stays there, at what was heard.
    s.pause();
    try testing.expectEqual(@as(u32, 1), s.chain());
    try testing.expectApproxEqAbs(@as(f64, 0.51), s.position(), 1e-9);
}

test "#1120 review: the last song is heard once the stream's played out, past the latency" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../media/testdata/opus_stream/chained.opus");
    const st = try stream_mod.Stream.open(gpa, .{ .memory = bytes });
    defer st.close();
    // A sound server's latency (100 ms), no thread: the mix pulled here.
    var a = audio.Audio.init(gpa, .{ .backend = .pulse });
    defer a.deinit();
    const s = try Streamed.init(gpa, &a, st, .{ .ring_ms = 2000 });
    defer s.deinit();
    try testing.expect(s.play(1));
    var out: [480 * 2]f32 = undefined;
    var rounds: usize = 0;
    while (!s.ended() and rounds < 10000) : (rounds += 1) {
        s.update();
        a.render(&out);
    }
    try testing.expect(s.ended());
    try testing.expectEqual(@as(u32, 2), s.chain());
    try testing.expectApproxEqAbs(s.length().?, s.position(), 1e-9);
}

/// A streamed player of long.opus on a server's latency (100 ms) with no thread, the mix pulled by `render`, a
/// looped silence on hand as another voice; played a second.
const Played = struct {
    a: audio.Audio = undefined,
    st: *stream_mod.Stream = undefined,
    s: *Streamed = undefined,
    other: audio.Sound = undefined,
    out: [480 * 2]f32 = undefined,

    fn init(p: *Played) !void {
        try p.initFor(100); // a second
    }
    fn initFor(p: *Played, blocks: usize) !void {
        const gpa = testing.allocator;
        p.st = try stream_mod.Stream.open(gpa, .{ .memory = @embedFile("../media/testdata/opus_stream/long.opus") });
        errdefer p.st.close();
        p.a = audio.Audio.init(gpa, .{ .backend = .pulse });
        errdefer p.a.deinit();
        var silence: [4800]f32 = @splat(0);
        p.other = try p.a.load(.{ .rate = 48000, .channels = 1, .samples = &silence });
        p.s = try Streamed.init(gpa, &p.a, p.st, .{});
        try testing.expect(p.s.play(1));
        p.mix(blocks);
    }
    fn deinit(p: *Played) void {
        p.s.deinit();
        p.a.deinit();
        p.st.close();
    }
    fn mix(p: *Played, blocks: usize) void {
        for (0..blocks) |_| {
            p.s.update();
            p.a.render(&p.out);
        }
    }
    /// The next block's samples against the whole decode from frame `at`.
    fn expectFrom(p: *Played, at: usize) !void {
        const gpa = testing.allocator;
        var whole = try opus_file.decode(gpa, @embedFile("../media/testdata/opus_stream/long.opus"), .{});
        defer whole.deinit(gpa);
        p.s.update();
        p.a.render(&p.out);
        var worst: f32 = 0;
        for (0..480 * 2) |i| worst = @max(worst, @abs(p.out[i] - whole.samples[at * 2 + i]));
        try testing.expect(worst < 0.02);
    }
};

test "#1120 review: a pause the server's queue was dropped after goes back to what was heard, decoded again from there" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const taken = p.s.taken;
    p.s.pause();
    try testing.expectApproxEqAbs(@as(f64, 0.9), p.s.position(), 1e-9);
    // The audio thread finds nothing playing and drops what the server held, before the resume.
    _ = p.a.lookForTest(false, false);
    try testing.expect(p.s.play(1));
    // What was queued past what was heard is gone: decoded again from there.
    try testing.expect(p.s.taken != taken);
    try testing.expectApproxEqAbs(@as(f64, 0.9), p.s.position(), 1e-9);
    try p.expectFrom(43200);
}

test "#1120 review: resumed before the audio thread looked, the queue isn't dropped: it goes on from what was taken" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const taken = p.s.taken;
    p.s.pause();
    try testing.expect(p.s.play(1));
    try testing.expectEqual(taken, p.s.taken);
    // Its look comes after: the stream plays again, so nothing is dropped.
    const now = p.a.lookForTest(false, false);
    try testing.expect(now.busy);
    try testing.expectEqual(@as(u32, 0), p.a.flushes);
    try p.expectFrom(48000);
}

test "#1120 review: paused while another voice plays the queue out, a later flush doesn't take it back" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const v = try p.a.play(p.other, .{ .loop = true });
    const taken = p.s.taken;
    p.s.pause();
    _ = p.a.lookForTest(false, false); // the other voice plays: nothing dropped
    p.mix(20); // 200 ms: what the stream had queued heard
    p.a.stop(v);
    _ = p.a.lookForTest(false, false); // now dropped, long after
    try testing.expectEqual(@as(u32, 1), p.a.flushes);
    try testing.expect(p.s.play(1));
    try testing.expectEqual(taken, p.s.taken);
    try p.expectFrom(48000);
}

test "#1120 review: a flush partway through what was queued goes back to just what was heard" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const v = try p.a.play(p.other, .{ .loop = true });
    p.s.pause();
    p.mix(5); // 50 ms of the 100 the server held played out
    p.a.stop(v);
    _ = p.a.lookForTest(false, false);
    try testing.expect(p.s.play(1));
    try testing.expectApproxEqAbs(@as(f64, 0.95), p.s.position(), 1e-9);
    try p.expectFrom(45600);
}

test "#1120 review: many drops while paused keep the first: the tail it cut is decoded again" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    p.s.pause();
    _ = p.a.lookForTest(false, false); // the first drop, at the pause
    // Many more: another voice starting and stopping again and again.
    for (0..20) |_| {
        const v = try p.a.play(p.other, .{ .loop = true });
        _ = p.a.lookForTest(false, false);
        p.mix(1);
        p.a.stop(v);
        _ = p.a.lookForTest(false, false);
    }
    try testing.expect(p.a.flushes > 8);
    try testing.expect(p.s.play(1));
    try testing.expectApproxEqAbs(@as(f64, 0.9), p.s.position(), 1e-9);
    try p.expectFrom(43200);
}

test "#1120 review: paused while another voice plays the queue out, what's heard moves on with it" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const v = try p.a.play(p.other, .{ .loop = true });
    p.s.pause();
    try testing.expectApproxEqAbs(@as(f64, 0.9), p.s.position(), 1e-9);
    p.mix(5); // 50 ms of the 100 the server held
    try testing.expectApproxEqAbs(@as(f64, 0.95), p.s.position(), 1e-9);
    p.mix(20); // all of it
    try testing.expectApproxEqAbs(@as(f64, 1.0), p.s.position(), 1e-9);
    p.a.stop(v);
}

test "#1120 review: a drain that played the paused queue out isn't undone by a later drop" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const v = try p.a.play(p.other, .{ .loop = true });
    const taken = p.s.taken;
    p.s.pause();
    p.mix(2); // 20 ms, then the other voice's sound ends and the server plays out all it holds
    p.a.drainedForTest();
    try testing.expectApproxEqAbs(@as(f64, 1.0), p.s.position(), 1e-9);
    // Later the queue's dropped (the connection lost, a stop): nothing of ours was in it.
    p.a.stop(v);
    _ = p.a.lookForTest(false, false);
    try testing.expectEqual(@as(u32, 1), p.a.flushes);
    try testing.expect(p.s.play(1));
    try testing.expectEqual(taken, p.s.taken);
    try p.expectFrom(48000);
}

test "#1120 review: paused with less taken than the latency, what's heard is none until the server gets to it" {
    var p: Played = .{};
    try p.initFor(2); // 20 ms taken, the server holding 100
    defer p.deinit();
    const v = try p.a.play(p.other, .{ .loop = true });
    p.s.pause();
    p.mix(1); // 10 ms more of the mix: still before ours
    try testing.expectEqual(@as(f64, 0), p.s.position());
    p.mix(8); // 90 ms in: 10 ms of ours heard
    try testing.expectApproxEqAbs(@as(f64, 0.01), p.s.position(), 1e-9);
    p.a.stop(v);
}

test "#1120 review: resumed with the kept queue part played, what's heard doesn't go back" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const v = try p.a.play(p.other, .{ .loop = true });
    p.s.pause();
    p.mix(5); // 50 ms of ours played
    try testing.expectApproxEqAbs(@as(f64, 0.95), p.s.position(), 1e-9);
    try testing.expect(p.s.play(1));
    try testing.expectApproxEqAbs(@as(f64, 0.95), p.s.position(), 1e-9);
    var last = p.s.position();
    for (0..30) |_| {
        p.mix(1);
        const now = p.s.position();
        try testing.expect(now >= last);
        last = now;
    }
    p.a.stop(v);
}

test "#1120 review: a drain the server answered counts before a flush the same look decides" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const v = try p.a.play(p.other, .{ .loop = true });
    const taken = p.s.taken;
    p.s.pause();
    p.mix(2);
    // The other voice stops as the server answers its drain: one look sees both.
    p.a.stop(v);
    _ = p.a.lookForTest(false, true);
    try testing.expectEqual(@as(u32, 1), p.a.flushes);
    try testing.expect(p.s.play(1));
    try testing.expectEqual(taken, p.s.taken);
}

test "#1120 review: silence given while the ring ran dry isn't counted as what's still to be heard" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    // Nothing decoded: the ring runs dry, then 100 ms of silence more.
    while (p.s.taken < p.s.written) p.a.render(&p.out);
    for (0..10) |_| p.a.render(&p.out);
    // Decoding again: 50 ms of ours after the silence, the server holding 50 ms of each.
    p.mix(5);
    const heard: f64 = @floatFromInt(p.s.taken - 2400);
    try testing.expectApproxEqAbs(heard / 48000, p.s.position(), 1e-9);
    // Paused beside another voice, the server playing 30 ms more: 30 ms of the silence, none of ours.
    const v = try p.a.play(p.other, .{ .loop = true });
    p.s.pause();
    p.mix(3);
    try testing.expectApproxEqAbs(heard / 48000, p.s.position(), 1e-9);
    p.a.stop(v);
}

test "#1120 review: silence given between the resume and its recovery doesn't move what was heard at the pause" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    p.s.pause();
    _ = p.a.lookForTest(false, false); // dropped: nothing else playing
    // Between the voice let go and its recovery: the callback runs, its silence not yet counted.
    p.s.hold();
    p.s.resuming = true;
    p.s.release();
    p.a.pause(p.s.voice.?, false);
    for (0..4) |_| p.a.render(&p.out);
    try testing.expectEqual(@as(u64, 4 * 480), p.s.pending_gap);
    p.s.hold();
    p.s.resuming = false;
    p.s.paused = true;
    p.s.release();
    try testing.expect(p.s.play(1));
    try testing.expectApproxEqAbs(@as(f64, 0.9), p.s.position(), 1e-9);
    try testing.expectEqual(@as(u64, 0), p.s.pending_gap);
    try p.expectFrom(43200);
}

test "#1120 review: the mix given while paused counts in the output: a later drop goes back to what was heard, not further" {
    var p: Played = .{};
    try p.init();
    defer p.deinit();
    const v = try p.a.play(p.other, .{ .loop = true });
    p.s.pause();
    p.mix(5); // 50 ms of the other voice's mix after ours
    try testing.expect(p.s.play(1)); // no drop: on from what was taken
    p.mix(1); // 10 ms more of ours
    p.s.pause();
    p.a.stop(v);
    _ = p.a.lookForTest(false, false); // dropped
    try testing.expect(p.s.play(1));
    // The server held 100 ms: 10 ms of ours, 50 of the other's before it, and 40 of ours before that,
    // the queue heard to 0.96 s.
    try testing.expectApproxEqAbs(@as(f64, 0.96), p.s.position(), 1e-9);
    try p.expectFrom(46080);
}
