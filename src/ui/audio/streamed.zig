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
    /// Paused: what was heard then, and the server's flush count before it. Dropped since (`Audio.flushCount`
    /// moved), what it had queued was never heard: resumed from here; else that queue plays out, resumed from
    /// what was taken.
    paused: ?Paused = null,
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
    const Paused = struct { flushes: u32, mark: Mark, at: u64 };
    const Heard = struct { mark: Mark, at: u64 };

    /// The song heard (the lock held): marks of those before it dropped.
    fn audible(s: *Streamed) Mark {
        const h = s.heard();
        while (s.mark_len > 1 and s.marks[1].at <= h) {
            std.mem.copyForwards(Mark, s.marks[0 .. s.mark_len - 1], s.marks[1..s.mark_len]);
            s.mark_len -= 1;
        }
        return s.marks[0];
    }

    /// Frames heard of those taken (the lock held): paused, all of them once the queue played out.
    fn heard(s: *Streamed) u64 {
        return if (s.drained or s.paused != null) s.taken else s.taken -| s.latencyFrames();
    }

    /// The song heard and the frame of it (the lock held).
    fn view(s: *Streamed) Heard {
        if (s.paused) |p| if (s.audio.flushCount() != p.flushes) return .{ .mark = p.mark, .at = p.at };
        const m = s.audible();
        return .{ .mark = m, .at = m.base + (s.heard() -| m.at) };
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

    /// From now on decoded in tasks on `io`; no memory for it: decoded by `update` as before.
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
                s.hold();
                if (s.paused) |p| {
                    s.paused = null;
                    // The server dropped what was queued: decoded again from what was heard.
                    if (s.audio.flushCount() != p.flushes) s.seekTo(p.mark, p.at) else s.release();
                } else s.release();
                s.audio.setVolume(v, volume);
                s.audio.pause(v, false);
                return true;
            }
            s.voice = null;
        }
        s.update();
        s.voice = s.audio.stream(.{ .ctx = s, .fill = fill }, .{ .volume = volume }) catch return false;
        return true;
    }

    /// Pauses where it's heard. Whether the server drops what it had queued (nothing else playing) or plays it
    /// out (another voice keeps it going) is the audio thread's to find later: `play` asks `Audio.flushCount`.
    pub fn pause(s: *Streamed) void {
        const v = s.voice orelse return;
        if (s.paused != null) return;
        // The count before the pause: a flush it causes is counted after.
        const flushes = s.audio.flushCount();
        // Paused first, so nothing more is taken: the song and place heard read together after.
        s.audio.pause(v, true);
        s.hold();
        defer s.release();
        const m = s.audible();
        s.paused = .{ .flushes = flushes, .mark = m, .at = m.base + (s.taken -| s.latencyFrames() -| m.at) };
    }

    /// Goes to `t` seconds (NaN the start) of the song heard, held to its length, the frames decoded ahead
    /// dropped; decoded from there as `update` next runs.
    pub fn seek(s: *Streamed, t: f64) void {
        s.hold();
        const m = s.view().mark;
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
        s.drained = false;
        s.paused = null;
        s.release();
        s.update();
    }

    /// Where it's heard in its song, in seconds.
    pub fn position(s: *Streamed) f64 {
        s.hold();
        defer s.release();
        return @as(f64, @floatFromInt(s.view().at)) / rate;
    }

    /// The song heard's length in seconds, when the stream knows it.
    pub fn length(s: *Streamed) ?f64 {
        s.hold();
        defer s.release();
        const f = s.view().mark.frames orelse return null;
        return @as(f64, @floatFromInt(f)) / rate;
    }

    /// The song heard's `Stream.chain` (its tags are the stream's once the decoding's there too).
    pub fn chain(s: *Streamed) u32 {
        s.hold();
        defer s.release();
        return s.view().mark.chain;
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
        const frames = s.ring.len / channels;
        const have: usize = @intCast(@min(want, s.written - s.taken));
        for (0..have) |k| {
            const at: usize = @intCast((s.taken + k) % frames);
            out[k * 2] = s.ring[at * 2];
            out[k * 2 + 1] = s.ring[at * 2 + 1];
        }
        s.taken += have;
        if (have < want) {
            if (s.done and s.seek_to == null) {
                s.drained = true;
                return have;
            }
            @memset(out[have * channels .. want * channels], 0);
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

test "#1120 review: paused with the server's queue kept (no flush counted), it goes on from what was taken" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../media/testdata/opus_stream/long.opus");
    const st = try stream_mod.Stream.open(gpa, .{ .memory = bytes });
    defer st.close();
    var a = audio.Audio.init(gpa, .{ .backend = .pulse });
    defer a.deinit();
    // Nothing else plays, yet the audio thread hasn't dropped the queue (it may never: a voice started
    // before it looked): only a flush it counts rewinds.
    const s = try Streamed.init(gpa, &a, st, .{});
    defer s.deinit();
    try testing.expect(s.play(1));
    var out: [480 * 2]f32 = undefined;
    for (0..100) |_| {
        s.update();
        a.render(&out);
    }
    const taken = s.taken;
    s.pause();
    // Nothing decoded again: the mix keeps what it queued, and that plays out.
    try testing.expectEqual(taken, s.taken);
    try testing.expectApproxEqAbs(@as(f64, 1), s.position(), 1e-9);
    // The server never dropped it: resumed from what was taken.
    try testing.expect(s.play(1));
    try testing.expectEqual(taken, s.taken);
}

test "#1120 review: a pause the server's queue was dropped after goes back to what was heard, decoded again from there" {
    const gpa = testing.allocator;
    const bytes = @embedFile("../media/testdata/opus_stream/long.opus");
    var whole = try opus_file.decode(gpa, bytes, .{});
    defer whole.deinit(gpa);
    const st = try stream_mod.Stream.open(gpa, .{ .memory = bytes });
    defer st.close();
    // A server's latency (100 ms), no thread: the mix pulled here, the flush played by the test.
    var a = audio.Audio.init(gpa, .{ .backend = .pulse });
    defer a.deinit();
    const s = try Streamed.init(gpa, &a, st, .{});
    defer s.deinit();
    try testing.expect(s.play(1));
    var out: [480 * 2]f32 = undefined;
    for (0..100) |_| {
        s.update();
        a.render(&out);
    }
    try testing.expectApproxEqAbs(@as(f64, 0.9), s.position(), 1e-9);
    s.pause();
    // The audio thread drops what the server held, after the pause, whenever it gets to it.
    _ = a.flushes.fetchAdd(1, .release);
    try testing.expectApproxEqAbs(@as(f64, 0.9), s.position(), 1e-9);
    try testing.expect(s.play(1));
    // What was decoded ahead is gone; it's decoded again from where it was heard.
    try testing.expectEqual(@as(u64, 0), s.taken);
    try testing.expectApproxEqAbs(@as(f64, 0.9), s.position(), 0.0011);
    a.render(&out);
    var worst: f32 = 0;
    for (0..480 * 2) |i| worst = @max(worst, @abs(out[i] - whole.samples[43200 * 2 + i]));
    try testing.expect(worst < 0.02);
}
