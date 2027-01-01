//! `zui.audio` (#815): sound out. An app's `Audio` plays sounds (`Pcm`, a WAV decoded by `media.wav` or an
//! `assetSet`'s) and streams it fills itself, all mixed into one stream to the desktop's sound server (PulseAudio's
//! protocol, `platform/pulse/Client.zig`: pipewire-pulse on PipeWire desktops).
//!
//! The mixing and the server run on an audio thread of their own: the frame thread only asks (`play`, `pause`,
//! `stop`, `setVolume`), under a spin lock held for a few instructions, and never waits on the server. With no server
//! (`status` `unavailable`), `play` is `error.NoAudio`, so an app can disable its sound controls and say why.
//!
//! The mix: 48 kHz stereo floats. A voice reads its sound from its rate by linear interpolation (`Mixer.mix`), mono to
//! both sides, more channels than two their first two; scaled by its volume and the master volume, summed, held to
//! -1..1. A stream's callback fills that format itself.
//!
//! `Backend.manual` has no thread and no server: `render` pulls the mix, as a test's or a headless app's sink.
//!
//! ponytail: one mix stream (no per-sound mixer entries in the desktop's volume control), linear resampling (no
//! filter: fine for chimes and ambience, audible on music far from 48 kHz), no recording, Linux only (elsewhere
//! `unavailable`).
const std = @import("std");
const builtin = @import("builtin");
const wav = @import("../media/wav.zig");
const Client = @import("../platform/pulse/Client.zig");
const wire = @import("../platform/pulse/wire.zig");

const log = std.log.scoped(.audio);

/// A decoded sound: `media.wav.Pcm`.
pub const Pcm = wav.Pcm;

/// The mix's rate and channels.
pub const rate = 48_000;
pub const channels = 2;
/// Voices playing at once.
pub const max_voices = 32;
/// Sounds loaded at once.
pub const max_sounds = 64;
/// Volumes above this are held to it (a voice's and the master's).
pub const max_volume = 2.0;

/// A playing sound or stream. Stale once it ends or is stopped (its place reused): calls with it then do nothing.
pub const Voice = enum(u32) {
    _,

    fn of(index: usize, gen: u24) Voice {
        return @fromBackingInt(@intCast(@as(u32, gen) << 8 | @as(u32, @intCast(index))));
    }
    fn slot(v: Voice) usize {
        return @backingInt(v) & 0xff;
    }
    fn generation(v: Voice) u24 {
        return @intCast(@backingInt(v) >> 8);
    }
};

/// A sound loaded (`Audio.load`): the Audio's own copy of its samples, until `unload`. Stale after it.
pub const Sound = enum(u32) {
    _,

    fn of(index: usize, gen: u24) Sound {
        return @fromBackingInt(@intCast(@as(u32, gen) << 8 | @as(u32, @intCast(index))));
    }
    fn slot(s: Sound) usize {
        return @backingInt(s) & 0xff;
    }
    fn generation(s: Sound) u24 {
        return @intCast(@backingInt(s) >> 8);
    }
};

/// A stream the app fills itself, called on the audio thread with `out` (stereo frames at `rate`, interleaved, zeroed)
/// to fill; returns how many frames it filled, fewer than asked when it has ended. It runs with the `Audio`'s lock
/// held: it must not call that `Audio`'s methods (`play`, `stop`, `playing`...), or it and every caller wait for
/// ever. What it shares with the app's frames it guards itself.
pub const Callback = struct {
    ctx: *anyopaque,
    fill: *const fn (ctx: *anyopaque, out: []f32) usize,
};

pub const PlayOptions = struct {
    /// Back to the start at its end, until stopped.
    loop: bool = false,
    /// 1 as recorded; 0 silent, up to `max_volume`.
    volume: f32 = 1,
    /// Starts paused (`pause(v, false)` plays it).
    paused: bool = false,
};

pub const Error = error{
    /// No sound server: nothing can play.
    NoAudio,
    /// `max_voices` already play.
    TooManyVoices,
    /// `max_sounds` already loaded.
    TooManySounds,
    /// A sound unloaded (or never loaded).
    UnknownSound,
    OutOfMemory,
};

const Source = union(enum) {
    /// A loaded sound, by its place in `Mixer.sounds`.
    sound: usize,
    stream: Callback,
};

const Slot = struct {
    source: Source,
    /// Where it reads, in its own frames.
    pos: f64 = 0,
    /// Seconds mixed since it started, was moved or went on after a pause (#1094): what of the latency is its own.
    mixed: f64 = 0,
    /// #993: how fast it's read (its pitch with it), 1/16..16.
    speed: f32 = 1,
    loop: bool,
    volume: f32,
    paused: bool,
    /// Paused: the mix's clock then, and at the first drop of what the server held since (`Audio.resumeFrom`),
    /// or whether the server played it all out first (a drain answered).
    paused_at: u64 = 0,
    dropped_at: ?u64 = null,
    played_out: bool = false,
};

/// The voices and their mix: plain data, no lock (`Audio` holds one around it).
pub const Mixer = struct {
    slots: [max_voices]?Slot = @splat(null),
    generations: [max_voices]u24 = @splat(0),
    /// Loaded sounds: their samples the mixer's own (review of #815: never a caller's memory, which another thread
    /// could free while a voice reads it).
    sounds: [max_sounds]?Pcm = @splat(null),
    sound_generations: [max_sounds]u24 = @splat(0),
    master: f32 = 1,
    /// A voice was paused or stopped since `takeCut`: an end the app asked for, played out no further.
    cut: bool = false,
    /// Frames mixed so far: the mix's clock, a pause and a drop placed on it (`Audio.pauseAt`).
    frames_mixed: u64 = 0,
    /// A stream's frames before they're added in.
    scratch: [1024 * channels]f32 = undefined,

    fn add(m: *Mixer, source: Source, opts: PlayOptions) Error!Voice {
        for (&m.slots, 0..) |*s, i| if (s.* == null) {
            m.generations[i] +%= 1;
            s.* = .{ .source = source, .loop = opts.loop, .volume = held(opts.volume), .paused = opts.paused };
            return Voice.of(i, m.generations[i]);
        };
        return error.TooManyVoices;
    }

    /// Takes `pcm` (its samples `gpa`'s, now the mixer's) as a sound to play.
    pub fn adopt(m: *Mixer, pcm: Pcm) Error!Sound {
        for (&m.sounds, 0..) |*s, i| if (s.* == null) {
            m.sound_generations[i] +%= 1;
            s.* = pcm;
            return Sound.of(i, m.sound_generations[i]);
        };
        return error.TooManySounds;
    }

    fn soundIndex(m: *const Mixer, s: Sound) ?usize {
        const i = s.slot();
        if (i >= max_sounds or m.sound_generations[i] != s.generation() or m.sounds[i] == null) return null;
        return i;
    }

    /// Takes a sound out, its voices stopped; its samples, for the caller to free (after any lock around the mix).
    pub fn disown(m: *Mixer, s: Sound) ?Pcm {
        const i = m.soundIndex(s) orelse return null;
        for (&m.slots) |*v| if (v.*) |sl| if (sl.source == .sound and sl.source.sound == i) {
            v.* = null;
        };
        defer m.sounds[i] = null;
        return m.sounds[i];
    }

    pub fn play(m: *Mixer, s: Sound, opts: PlayOptions) Error!Voice {
        return m.add(.{ .sound = m.soundIndex(s) orelse return error.UnknownSound }, opts);
    }

    pub fn stream(m: *Mixer, cb: Callback, opts: PlayOptions) Error!Voice {
        return m.add(.{ .stream = cb }, opts);
    }

    fn get(m: *Mixer, v: Voice) ?*Slot {
        const i = v.slot();
        if (i >= max_voices or m.generations[i] != v.generation()) return null;
        if (m.slots[i]) |*s| return s;
        return null;
    }

    pub fn pause(m: *Mixer, v: Voice, paused: bool) void {
        if (m.get(v)) |s| {
            if (paused and !s.paused) m.cut = true;
            if (!paused and s.paused) s.mixed = 0;
            s.paused = paused;
        }
    }

    pub fn setVolume(m: *Mixer, v: Voice, volume: f32) void {
        if (m.get(v)) |s| s.volume = held(volume);
    }

    pub fn stop(m: *Mixer, v: Voice) void {
        if (m.get(v)) |s| {
            if (!s.paused) m.cut = true;
            m.slots[v.slot()] = null;
        }
    }

    /// Where a sound's voice reads, in seconds of its sound; null for a stream, or once ended or stopped.
    pub fn position(m: *Mixer, v: Voice) ?f64 {
        const s = m.get(v) orelse return null;
        const p = m.soundOf(s) orelse return null;
        return s.pos / @as(f64, @floatFromInt(p.rate));
    }

    /// Moves a sound's voice to `seconds` into its sound, held to its length (NaN the start); what was mixed ahead is
    /// cut, as a pause's. A stream's, or a stale voice, nothing.
    pub fn seek(m: *Mixer, v: Voice, seconds: f64) void {
        const s = m.get(v) orelse return;
        const p = m.soundOf(s) orelse return;
        const len: f64 = @floatFromInt(p.frames());
        const at = if (std.math.isNan(seconds)) 0 else seconds * @as(f64, @floatFromInt(p.rate));
        s.pos = std.math.clamp(at, 0, len);
        s.mixed = 0;
        if (!s.paused) m.cut = true;
    }

    fn soundOf(m: *Mixer, s: *const Slot) ?*const Pcm {
        return switch (s.source) {
            .sound => |i| if (m.sounds[i]) |*p| p else null,
            .stream => null,
        };
    }

    /// Where a sound's voice is heard, `latency_s` behind the mix but never before where it last started, was moved
    /// or went on (what was queued before that was cut); null as `position`.
    pub fn heard(m: *Mixer, v: Voice, latency_s: f64) ?f64 {
        const at = m.position(v) orelse return null;
        const s = m.get(v).?;
        // The queue's time is the mix's: in the sound's, times its speed.
        const lag = if (std.math.isFinite(latency_s)) std.math.clamp(latency_s * s.speed, 0, s.mixed) else 0;
        return @max(0, at - lag);
    }

    /// #993: reads a voice `speed` times as fast, its pitch moving with it (held to 1/16..16, NaN 1): a video
    /// played faster or slower. ponytail: no time stretch keeping the pitch.
    pub fn setSpeed(m: *Mixer, v: Voice, speed: f32) void {
        if (m.get(v)) |s| s.speed = if (std.math.isNan(speed)) 1 else std.math.clamp(speed, 1.0 / 16.0, 16);
    }

    /// Whether a voice was paused or stopped since the last call.
    pub fn takeCut(m: *Mixer) bool {
        defer m.cut = false;
        return m.cut;
    }

    /// Whether it still plays (or is paused): false once ended or stopped.
    pub fn playing(m: *Mixer, v: Voice) bool {
        return m.get(v) != null;
    }

    /// Any voice not paused: something to mix.
    pub fn busy(m: *const Mixer) bool {
        for (m.slots) |s| if (s) |sl| if (!sl.paused) return true;
        return false;
    }

    /// Mixes the voices into `out` (stereo frames at `rate`, overwritten), moving each along.
    pub fn mix(m: *Mixer, out: []f32) void {
        @memset(out, 0);
        for (&m.slots) |*entry| {
            const s = &(entry.* orelse continue);
            if (s.paused) continue;
            const gain = s.volume * m.master;
            const ended = switch (s.source) {
                .sound => |i| if (m.sounds[i]) |*p| mixPcm(s, p, out, gain) else true,
                .stream => |cb| m.mixStream(cb, out, gain),
            };
            if (ended) entry.* = null else s.mixed += @as(f64, @floatFromInt(out.len / channels)) / rate * s.speed;
        }
        for (out) |*x| x.* = std.math.clamp(x.*, -1, 1);
        m.frames_mixed += out.len / channels;
    }

    /// Adds a sound in; true when it ended.
    fn mixPcm(s: *Slot, p: *const Pcm, out: []f32, gain: f32) bool {
        const n = p.frames();
        if (n == 0 or p.channels == 0) return true;
        const step = @as(f64, @floatFromInt(p.rate)) / rate * s.speed;
        const len: f64 = @floatFromInt(n);
        var i: usize = 0;
        while (i < out.len) : (i += channels) {
            if (s.pos >= len) {
                if (!s.loop) return true;
                s.pos = @mod(s.pos, len);
            }
            const at: usize = @intFromFloat(s.pos);
            const frac: f32 = @floatCast(s.pos - @as(f64, @floatFromInt(at)));
            // The next frame: the start again when looping, silence past the end.
            const next: ?usize = if (at + 1 < n) at + 1 else if (s.loop) 0 else null;
            for (0..channels) |c| {
                const ch = if (p.channels == 1) 0 else @min(c, p.channels - 1);
                // #1094: an app's own samples may hold NaN or infinities: silence, never a poisoned sum.
                const a = finiteOr0(p.samples[at * p.channels + ch]);
                const b = if (next) |k| finiteOr0(p.samples[k * p.channels + ch]) else 0;
                out[i + c] += (a + (b - a) * frac) * gain;
            }
            s.pos += step;
        }
        if (!s.loop and s.pos >= len) return true;
        return false;
    }

    /// Adds a stream in, a piece at a time; true when it filled fewer frames than asked (ended).
    fn mixStream(m: *Mixer, cb: Callback, out: []f32, gain: f32) bool {
        var off: usize = 0;
        while (off < out.len) {
            const want = @min(out.len - off, m.scratch.len);
            const buf = m.scratch[0..want];
            @memset(buf, 0);
            const frames = @min(cb.fill(cb.ctx, buf), want / channels);
            for (buf[0 .. frames * channels], 0..) |x, k| out[off + k] += finiteOr0(x) * gain;
            if (frames * channels < want) return true;
            off += want;
        }
        return false;
    }
};

fn held(v: f32) f32 {
    if (std.math.isNan(v)) return 1;
    return std.math.clamp(v, 0, max_volume);
}

fn finiteOr0(x: f32) f32 {
    return if (std.math.isFinite(x)) x else 0;
}

/// An app's sound out: a mixer, and an audio thread feeding it to the sound server.
pub const Audio = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    mixer: Mixer = .{},
    lock: std.atomic.Value(bool) = .init(false),
    state: std.atomic.Value(Status) = .init(.starting),
    quit: std.atomic.Value(bool) = .init(false),
    /// What the server held dropped (a flush decided, or the connection gone), under the lock: how many times.
    /// Each paused voice keeps the mix's clock at the first since its pause (`Slot.dropped_at`).
    flushes: u32 = 0,
    thread: ?std.Thread = null,

    /// A function and its context, called from the audio thread.
    pub const Notify = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque) void,
    };

    /// `status` set; `on_status` told when it changed.
    fn setStatus(a: *Audio, s: Status) void {
        if (a.state.swap(s, .acq_rel) == s) return;
        if (a.opts.on_status) |n| n.call(n.ctx);
    }

    pub const Status = enum(u8) {
        /// Connecting to the sound server (at `start`, again after it went away).
        starting,
        /// Playing what's asked.
        ready,
        /// No sound server: `play` is `error.NoAudio`.
        unavailable,
    };

    pub const Backend = enum {
        /// The desktop's sound server, on an audio thread.
        pulse,
        /// No thread, no server: `render` pulls the mix (a test's or a headless app's sink).
        manual,
    };

    pub const Options = struct {
        backend: Backend = .pulse,
        /// The app's name and id, as the desktop's volume control shows them.
        name: []const u8 = "zui",
        app_id: []const u8 = "",
        /// Where the server and the cookie are (`Client.Env`; the app reads it from its environment).
        env: Client.Env = .{},
        /// Bytes the server keeps queued ahead: the latency, 100 ms by default (a sound starts at most this late).
        latency_ms: u32 = 100,
        /// How long to wait before connecting again once the server went away.
        retry_ms: u32 = 5000,
        /// Told on the audio thread each time `status` changes: an app's `Ui.wake`, so its frames show it (the
        /// sound controls off while it's `unavailable`). Must return quickly and not call the `Audio`.
        on_status: ?Notify = null,
        /// Test only: a connected socket to use instead of the server's (`Client.handshake` on it).
        test_fd: ?std.os.linux.fd_t = null,
    };

    pub fn init(gpa: std.mem.Allocator, opts: Options) Audio {
        return .{ .gpa = gpa, .opts = opts };
    }

    /// Starts the audio thread (it connects to the server); `a` must not move after. Manual: ready at once.
    pub fn start(a: *Audio) void {
        if (a.opts.backend == .manual) return a.setStatus(.ready);
        if (builtin.os.tag != .linux or builtin.single_threaded) return a.setStatus(.unavailable);
        a.thread = std.Thread.spawn(.{}, run, .{a}) catch |err| {
            log.info("no audio thread: {t}", .{err});
            a.setStatus(.unavailable);
            return;
        };
    }

    /// Stops the thread (its stream deleted), drops every voice and frees every sound.
    pub fn deinit(a: *Audio) void {
        a.quit.store(true, .release);
        if (a.thread) |t| t.join();
        for (&a.mixer.sounds) |*s| if (s.*) |p| a.gpa.free(p.samples);
        a.* = undefined;
    }

    pub fn status(a: *const Audio) Status {
        return a.state.load(.acquire);
    }

    fn hold(a: *Audio) void {
        var spins: u32 = 0;
        while (a.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins % 128 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }
    fn release(a: *Audio) void {
        a.lock.store(false, .release);
    }

    /// A copy of `pcm`'s samples, the Audio's own until `unload` (the caller's may go at once).
    pub fn load(a: *Audio, pcm: Pcm) Error!Sound {
        const copy: Pcm = .{ .rate = pcm.rate, .channels = pcm.channels, .samples = try a.gpa.dupe(f32, pcm.samples) };
        a.hold();
        const s = a.mixer.adopt(copy) catch |err| {
            a.release();
            a.gpa.free(copy.samples);
            return err;
        };
        a.release();
        return s;
    }

    /// Stops the sound's voices and frees its samples. The mix reads them only under the lock, so once it's let go
    /// nothing will.
    pub fn unload(a: *Audio, s: Sound) void {
        a.hold();
        const gone = a.mixer.disown(s);
        a.release();
        if (gone) |p| a.gpa.free(p.samples);
    }

    /// Plays a loaded sound. `error.NoAudio` with no server.
    pub fn play(a: *Audio, s: Sound, opts: PlayOptions) Error!Voice {
        if (a.status() == .unavailable) return error.NoAudio;
        a.hold();
        defer a.release();
        return a.mixer.play(s, opts);
    }

    /// Plays a stream the app fills (`Callback`, on the audio thread).
    pub fn stream(a: *Audio, cb: Callback, opts: PlayOptions) Error!Voice {
        if (a.status() == .unavailable) return error.NoAudio;
        a.hold();
        defer a.release();
        return a.mixer.stream(cb, opts);
    }

    /// Pauses `v`, its place on the mix's clock kept for `resumeFrom`.
    pub fn pauseAt(a: *Audio, v: Voice) void {
        a.hold();
        defer a.release();
        const s = a.mixer.get(v) orelse return;
        if (s.paused) return;
        a.mixer.pause(v, true);
        s.paused_at = a.mixer.frames_mixed;
        s.dropped_at = null;
        s.played_out = false;
    }

    /// Frames of the mix the server played past `v`'s pause: up to its first drop since, all of it
    /// (`maxInt`) once a drain played it out. What of its queued frames was heard while it's paused.
    pub fn pausedPlayed(a: *Audio, v: Voice) u64 {
        a.hold();
        defer a.release();
        const s = a.mixer.get(v) orelse return 0;
        if (!s.paused) return 0;
        return playedOf(s, a.mixer.frames_mixed);
    }

    fn playedOf(s: *const Slot, now: u64) u64 {
        if (s.played_out) return std.math.maxInt(u64);
        return (s.dropped_at orelse now) -| s.paused_at;
    }

    /// What the server did with a paused voice's queue (`resumeFrom`): the frames of the mix it played past the
    /// pause (up to its first drop; `maxInt` played out), and whether it dropped the rest.
    pub const Resumed = struct { played: u64, dropped: bool };

    /// Plays `v` again after `pauseAt`, told what the server did with what it had queued. Read and let go under
    /// one lock, so no flush is decided between the two.
    pub fn resumeFrom(a: *Audio, v: Voice) Resumed {
        a.hold();
        defer a.release();
        const s = a.mixer.get(v) orelse return .{ .played = std.math.maxInt(u64), .dropped = false };
        const r: Resumed = .{ .played = playedOf(s, a.mixer.frames_mixed), .dropped = !s.played_out and s.dropped_at != null };
        s.dropped_at = null;
        s.played_out = false;
        a.mixer.pause(v, false);
        return r;
    }

    /// The audio thread's look, for tests playing it (`look`).
    pub const lookForTest = if (builtin.is_test) look else {};

    /// A drain answered, for tests playing the audio thread.
    pub fn drainedForTest(a: *Audio) void {
        a.hold();
        defer a.release();
        a.notePlayedOut();
    }

    /// A flush decided (the lock held): counted, and each paused voice's first since its pause kept, however
    /// many follow.
    fn noteFlush(a: *Audio) void {
        a.flushes +%= 1;
        for (&a.mixer.slots) |*entry| {
            const s = &(entry.* orelse continue);
            if (s.paused and s.dropped_at == null and !s.played_out) s.dropped_at = a.mixer.frames_mixed;
        }
    }

    /// A drain answered (the lock held): what paused voices had queued was all played.
    fn notePlayedOut(a: *Audio) void {
        for (&a.mixer.slots) |*entry| {
            const s = &(entry.* orelse continue);
            if (s.paused and s.dropped_at == null) s.played_out = true;
        }
    }

    pub fn pause(a: *Audio, v: Voice, paused: bool) void {
        a.hold();
        defer a.release();
        a.mixer.pause(v, paused);
    }

    pub fn stop(a: *Audio, v: Voice) void {
        a.hold();
        defer a.release();
        a.mixer.stop(v);
    }

    pub fn setVolume(a: *Audio, v: Voice, volume: f32) void {
        a.hold();
        defer a.release();
        a.mixer.setVolume(v, volume);
    }

    /// Every voice's volume times this (1 as given).
    pub fn setMasterVolume(a: *Audio, volume: f32) void {
        a.hold();
        defer a.release();
        a.mixer.master = held(volume);
    }

    pub fn playing(a: *Audio, v: Voice) bool {
        a.hold();
        defer a.release();
        return a.mixer.playing(v);
    }

    /// Where a sound's voice is heard, in seconds of its sound (#1094): the mixer's place less what the server holds
    /// queued ahead (`latencyNs`, `Mixer.heard`), not before 0; null for a stream, or once it ended or was stopped. A player's clock.
    /// ponytail: the latency asked for, not the server's measured one (no GET_PLAYBACK_LATENCY): within it.
    pub fn position(a: *Audio, v: Voice) ?f64 {
        a.hold();
        defer a.release();
        return a.mixer.heard(v, @as(f64, @floatFromInt(a.latencyNs())) / std.time.ns_per_s);
    }

    /// Moves a sound's voice to `seconds` into its sound (`Mixer.seek`): the server's queue flushed.
    pub fn seek(a: *Audio, v: Voice, seconds: f64) void {
        a.hold();
        defer a.release();
        a.mixer.seek(v, seconds);
    }

    /// #993: a voice read `speed` times as fast (`Mixer.setSpeed`).
    pub fn setSpeed(a: *Audio, v: Voice, speed: f32) void {
        a.hold();
        defer a.release();
        a.mixer.setSpeed(v, speed);
    }

    /// How far ahead of what's heard the mix runs: the server's queue; the manual backend's 0.
    pub fn latencyNs(a: *const Audio) u64 {
        return if (a.opts.backend == .manual) 0 else @as(u64, a.opts.latency_ms) * std.time.ns_per_ms;
    }

    /// The mix into `out` (stereo frames at `rate`): what the thread sends; a manual backend's sink calls it.
    pub fn render(a: *Audio, out: []f32) void {
        a.hold();
        defer a.release();
        a.mixer.mix(out);
    }

    /// Whether anything plays, and whether a voice was paused or stopped since the last look; a drain the
    /// server answered (`drained`) noted first, then a flush that calls for (nothing playing, the stream not
    /// `corked`), under the same lock, so a resume sees both.
    fn look(a: *Audio, corked: bool, drained: bool) struct { busy: bool, cut: bool } {
        a.hold();
        defer a.release();
        if (drained) a.notePlayedOut();
        const busy = a.mixer.busy();
        const cut = a.mixer.takeCut();
        if (!busy and cut and !corked) a.noteFlush();
        return .{ .busy = busy, .cut = cut };
    }

    fn run(a: *Audio) void {
        while (!a.quit.load(.acquire)) {
            a.session() catch |err| switch (err) {
                error.NoServer, error.AccessDenied => {
                    log.info("no sound server ({t}): audio is off", .{err});
                    a.setStatus(.unavailable);
                },
                else => {
                    log.info("the sound server went away ({t}): connecting again in {d} ms", .{ err, a.opts.retry_ms });
                    a.setStatus(.starting);
                },
            };
            if (a.opts.test_fd != null) return; // a test's socket: one session
            a.sleep(a.opts.retry_ms);
        }
    }

    /// Waits `ms`, or less when asked to quit.
    fn sleep(a: *Audio, ms: u32) void {
        var left = ms;
        while (left > 0 and !a.quit.load(.acquire)) {
            const step = @min(left, 50);
            _ = std.os.linux.poll(&[0]std.os.linux.pollfd{}, 0, @intCast(step));
            left -= step;
        }
    }

    /// One connection: a stream fed until the server goes or `deinit` asks.
    fn session(a: *Audio) Client.Error!void {
        var c = if (a.opts.test_fd) |fd|
            try Client.handshake(fd, &@as([wire.cookie_len]u8, @splat(0)), a.opts.name, a.opts.app_id, Client.now() + Client.open_ms)
        else
            try Client.open(a.gpa, a.opts.env, a.opts.name, a.opts.app_id);
        defer c.close();
        // What the server held goes with the connection.
        defer {
            a.hold();
            a.noteFlush();
            a.release();
        }
        const spec: wire.Spec = .{ .format = .f32le, .rate = rate, .channels = channels };
        const target: u32 = @intCast(@min(@as(u64, a.opts.latency_ms) * rate / 1000, rate) * spec.frameSize());
        const s = try c.create(.{ .spec = spec, .name = a.opts.name, .target = target, .corked = true }, Client.now() + Client.open_ms);
        a.setStatus(.ready);
        var corked = true;
        // Nothing left to mix, the server still playing what it holds: corked once it says it played out.
        var draining = false;
        var block: [960 * channels]f32 = undefined; // 20 ms
        while (!a.quit.load(.acquire)) {
            // Corked while nothing plays: the server asks for nothing, the thread sleeps. A sound that ended by
            // itself plays out first (review of #1074: corked at once, its last samples waited in the server for
            // the next sound); one the app paused or stopped is dropped there.
            const now = a.look(corked, draining and c.state(s).drained);
            if (now.busy) {
                draining = false;
                if (corked) {
                    try c.cork(s, false, Client.now() + 1000);
                    corked = false;
                }
            } else if (!corked) {
                if (now.cut) {
                    try c.flush(s, Client.now() + 1000);
                    try c.cork(s, true, Client.now() + 1000);
                    corked = true;
                    draining = false;
                } else if (!draining) {
                    try c.drain(s, Client.now() + 1000);
                    draining = true;
                } else if (c.state(s).drained) {
                    try c.cork(s, true, Client.now() + 1000);
                    corked = true;
                    draining = false;
                }
            }
            try c.poll(if (corked or draining) 50 else 10);
            if (c.state(s).killed) return error.Disconnected;
            // Whole frames of what the server asked, a block at a most (review of #1074: credit under a block's
            // waited for more that never came).
            while (!corked and !draining) {
                const frames: usize = @intCast(@min(c.state(s).wanted / (channels * @sizeOf(f32)), block.len / channels));
                if (frames == 0) break;
                const piece = block[0 .. frames * channels];
                a.render(piece);
                _ = try c.write(s, std.mem.sliceAsBytes(piece), Client.now() + 1000);
            }
        }
        c.delete(s, Client.now() + 200) catch {};
    }
};

const testing = std.testing;

fn testPcm(rate_: u32, ch: u8, samples: []f32) Pcm {
    return .{ .rate = rate_, .channels = ch, .samples = samples };
}

test "#815: a mono sound at the mix's rate plays on both sides, then ends; its voice goes stale" {
    var m: Mixer = .{};
    var s = [_]f32{ 0.5, -0.25, 1 };
    const p = testPcm(rate, 1, &s);
    const v = try m.play(try m.adopt(p), .{});
    var out: [8]f32 = undefined;
    m.mix(&out);
    try testing.expectEqualSlices(f32, &.{ 0.5, 0.5, -0.25, -0.25, 1, 1, 0, 0 }, &out);
    try testing.expect(!m.playing(v));
    // Its place reused: the old voice changes nothing.
    const w = try m.play(try m.adopt(p), .{});
    m.pause(v, true);
    m.stop(v);
    try testing.expect(m.playing(w));
}

test "#815: another rate is read by linear interpolation; a loop wraps to its start" {
    var m: Mixer = .{};
    var s = [_]f32{ 0, 1 }; // 24 kHz: each frame twice as long
    const p = testPcm(rate / 2, 1, &s);
    _ = try m.play(try m.adopt(p), .{ .loop = true });
    var out: [12]f32 = undefined;
    m.mix(&out);
    // 0, 0.5 (halfway), 1, then halfway back to the start, then the start again...
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0.5, 0.5, 1, 1, 0.5, 0.5, 0, 0, 0.5, 0.5 }, &out);
}

test "#815: paused voices are silent and resume where they were; volumes scale, sums are held to -1..1" {
    var m: Mixer = .{};
    var s = [_]f32{ 0.25, 0.5, 0.75, 1 };
    const p = testPcm(rate, 1, &s);
    const v = try m.play(try m.adopt(p), .{ .paused = true });
    var out: [4]f32 = undefined;
    m.mix(&out);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &out);
    m.pause(v, false);
    m.setVolume(v, 2);
    m.mix(&out);
    try testing.expectEqualSlices(f32, &.{ 0.5, 0.5, 1, 1 }, &out);
    // A second voice: the sum held to 1; the master halves it all.
    _ = try m.play(try m.adopt(p), .{});
    m.mix(&out);
    try testing.expectEqualSlices(f32, &.{ 1, 1, 1, 1 }, &out);
    m.master = 0.25;
    m.setVolume(v, std.math.nan(f32)); // NaN: as recorded
    var s2 = [_]f32{ 1, 1 };
    const q = testPcm(rate, 1, &s2);
    var n: Mixer = .{ .master = 0.5 };
    _ = try n.play(try n.adopt(q), .{ .volume = -3 }); // held to 0
    _ = try n.play(try n.adopt(q), .{ .volume = 1 });
    n.mix(&out);
    try testing.expectEqualSlices(f32, &.{ 0.5, 0.5, 0.5, 0.5 }, &out);
}

test "#1094: a voice's position in its sound's seconds; seek moves it, held to the sound, and cuts what was queued" {
    var m: Mixer = .{};
    var samples: [rate / 2]f32 = @splat(0.25); // half a second at 24 kHz is a second
    const p = testPcm(rate / 2, 1, &samples);
    const v = try m.play(try m.adopt(p), .{});
    try testing.expectEqual(@as(?f64, 0), m.position(v));
    var out: [rate / 4 * channels]f32 = undefined; // a quarter second of the mix
    m.mix(&out);
    try testing.expectApproxEqAbs(@as(f64, 0.25), m.position(v).?, 1e-9);
    _ = m.takeCut();
    m.seek(v, 0.75);
    try testing.expectApproxEqAbs(@as(f64, 0.75), m.position(v).?, 1e-9);
    try testing.expect(m.takeCut());
    m.seek(v, 9);
    try testing.expectApproxEqAbs(@as(f64, 1), m.position(v).?, 1e-9);
    m.seek(v, -3);
    try testing.expectEqual(@as(?f64, 0), m.position(v));
    m.seek(v, std.math.nan(f64));
    try testing.expectEqual(@as(?f64, 0), m.position(v));
    m.seek(v, 1);
    m.mix(&out); // at its end: ended
    try testing.expectEqual(@as(?f64, null), m.position(v));
    // A stream has no position of its own.
    const Silent = struct {
        fn fill(_: *anyopaque, o: []f32) usize {
            return o.len / channels;
        }
    };
    var ctx: u8 = 0;
    const st = try m.stream(.{ .ctx = &ctx, .fill = Silent.fill }, .{});
    try testing.expectEqual(@as(?f64, null), m.position(st));
    m.seek(st, 1); // nothing
    try testing.expect(m.playing(st));
}

test "#1094: what's heard lags the mix by the latency, but never before where it last started or was moved to" {
    var m: Mixer = .{};
    var samples: [rate]f32 = @splat(0);
    const v = try m.play(try m.adopt(testPcm(rate, 1, &samples)), .{});
    m.seek(v, 0.5);
    try testing.expectApproxEqAbs(@as(f64, 0.5), m.heard(v, 0.1).?, 1e-9);
    var out: [rate / 20 * channels]f32 = undefined; // 50 ms mixed: none of it heard yet
    m.mix(&out);
    try testing.expectApproxEqAbs(@as(f64, 0.5), m.heard(v, 0.1).?, 1e-9);
    m.mix(&out);
    m.mix(&out); // 150 ms mixed: 50 heard
    try testing.expectApproxEqAbs(@as(f64, 0.55), m.heard(v, 0.1).?, 1e-9);
    m.pause(v, true);
    m.pause(v, false); // a resume starts the lag again
    try testing.expectApproxEqAbs(@as(f64, 0.65), m.heard(v, 0.1).?, 1e-9);
}

test "#993: a voice's speed: read faster or slower (its pitch with it), held to 1/16..16; what's heard lags in its time" {
    var m: Mixer = .{};
    var samples: [rate * 4]f32 = @splat(0);
    const v = try m.play(try m.adopt(testPcm(rate, 1, &samples)), .{});
    m.setSpeed(v, 2);
    var out: [rate / 10 * channels]f32 = undefined; // 100 ms of the mix: 200 ms of the sound
    m.mix(&out);
    try testing.expectApproxEqAbs(@as(f64, 0.2), m.position(v).?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.1), m.heard(v, 0.05).?, 1e-9);
    m.setSpeed(v, 1000);
    m.mix(&out); // held to 16: 1.6 s on
    try testing.expectApproxEqAbs(@as(f64, 1.8), m.position(v).?, 1e-9);
    m.setSpeed(v, std.math.nan(f32));
    m.mix(&out);
    try testing.expectApproxEqAbs(@as(f64, 1.9), m.position(v).?, 1e-9);
}

test "#1094: a sound's samples that aren't finite mix as silence" {
    var m: Mixer = .{};
    var samples = [_]f32{ std.math.nan(f32), std.math.inf(f32) };
    _ = try m.play(try m.adopt(testPcm(rate, 1, &samples)), .{});
    var out: [4]f32 = undefined;
    m.mix(&out);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &out);
}

test "#1094: the Audio's heard position: the manual backend's as mixed, the server's less its latency" {
    var a: Audio = .init(testing.allocator, .{ .backend = .manual });
    a.start();
    defer a.deinit();
    try testing.expectEqual(@as(u64, 0), a.latencyNs());
    var samples: [rate]f32 = @splat(0);
    const v = try a.play(try a.load(testPcm(rate, 1, &samples)), .{});
    var out: [rate / 10 * channels]f32 = undefined;
    a.render(&out);
    try testing.expectApproxEqAbs(@as(f64, 0.1), a.position(v).?, 1e-9);
    a.seek(v, 0.5);
    try testing.expectApproxEqAbs(@as(f64, 0.5), a.position(v).?, 1e-9);
    var b: Audio = .init(testing.allocator, .{ .backend = .manual, .latency_ms = 100 });
    b.opts.backend = .pulse; // as the server's: what's queued ahead not yet heard
    defer b.deinit();
    try testing.expectEqual(@as(u64, 100 * std.time.ns_per_ms), b.latencyNs());
}

test "#815: stereo plays as it is; more channels take their first two; at most max_voices" {
    var m: Mixer = .{};
    var s = [_]f32{ 0.1, 0.2, 0.3 };
    const p = testPcm(rate, 3, &s);
    _ = try m.play(try m.adopt(p), .{});
    var out: [2]f32 = undefined;
    m.mix(&out);
    try testing.expectEqualSlices(f32, &.{ 0.1, 0.2 }, &out);
    var full: Mixer = .{};
    for (0..max_voices) |_| _ = try full.play(try full.adopt(p), .{ .loop = true });
    try testing.expectError(error.TooManyVoices, full.play(try full.adopt(p), .{}));
}

test "#815: a stream fills its frames itself; one that fills fewer has ended; not finite is silence" {
    const Ramp = struct {
        left: usize,
        fn fill(ctx: *anyopaque, out: []f32) usize {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(out.len / channels, r.left);
            for (0..n) |i| {
                out[i * 2] = 0.5;
                out[i * 2 + 1] = std.math.inf(f32);
            }
            r.left -= n;
            return n;
        }
    };
    var r: Ramp = .{ .left = 3 };
    var m: Mixer = .{};
    const v = try m.stream(.{ .ctx = &r, .fill = Ramp.fill }, .{});
    var out: [8]f32 = undefined;
    m.mix(&out);
    try testing.expectEqualSlices(f32, &.{ 0.5, 0, 0.5, 0, 0.5, 0, 0, 0 }, &out);
    try testing.expect(!m.playing(v));
}

test "#815: the manual backend: plays, pauses, stops through the lock, render pulls the mix" {
    var a: Audio = .init(testing.allocator, .{ .backend = .manual });
    a.start();
    defer a.deinit();
    try testing.expectEqual(Audio.Status.ready, a.status());
    var s = [_]f32{ 0.5, 0.5, 0.5, 0.5 };
    const p = testPcm(rate, 1, &s);
    const v = try a.play(try a.load(p), .{ .loop = true });
    var out: [4]f32 = undefined;
    a.render(&out);
    try testing.expectEqualSlices(f32, &.{ 0.5, 0.5, 0.5, 0.5 }, &out);
    a.pause(v, true);
    a.render(&out);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &out);
    a.stop(v);
    try testing.expect(!a.playing(v));
}

test "#815: with no sound server audio is unavailable and play says NoAudio" {
    if (builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    var a: Audio = .init(testing.allocator, .{ .env = .{ .xdg_runtime_dir = "/nonexistent-zui-test" }, .retry_ms = 50 });
    a.start();
    defer a.deinit();
    const deadline = Client.now() + 2000;
    while (a.status() != .unavailable and Client.now() < deadline) std.Thread.yield() catch {};
    try testing.expectEqual(Audio.Status.unavailable, a.status());
    var s = [_]f32{0};
    const p = testPcm(rate, 1, &s);
    try testing.expectError(error.NoAudio, a.play(try a.load(p), .{}));
}

test "#815: the audio thread: a stream to the server, uncorked when a sound plays, the mix sent as it's asked for" {
    if (builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    const linux = std.os.linux;
    var sp: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
    defer _ = linux.close(sp[1]);
    _ = linux.fcntl(sp[0], linux.F.SETFL, linux.fcntl(sp[0], linux.F.GETFL, 0) | 0o4000);
    // The server's answers: auth, name, the stream (channel 4, f32 stereo), then room for 40 ms.
    var buf: [512]u8 = undefined;
    const Say = struct {
        fn frame(fd: linux.fd_t, payload: []const u8) void {
            const h: wire.Header = .{ .length = @intCast(payload.len), .channel = wire.packet_channel };
            _ = linux.sendto(fd, &h.encode(), wire.header_len, 0, null, 0);
            _ = linux.sendto(fd, payload.ptr, payload.len, 0, null, 0);
        }
    };
    const spec: wire.Spec = .{ .format = .f32le, .rate = rate, .channels = channels };
    inline for (.{ .{ 0, 35 }, .{ 1, 7 } }) |r| {
        var w: wire.Writer = .{ .buf = &buf };
        try wire.begin(&w, .reply, r[0]);
        try w.putU32(r[1]);
        Say.frame(sp[1], w.slice());
    }
    {
        var w: wire.Writer = .{ .buf = &buf };
        try wire.begin(&w, .reply, 2);
        for ([_]u32{ 4, 9, 0, 1 << 20, 38400, 38400, 3840 }) |x| try w.putU32(x);
        try w.putSpec(spec);
        try w.putMap(2);
        try w.putU32(1);
        try w.putString("sink");
        try w.putBool(false);
        try w.putRaw("U\x00\x00\x00\x00\x00\x00\x00\x00" ++ "fB\x01PN");
        Say.frame(sp[1], w.slice());
        w = .{ .buf = &buf };
        try wire.begin(&w, .request, wire.no_tag);
        try w.putU32(4);
        try w.putU32(960 * 2 * 4 * 2); // 40 ms
        Say.frame(sp[1], w.slice());
    }
    var a: Audio = .init(testing.allocator, .{ .test_fd = sp[0] });
    a.start();
    defer a.deinit();
    var deadline = Client.now() + 3000;
    while (a.status() != .ready and Client.now() < deadline) std.Thread.yield() catch {};
    try testing.expectEqual(Audio.Status.ready, a.status());
    var s: [960]f32 = @splat(0.25);
    const p = testPcm(rate, 1, &s);
    _ = try a.play(try a.load(p), .{ .loop = true });
    // The server's side: an uncork, then audio frames on channel 4 holding 0.25s.
    var got: [64 * 1024]u8 = undefined;
    var len: usize = 0;
    deadline = Client.now() + 3000;
    var audio_bytes: usize = 0;
    var uncorked = false;
    while (Client.now() < deadline and audio_bytes < 960 * 2 * 4 * 2) {
        var pf = [_]linux.pollfd{.{ .fd = sp[1], .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&pf, 1, 100) == 0) continue;
        const n = linux.read(sp[1], got[len..].ptr, got.len - len);
        if (n == 0 or linux.errno(n) != .SUCCESS) break;
        len += n;
        // Walk whole frames.
        var off: usize = 0;
        while (len - off >= wire.header_len) {
            const fl = std.mem.readInt(u32, got[off..][0..4], .big);
            const ch = std.mem.readInt(u32, got[off + 4 ..][0..4], .big);
            if (len - off < wire.header_len + fl) break;
            const body = got[off + wire.header_len ..][0..fl];
            if (ch == wire.packet_channel) {
                if (std.mem.startsWith(u8, body, "L\x00\x00\x00\x29") and body[body.len - 1] == '0') uncorked = true;
            } else {
                try testing.expectEqual(@as(u32, 4), ch);
                const first: f32 = @bitCast(std.mem.readInt(u32, body[0..4], .little));
                try testing.expectEqual(@as(f32, 0.25), first);
                audio_bytes += fl;
            }
            off += wire.header_len + fl;
        }
        std.mem.copyForwards(u8, got[0 .. len - off], got[off..len]);
        len -= off;
    }
    try testing.expect(uncorked);
    try testing.expectEqual(@as(usize, 960 * 2 * 4 * 2), audio_bytes);
}

test "live: a sound plays through the desktop's sound server (ZUI_AUDIO_PLAY=1: audible, a quiet 0.4 s tone)" {
    if (comptime builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    try livePlay();
}

/// The live test's body, compiled only on Linux.
fn livePlay() !void {
    if (testing.environ.getPosix("ZUI_AUDIO_PLAY") == null) return error.SkipZigTest;
    const env: Client.Env = .{
        .pulse_server = testing.environ.getPosix("PULSE_SERVER"),
        .xdg_runtime_dir = testing.environ.getPosix("XDG_RUNTIME_DIR"),
        .pulse_cookie = testing.environ.getPosix("PULSE_COOKIE"),
        .xdg_config_home = testing.environ.getPosix("XDG_CONFIG_HOME"),
        .home = testing.environ.getPosix("HOME"),
    };
    var a: Audio = .init(testing.allocator, .{ .name = "zui test", .app_id = "org.forinda.ZuiTest", .env = env });
    a.start();
    defer a.deinit();
    var deadline = Client.now() + 3000;
    while (a.status() == .starting and Client.now() < deadline) std.Thread.yield() catch {};
    try testing.expectEqual(Audio.Status.ready, a.status());
    // 440 Hz at a fifth of full scale, 0.4 s.
    var s: [rate * 2 / 5]f32 = undefined;
    for (&s, 0..) |*x, i| x.* = 0.2 * @sin(@as(f32, @floatFromInt(i)) * 2 * std.math.pi * 440 / rate);
    const p: Pcm = .{ .rate = rate, .channels = 1, .samples = &s };
    const v = try a.play(try a.load(p), .{});
    deadline = Client.now() + 3000;
    while (a.playing(v) and Client.now() < deadline) std.Thread.yield() catch {};
    try testing.expect(!a.playing(v));
}

test "#815 review: a loaded sound is the Audio's own: the caller's samples freed at once; unload stops its voices and frees" {
    var a: Audio = .init(testing.allocator, .{ .backend = .manual });
    a.start();
    defer a.deinit();
    const mine = try testing.allocator.alloc(f32, 4);
    @memset(mine, 0.5);
    const s = try a.load(.{ .rate = rate, .channels = 1, .samples = mine });
    @memset(mine, 9); // what a reload in place would do
    testing.allocator.free(mine);
    const v = try a.play(s, .{ .loop = true });
    var out: [4]f32 = undefined;
    a.render(&out);
    try testing.expectEqualSlices(f32, &.{ 0.5, 0.5, 0.5, 0.5 }, &out);
    a.unload(s);
    try testing.expect(!a.playing(v));
    a.render(&out);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &out);
    try testing.expectError(error.UnknownSound, a.play(s, .{}));
    // A sound left loaded is freed by deinit (testing.allocator checks).
    var left = [_]f32{0.25};
    _ = try a.load(.{ .rate = rate, .channels = 1, .samples = &left });
}

/// Test-only: the sound server's side of a socket pair the audio thread connects over.
const FakeServer = struct {
    const linux = std.os.linux;
    fd: linux.fd_t,
    client: linux.fd_t,
    got: [64 * 1024]u8 = undefined,
    len: usize = 0,
    /// What the client sent, in order: 'u' uncork, 'c' cork, 'd' drain, 'f' flush, 'a' audio (`audio` bytes in all).
    seen: [256]u8 = undefined,
    seen_len: usize = 0,
    audio: usize = 0,
    drain_tag: ?u32 = null,

    fn start(f: *FakeServer) !void {
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sp));
        _ = linux.fcntl(sp[0], linux.F.SETFL, linux.fcntl(sp[0], linux.F.GETFL, 0) | 0o4000);
        f.* = .{ .fd = sp[1], .client = sp[0] };
        // auth, name, the stream (channel 4, f32 stereo).
        inline for (.{ .{ 0, 35 }, .{ 1, 7 } }) |r| {
            var w = f.packet(.reply, r[0]);
            try w.putU32(r[1]);
            f.send(&w);
        }
        var w = f.packet(.reply, 2);
        for ([_]u32{ 4, 9, 0, 1 << 20, 38400, 38400, 3840 }) |x| try w.putU32(x);
        try w.putSpec(.{ .format = .f32le, .rate = rate, .channels = channels });
        try w.putMap(2);
        try w.putU32(1);
        try w.putString("sink");
        try w.putBool(false);
        try w.putRaw("U\x00\x00\x00\x00\x00\x00\x00\x00" ++ "fB\x01PN");
        f.send(&w);
    }

    var out: [512]u8 = undefined;
    fn packet(_: *FakeServer, command: wire.Command, t: u32) wire.Writer {
        var w: wire.Writer = .{ .buf = &out };
        wire.begin(&w, command, t) catch unreachable;
        return w;
    }
    fn send(f: *FakeServer, w: *wire.Writer) void {
        const h: wire.Header = .{ .length = @intCast(w.len), .channel = wire.packet_channel };
        _ = linux.sendto(f.fd, &h.encode(), wire.header_len, 0, null, 0);
        _ = linux.sendto(f.fd, w.slice().ptr, w.len, 0, null, 0);
    }
    /// Room for `bytes` more of the stream.
    fn request(f: *FakeServer, bytes: u32) !void {
        var w = f.packet(.request, wire.no_tag);
        try w.putU32(4);
        try w.putU32(bytes);
        f.send(&w);
    }
    /// The drain asked answered.
    fn drained(f: *FakeServer) void {
        var w = f.packet(.reply, f.drain_tag.?);
        f.send(&w);
    }
    /// Reads what the client sends until `done` holds or `ms` pass.
    fn hear(f: *FakeServer, ms: i64, done: *const fn (*FakeServer) bool) void {
        const end = Client.now() + ms;
        while (!done(f) and Client.now() < end) {
            var pf = [_]linux.pollfd{.{ .fd = f.fd, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&pf, 1, 20) == 0) continue;
            const n = linux.read(f.fd, f.got[f.len..].ptr, f.got.len - f.len);
            if (n == 0 or linux.errno(n) != .SUCCESS) return;
            f.len += n;
            var off: usize = 0;
            while (f.len - off >= wire.header_len) {
                const fl = std.mem.readInt(u32, f.got[off..][0..4], .big);
                const ch = std.mem.readInt(u32, f.got[off + 4 ..][0..4], .big);
                if (f.len - off < wire.header_len + fl) break;
                const body = f.got[off + wire.header_len ..][0..fl];
                if (ch != wire.packet_channel) {
                    f.audio += fl;
                    f.note('a');
                } else if (body.len >= 10) {
                    const cmd = std.mem.readInt(u32, body[1..5], .big);
                    const t = std.mem.readInt(u32, body[6..10], .big);
                    switch (cmd) {
                        @backingInt(wire.Command.cork_playback_stream) => f.note(if (body[body.len - 1] == '1') 'c' else 'u'),
                        @backingInt(wire.Command.drain_playback_stream) => {
                            f.drain_tag = t;
                            f.note('d');
                        },
                        @backingInt(wire.Command.flush_playback_stream) => f.note('f'),
                        else => {},
                    }
                }
                off += wire.header_len + fl;
            }
            std.mem.copyForwards(u8, f.got[0 .. f.len - off], f.got[off..f.len]);
            f.len -= off;
        }
    }
    fn note(f: *FakeServer, c: u8) void {
        // Audio packets one after another noted once.
        if (c == 'a' and f.seen_len > 0 and f.seen[f.seen_len - 1] == 'a') return;
        if (f.seen_len < f.seen.len) {
            f.seen[f.seen_len] = c;
            f.seen_len += 1;
        }
    }
    fn saw(f: *const FakeServer) []const u8 {
        return f.seen[0..f.seen_len];
    }
};

test "#1074 review: credit below a 20 ms block still gets whole frames, so a short latency doesn't stall" {
    if (builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    var srv: FakeServer = undefined;
    try srv.start();
    defer _ = std.os.linux.close(srv.fd);
    try srv.request(3840); // 10 ms
    var a: Audio = .init(testing.allocator, .{ .test_fd = srv.client, .latency_ms = 10 });
    a.start();
    defer a.deinit();
    var s: [960]f32 = @splat(0.25);
    _ = try a.play(try a.load(testPcm(rate, 1, &s)), .{ .loop = true });
    srv.hear(2000, struct {
        fn done(f: *FakeServer) bool {
            return f.audio >= 3840;
        }
    }.done);
    try testing.expectEqual(@as(usize, 3840), srv.audio);
}

test "#1074 review: a sound ending by itself is drained before the stream corks; a stop flushes, then corks" {
    if (builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    var srv: FakeServer = undefined;
    try srv.start();
    defer _ = std.os.linux.close(srv.fd);
    try srv.request(rate * 8); // a second
    var a: Audio = .init(testing.allocator, .{ .test_fd = srv.client });
    a.start();
    defer a.deinit();
    var s: [480]f32 = @splat(0.25); // 10 ms
    const short = try a.load(testPcm(rate, 1, &s));
    _ = try a.play(short, .{});
    srv.hear(2000, struct {
        fn done(f: *FakeServer) bool {
            return f.drain_tag != null;
        }
    }.done);
    try testing.expectEqualStrings("uad", srv.saw());
    // Not corked before the server says it played out.
    srv.hear(150, struct {
        fn done(_: *FakeServer) bool {
            return false;
        }
    }.done);
    try testing.expectEqualStrings("uad", srv.saw());
    srv.drained();
    srv.hear(2000, struct {
        fn done(f: *FakeServer) bool {
            return std.mem.endsWith(u8, f.saw(), "c");
        }
    }.done);
    try testing.expectEqualStrings("uadc", srv.saw());
    a.hold();
    var flushes = a.flushes;
    a.release();
    try testing.expectEqual(@as(u32, 0), flushes);
    // A loop stopped: what the server holds dropped, then corked; no drain.
    try srv.request(rate * 8);
    const v = try a.play(short, .{ .loop = true });
    srv.hear(2000, struct {
        fn done(f: *FakeServer) bool {
            return std.mem.endsWith(u8, f.saw(), "ua");
        }
    }.done);
    a.stop(v);
    srv.hear(2000, struct {
        fn done(f: *FakeServer) bool {
            return std.mem.endsWith(u8, f.saw(), "c");
        }
    }.done);
    try testing.expectEqualStrings("uadcuafc", srv.saw());
    // Counted as it was decided, before the flush went: a paused stream knows its queue went.
    a.hold();
    flushes = a.flushes;
    a.release();
    try testing.expectEqual(@as(u32, 1), flushes);
}

test "#1074 review: the app is told each time the status changes (its frames can say why the controls are off)" {
    if (builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    const Count = struct {
        n: std.atomic.Value(u32) = .init(0),
        fn heard(ctx: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            _ = c.n.fetchAdd(1, .monotonic);
        }
    };
    var count: Count = .{};
    var a: Audio = .init(testing.allocator, .{
        .env = .{ .xdg_runtime_dir = "/nonexistent-zui-test" },
        .retry_ms = 20,
        .on_status = .{ .ctx = &count, .call = Count.heard },
    });
    a.start();
    const deadline = Client.now() + 2000;
    while (a.status() != .unavailable and Client.now() < deadline) std.Thread.yield() catch {};
    // A few retries more: still unavailable, not told again.
    a.sleep(100);
    a.deinit();
    try testing.expectEqual(@as(u32, 1), count.n.load(.monotonic));
}
