// SPDX-License-Identifier: MIT

//! Values that move over time: a number a widget asks for every frame
//! (`Frame.animate`) glides to the target it gives instead of jumping.
//!
//!     // The knob slides when the switch flips.
//!     const t = try f.animate(knob_id, if (on) 1 else 0, .eased(150, .ease_out));
//!     knob.x = off_x + (on_x - off_x) * t;
//!
//! Each animation keeps, in the widget store, where it started (value,
//! velocity, time) and where it's going. Nothing is stepped: the value
//! at any time is worked out from the start, so a slow frame doesn't
//! slow the motion, and a frame built twice at one time gets one value.
//! A new target starts from where the value is now (a spring keeps its
//! speed too). The first frame an id is asked for gives the target:
//! nothing slides in from zero.
//!
//! Curves:
//! - a tween: a duration and an easing, a cubic Bézier as CSS's
//!   `cubic-bezier()` (`ease`, `ease-in`...), x solved for t by Newton's
//!   method with bisection when it stalls, as WebKit's `UnitBezier` does;
//! - a critically damped spring: `x(t) = target + (c1 + c2·t)·e^(−ωt)`,
//!   the fastest return with no overshoot, worked out exactly at any t.
//!
//! Specs: https://www.w3.org/TR/css-easing-1/#cubic-bezier-easing-functions,
//! https://en.wikipedia.org/wiki/Damping#Critical_damping_(%CE%B6_=_1)

// ponytail: floats only (a color or rect animates a 0..1 mix of its
// own); a tween retargeted to a spring starts it at rest (tweens keep no
// velocity); settled means within 0.1% of the distance, not a pixel.
// Add `animateColor` and tween velocity when a widget needs them.

const std = @import("std");

/// An easing curve from (0, 0) to (1, 1) through two control points, as
/// CSS's `cubic-bezier(x1, y1, x2, y2)`. `x1` and `x2` must be in 0..1
/// (clamped); `y1` and `y2` may go past it (overshoot).
pub const Bezier = struct {
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,

    /// CSS `linear`.
    pub const linear: Bezier = .{ .x1 = 0, .y1 = 0, .x2 = 1, .y2 = 1 };
    /// CSS `ease`: quick start, long gentle end.
    pub const ease: Bezier = .{ .x1 = 0.25, .y1 = 0.1, .x2 = 0.25, .y2 = 1 };
    /// CSS `ease-in`: slow start.
    pub const ease_in: Bezier = .{ .x1 = 0.42, .y1 = 0, .x2 = 1, .y2 = 1 };
    /// CSS `ease-out`: slow end.
    pub const ease_out: Bezier = .{ .x1 = 0, .y1 = 0, .x2 = 0.58, .y2 = 1 };
    /// CSS `ease-in-out`: slow start and end.
    pub const ease_in_out: Bezier = .{ .x1 = 0.42, .y1 = 0, .x2 = 0.58, .y2 = 1 };
    /// Ease-out-quad (Penner's, as a Bézier): GNOME's Adwaita stylesheet's
    /// `$ease-out-quad`, the curve of its widgets' transitions.
    /// `cubic-bezier(0.25, 0.46, 0.45, 0.94)`.
    /// https://gitlab.gnome.org/GNOME/libadwaita/-/blob/main/src/stylesheet/_common.scss
    pub const ease_out_quad: Bezier = .{ .x1 = 0.25, .y1 = 0.46, .x2 = 0.45, .y2 = 0.94 };
    /// Ease-out-cubic, 1 − (1 − x)³ (easings.net's Bézier): libadwaita's
    /// `ADW_EASE_OUT_CUBIC`, its toasts' curve.
    pub const ease_out_cubic: Bezier = .{ .x1 = 0.33, .y1 = 1, .x2 = 0.68, .y2 = 1 };

    /// The curve's y at `x` (progress in time, clamped to 0..1).
    pub fn at(b: Bezier, x: f32) f32 {
        if (!(x > 0)) return 0; // NaN too
        if (x >= 1) return 1;
        const x1 = std.math.clamp(b.x1, 0, 1);
        const x2 = std.math.clamp(b.x2, 0, 1);
        return @floatCast(cubic(b.y1, b.y2, solve(x1, x2, x)));
    }

    // The t where the curve's x is `x`: Newton's method from t = x, then
    // bisection (x(t) only grows on 0..1) where the slope is too flat.
    fn solve(x1: f64, x2: f64, x: f64) f64 {
        var t = x;
        for (0..8) |_| {
            const err = cubic(x1, x2, t) - x;
            if (@abs(err) < 1e-7) return t;
            const slope = slopeOf(x1, x2, t);
            if (@abs(slope) < 1e-6) break;
            t -= err / slope;
        }
        var lo: f64 = 0;
        var hi: f64 = 1;
        t = x;
        for (0..64) |_| {
            const v = cubic(x1, x2, t);
            if (@abs(v - x) < 1e-7) break;
            if (v < x) lo = t else hi = t;
            t = (lo + hi) / 2;
        }
        return t;
    }

    // One coordinate of the curve with ends 0 and 1 and controls p1, p2:
    // 3(1−t)²t·p1 + 3(1−t)t²·p2 + t³, in Horner form.
    fn cubic(p1: f64, p2: f64, t: f64) f64 {
        const c = 3 * p1;
        const b = 3 * (p2 - p1) - c;
        const a = 1 - c - b;
        return ((a * t + b) * t + c) * t;
    }

    fn slopeOf(p1: f64, p2: f64, t: f64) f64 {
        const c = 3 * p1;
        const b = 3 * (p2 - p1) - c;
        const a = 1 - c - b;
        return (3 * a * t + 2 * b) * t + c;
    }
};

/// How a value moves to its target.
pub const Curve = union(enum) {
    /// From where it is to the target in `ms`, along `ease`.
    tween: struct { ms: u32, ease: Bezier },
    /// A critically damped spring of natural frequency `omega` (radians
    /// a second): it settles after about 9.2 / `omega` seconds.
    damped: struct { omega: f32 },
    /// #1155: an underdamped spring (`zeta` under 1: it overshoots and
    /// rings down), `omega` as `damped`'s.
    underdamped: struct { omega: f32, zeta: f32 },

    /// Even speed over `ms` milliseconds.
    pub fn linear(ms: u32) Curve {
        return .{ .tween = .{ .ms = ms, .ease = .linear } };
    }

    /// Over `ms` milliseconds along `ease` (`.ease`, `.ease_out`, or a
    /// `Bezier` of the app's own).
    pub fn eased(ms: u32, ease: Bezier) Curve {
        return .{ .tween = .{ .ms = ms, .ease = ease } };
    }

    /// A critically damped spring that settles (within 0.1% of the
    /// distance, from rest) in `ms` milliseconds.
    pub fn spring(ms: u32) Curve {
        // (1 + u)·e^(−u) = 0.001 at u ≈ 9.2334 (`settle_u`).
        return .{ .damped = .{ .omega = if (ms == 0) 0 else settle_u * 1000 / @as(f32, @floatFromInt(ms)) } };
    }

    /// #1155: a spring with a bounce, as SwiftUI's `spring(duration:
    /// bounce:)`: a period of `ms` (ω = 2π / it), damping 1 − `bounce`
    /// (held to 0..0.9; 0 is critically damped, a `damped` spring of that
    /// ω).
    pub fn bouncy(ms: u32, bounce: f32) Curve {
        const w: f32 = if (ms == 0) 0 else 2 * std.math.pi * 1000 / @as(f32, @floatFromInt(ms));
        const b = if (std.math.isFinite(bounce)) std.math.clamp(bounce, 0, 0.9) else 0;
        if (b == 0) return .{ .damped = .{ .omega = w } };
        return .{ .underdamped = .{ .omega = w, .zeta = 1 - b } };
    }

    /// A critically damped spring of `stiffness` (per second squared, a
    /// unit mass): ω = √stiffness. 170 is about 54 ms to half way.
    pub fn springStiffness(stiffness: f32) Curve {
        return .{ .damped = .{ .omega = @sqrt(@max(0, stiffness)) } };
    }
};

/// The kit's widgets' transitions (hover colors, a check, a tab's
/// underline, popups fading in): GNOME's, libadwaita's stylesheet's
/// `$button_transition: background 200ms $ease-out-quad`, which its
/// buttons, checks and switches take.
pub const transition: Curve = .eased(200, .ease_out_quad);

/// An animation's state, kept per id across frames (`Frame.animate`).
pub const State = struct {
    /// False until the first frame: that one snaps to its target.
    started: bool = false,
    /// Still on its way: frames are asked for.
    moving: bool = false,
    /// Where the move began.
    from: f32 = 0,
    /// Its speed then, in units a second (springs only).
    velocity: f32 = 0,
    /// When it began (`Frame.time_ms`).
    start_ms: i64 = 0,
    /// Where it's going.
    target: f32 = 0,
    /// The curve the move is on: a move keeps it until a new target.
    curve: Curve = .linear(0),
};

/// A value at a time: where it is, how fast it's moving (units a
/// second; springs only, else 0), and whether it's still moving.
pub const Sample = struct { value: f32, velocity: f32 = 0, moving: bool = false };

/// Moves `s` toward `target` along `curve` and gives its value at
/// `now_ms`. A new target starts from the value at `now_ms` (on the
/// curve it was moving along) and takes `curve`; a move under way keeps
/// the curve it began with. Once there, `moving` is false and the value
/// is `target` exactly.
pub fn update(s: *State, target: f32, curve: Curve, now_ms: i64) Sample {
    if (!s.started or !std.math.isFinite(target)) {
        s.* = .{ .started = true, .from = target, .target = target };
        return .{ .value = target };
    }
    if (target != s.target) {
        const now = sample(s.*, s.curve, now_ms);
        s.* = .{
            .started = true,
            .moving = true,
            .from = now.value,
            .velocity = if (curve != .tween) now.velocity else 0,
            .start_ms = now_ms,
            .target = target,
            .curve = curve,
        };
    }
    const out = sample(s.*, s.curve, now_ms);
    if (!out.moving) s.* = .{ .started = true, .from = target, .target = target };
    return out;
}

// (1 + u)·e^(−u) = 0.001 at u = 9.2334: a critically damped spring from rest is
// within 0.1% of its distance after u / ω seconds (a hair later here,
// so f32 rounding of ω doesn't leave it short).
const settle_u = 9.234;

// Where `s` is at `now_ms` (never before its start).
fn sample(s: State, curve: Curve, now_ms: i64) Sample {
    if (!s.moving) return .{ .value = s.target };
    const done: Sample = .{ .value = s.target };
    // Seconds; an i64 of ms fits an f64 with room (no infinity below).
    const t = @as(f64, @floatFromInt(@max(0, now_ms -| s.start_ms))) / 1000;
    const from: f64 = s.from;
    const target: f64 = s.target;
    switch (curve) {
        .tween => |tw| {
            const total = @as(f64, @floatFromInt(tw.ms)) / 1000;
            if (t >= total) return done;
            const y = tw.ease.at(@floatCast(t / total));
            return .{ .value = @floatCast(from + (target - from) * y), .moving = true };
        },
        .damped => |d| {
            const w: f64 = d.omega;
            if (!(w > 0) or !std.math.isFinite(w)) return done;
            // x(t) = target + (c1 + c2·t)·e^(−ωt), v(t) its derivative.
            const c1 = from - target;
            const c2 = @as(f64, s.velocity) + w * c1;
            const decay = @exp(-w * t); // 0 for huge ω·t, never NaN
            const x = (c1 + c2 * t) * decay;
            const v = (c2 - w * (c1 + c2 * t)) * decay;
            // Settled within 0.1% of how far it had to go (its distance,
            // plus how far its speed alone would carry it).
            const eps = 1e-3 * (@abs(c1) + @abs(s.velocity) / w);
            if (@abs(x) <= eps and @abs(v) / w <= eps) return done;
            if (!std.math.isFinite(x) or !std.math.isFinite(v)) return done;
            return .{ .value = @floatCast(target + x), .velocity = @floatCast(v), .moving = true };
        },
        .underdamped => |b| {
            const w: f64 = b.omega;
            const z: f64 = b.zeta;
            if (!(w > 0) or !std.math.isFinite(w) or !(z > 0) or !(z < 1)) return done;
            // x(t) = e^(−ζωt)·(c1·cos(ω_d t) + c2·sin(ω_d t)).
            const wd = w * @sqrt(1 - z * z);
            const c1 = from - target;
            const c2 = (@as(f64, s.velocity) + z * w * c1) / wd;
            const decay = @exp(-z * w * t);
            const cs = @cos(wd * t);
            const sn = @sin(wd * t);
            const x = decay * (c1 * cs + c2 * sn);
            const v = decay * ((-z * w * c1 + wd * c2) * cs + (-z * w * c2 - wd * c1) * sn);
            // Settled once its envelope is within 0.1% of the distance.
            const eps = 1e-3 * (@abs(c1) + @abs(s.velocity) / w);
            if (decay * @sqrt(c1 * c1 + c2 * c2) <= eps) return done;
            if (!std.math.isFinite(x) or !std.math.isFinite(v)) return done;
            return .{ .value = @floatCast(target + x), .velocity = @floatCast(v), .moving = true };
        },
    }
}

/// #1155: motion tokens, as the design systems agree (Material 3's,
/// Fluent's, Apple's): controls move in 100 to 300 ms; what comes in
/// decelerates, what leaves accelerates, what moves within stays even.
pub const motion = struct {
    /// A control's own change: a check, a press, a hover.
    pub const fast: u32 = 100;
    /// Most moves: a tab's underline, a row sliding.
    pub const normal: u32 = 200;
    /// Something larger coming or going: a panel, a dialog.
    pub const slow: u32 = 300;
    /// Coming in: fast then settling (Material's standard decelerate).
    pub const decelerate: Bezier = .{ .x1 = 0, .y1 = 0, .x2 = 0, .y2 = 1 };
    /// Going: slow then away (standard accelerate).
    pub const accelerate: Bezier = .{ .x1 = 0.3, .y1 = 0, .x2 = 1, .y2 = 1 };
    /// Moving within the window (standard).
    pub const standard: Bezier = .{ .x1 = 0.2, .y1 = 0, .x2 = 0, .y2 = 1 };
    /// Curves from them.
    pub const enter: Curve = .eased(normal, decelerate);
    pub const exit: Curve = .eased(fast + 50, accelerate);
    pub const move: Curve = .eased(normal, standard);
};

/// #1155: one stop of a keyframe track: its place through a cycle (0..1),
/// its value, and the easing into it from the stop before.
pub const Keyframe = struct { at: f32, value: f32, ease: Bezier = .linear };

/// #1155: a value played through stops over `ms` (CSS `@keyframes`):
/// `iterations` times (0: forever), the way back on every other one when
/// `alternate`, after `delay_ms`. Stops in order of `at`; none: 0.
pub const Keyframes = struct {
    stops: []const Keyframe,
    ms: u32,
    iterations: u32 = 1,
    alternate: bool = false,
    delay_ms: u32 = 0,

    /// At most this many stops are read (`ponytail:` a track is short).
    pub const max_stops = 16;

    /// The value where it rests: where it ends once played (an
    /// alternate one's even count of cycles back at the first stop), the
    /// first's when it repeats forever (and before it starts).
    pub fn rest(k: Keyframes) f32 {
        const n = @min(k.stops.len, max_stops);
        if (n == 0) return 0;
        const back = k.iterations == 0 or (k.alternate and @mod(k.iterations, 2) == 0);
        return if (back) k.stops[0].value else k.stops[n - 1].value;
    }

    /// Its value `elapsed_ms` after it began, and whether it's still
    /// playing.
    pub fn at(k: Keyframes, elapsed_ms: i64) Sample {
        const n = @min(k.stops.len, max_stops);
        if (n == 0) return .{ .value = 0 };
        const t_ms = elapsed_ms - @as(i64, k.delay_ms);
        if (t_ms < 0) return .{ .value = k.stops[0].value, .moving = true };
        if (k.ms == 0) return .{ .value = k.rest() };
        const cycle: i64 = k.ms;
        const i = @divFloor(t_ms, cycle);
        if (k.iterations != 0 and i >= k.iterations) {
            // Ended: an alternate one's last cycle backwards ends at 0.
            const back = k.alternate and @mod(k.iterations, 2) == 0;
            return .{ .value = if (back) k.stops[0].value else k.stops[n - 1].value };
        }
        var p: f32 = @as(f32, @floatFromInt(@mod(t_ms, cycle))) / @as(f32, @floatFromInt(cycle));
        if (k.alternate and @mod(i, 2) == 1) p = 1 - p;
        return .{ .value = valueAt(k.stops[0..n], p), .moving = true };
    }
};

fn valueAt(stops: []const Keyframe, p: f32) f32 {
    if (!(p > stops[0].at)) return stops[0].value;
    for (stops[1..], 1..) |b, j| {
        const a = stops[j - 1];
        if (p <= b.at) {
            const span = b.at - a.at;
            if (!(span > 0)) return b.value;
            return a.value + (b.value - a.value) * b.ease.at((p - a.at) / span);
        }
    }
    return stops[stops.len - 1].value;
}

/// #1155: keyframe presets.
pub const presets = struct {
    /// Opacity in from 0 (with `fade_up_y`: rising 8 px).
    pub const fade_up: Keyframes = .{ .stops = &.{ .{ .at = 0, .value = 0 }, .{ .at = 1, .value = 1, .ease = motion.decelerate } }, .ms = motion.slow };
    pub const fade_up_y: Keyframes = .{ .stops = &.{ .{ .at = 0, .value = 8 }, .{ .at = 1, .value = 0, .ease = motion.decelerate } }, .ms = motion.slow };
    /// Opacity breathing between 1 and 0.5, forever.
    pub const pulse: Keyframes = .{ .stops = &.{ .{ .at = 0, .value = 1 }, .{ .at = 0.5, .value = 0.5, .ease = Bezier.ease_in_out }, .{ .at = 1, .value = 1, .ease = Bezier.ease_in_out } }, .ms = 2000, .iterations = 0 };
    /// A y offset drifting 4 px up and back, forever.
    pub const float: Keyframes = .{ .stops = &.{ .{ .at = 0, .value = 0 }, .{ .at = 1, .value = -4, .ease = Bezier.ease_in_out } }, .ms = 1500, .iterations = 0, .alternate = true };
};

/// #1155: a keyframe play's state: when it began, its run (a new run
/// starts it over).
pub const Play = struct { started: bool = false, start_ms: i64 = 0, run: u32 = 0 };

/// #1155: whether a loading state shows: not before it has lasted
/// `delay_ms` (a quick load never flashes a spinner), then at least
/// `min_ms` once shown (it never blinks off at once).
pub const Busy = struct {
    since: ?i64 = null,
    shown_at: ?i64 = null,

    pub const Options = struct { delay_ms: u32 = 200, min_ms: u32 = 500 };

    /// Whether it shows at `now_ms`, and when that next changes (null:
    /// not while it stays as it is).
    pub fn update(b: *Busy, busy: bool, now_ms: i64, o: Options) struct { shown: bool, next_ms: ?i64 } {
        if (busy) {
            const since = b.since orelse blk: {
                b.since = now_ms;
                break :blk now_ms;
            };
            if (b.shown_at == null and now_ms - since >= o.delay_ms) b.shown_at = now_ms;
            if (b.shown_at != null) return .{ .shown = true, .next_ms = null };
            return .{ .shown = false, .next_ms = since + o.delay_ms };
        }
        b.since = null;
        const shown = b.shown_at orelse return .{ .shown = false, .next_ms = null };
        if (now_ms - shown < o.min_ms) return .{ .shown = true, .next_ms = shown + o.min_ms };
        b.shown_at = null;
        return .{ .shown = false, .next_ms = null };
    }
};

const testing = std.testing;

test "#1155: a bouncy spring overshoots and settles, retargeted mid-way keeps its speed" {
    var s: State = .{};
    const c: Curve = .bouncy(400, 0.4);
    _ = run(&s, 0, c, 0);
    var most: f32 = 0;
    var t: i64 = 0;
    while (t < 3000) : (t += 10) most = @max(most, run(&s, 100, c, t));
    try testing.expect(most > 101);
    try testing.expect(!s.moving);
    try testing.expectEqual(@as(f32, 100), run(&s, 100, c, 3000));
    // Interrupted: starts from where it is, at its speed.
    _ = run(&s, 0, c, 4000);
    const mid = update(&s, 0, c, 4050);
    _ = update(&s, 50, c, 4050);
    try testing.expect(s.velocity == mid.velocity);
    // No bounce is the critically damped spring; hostile values settle.
    try testing.expect(Curve.bouncy(300, 0) == .damped);
    try testing.expect(Curve.bouncy(300, std.math.nan(f32)) == .damped);
    var h: State = .{};
    _ = run(&h, 0, .{ .underdamped = .{ .omega = std.math.inf(f32), .zeta = 0.5 } }, 0);
    try testing.expectEqual(@as(f32, 5), run(&h, 5, .{ .underdamped = .{ .omega = std.math.inf(f32), .zeta = 0.5 } }, 1));
}

test "#1155: keyframes through their stops, repeated, alternate, delayed; deterministic" {
    const k: Keyframes = .{ .stops = &.{ .{ .at = 0, .value = 0 }, .{ .at = 0.5, .value = 10 }, .{ .at = 1, .value = 0 } }, .ms = 100, .iterations = 2, .delay_ms = 50 };
    try testing.expectEqual(@as(f32, 0), k.at(0).value);
    try testing.expect(k.at(0).moving);
    try testing.expectApproxEqAbs(@as(f32, 5), k.at(75).value, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 10), k.at(100).value, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 10), k.at(200).value, 1e-4);
    try testing.expect(!k.at(250).moving);
    try testing.expectEqual(k.at(137).value, k.at(137).value);
    const alt: Keyframes = .{ .stops = &.{ .{ .at = 0, .value = 0 }, .{ .at = 1, .value = 10 } }, .ms = 100, .iterations = 2, .alternate = true };
    try testing.expectApproxEqAbs(@as(f32, 7.5), alt.at(125).value, 1e-4);
    try testing.expectEqual(@as(f32, 0), alt.at(300).value);
    try testing.expectEqual(@as(f32, 1), presets.pulse.rest());
    // An alternate track of two cycles rests where `at` ends: back at 0.
    const there_and_back: Keyframes = .{ .stops = &.{ .{ .at = 0, .value = 0 }, .{ .at = 1, .value = 10 } }, .ms = 100, .iterations = 2, .alternate = true };
    try testing.expectEqual(there_and_back.at(1000).value, there_and_back.rest());
    try testing.expect(presets.pulse.at(1_000_000).moving);
    const none: Keyframes = .{ .stops = &.{}, .ms = 100 };
    try testing.expectEqual(@as(f32, 0), none.at(10).value);
}

test "#1155: a spinner shows only past its delay, then at least its minimum" {
    var b: Busy = .{};
    const o: Busy.Options = .{ .delay_ms = 200, .min_ms = 500 };
    var r = b.update(true, 0, o);
    try testing.expect(!r.shown);
    try testing.expectEqual(@as(?i64, 200), r.next_ms);
    // A quick load: never shown.
    r = b.update(false, 150, o);
    try testing.expect(!r.shown);
    _ = b.update(true, 1000, o);
    r = b.update(true, 1200, o);
    try testing.expect(r.shown);
    r = b.update(false, 1300, o);
    try testing.expect(r.shown);
    try testing.expectEqual(@as(?i64, 1700), r.next_ms);
    try testing.expect(!b.update(false, 1700, o).shown);
}

fn run(s: *State, target: f32, curve: Curve, at: i64) f32 {
    return update(s, target, curve, at).value;
}

test "the first frame gives the target: nothing slides in from zero" {
    var s: State = .{};
    const out = update(&s, 40, .linear(100), 1000);
    try testing.expectEqual(40, out.value);
    try testing.expect(!out.moving);
}

test "linear: even steps, then the target exactly and still" {
    var s: State = .{};
    _ = run(&s, 0, .linear(200), 0);
    try testing.expectEqual(0, run(&s, 100, .linear(200), 1000));
    try testing.expect(s.moving);
    try testing.expectApproxEqAbs(25, run(&s, 100, .linear(200), 1050), 1e-4);
    try testing.expectApproxEqAbs(50, run(&s, 100, .linear(200), 1100), 1e-4);
    const end = update(&s, 100, .linear(200), 1200);
    try testing.expectEqual(100, end.value);
    try testing.expect(!end.moving);
    try testing.expectEqual(100, run(&s, 100, .linear(200), 5000));
}

test "ease: CSS's curve at known times" {
    var s: State = .{};
    _ = run(&s, 0, .eased(1000, .ease), 0);
    _ = run(&s, 1, .eased(1000, .ease), 0);
    // cubic-bezier(.25, .1, .25, 1) at x = .5 is about .8024.
    try testing.expectApproxEqAbs(0.8024, run(&s, 1, .eased(1000, .ease), 500), 1e-3);
    try testing.expectApproxEqAbs(1, run(&s, 1, .eased(1000, .ease), 1000), 1e-6);
}

test "the Bézier solver against CSS values" {
    // The curves solved by bisection to the last bit.
    const cases = [_]struct { b: Bezier, x: f32, y: f32 }{
        .{ .b = .linear, .x = 0.3, .y = 0.3 },
        .{ .b = .ease, .x = 0.25, .y = 0.4085 },
        .{ .b = .ease, .x = 0.5, .y = 0.8024 },
        .{ .b = .ease, .x = 0.75, .y = 0.9605 },
        .{ .b = .ease_in, .x = 0.5, .y = 0.3154 },
        .{ .b = .ease_out, .x = 0.5, .y = 0.6846 },
        .{ .b = .ease_in_out, .x = 0.5, .y = 0.5 },
        .{ .b = .ease_in_out, .x = 0.25, .y = 0.1292 },
        // Overshoot: y past 1.
        .{ .b = .{ .x1 = 0.34, .y1 = 1.56, .x2 = 0.64, .y2 = 1 }, .x = 0.5, .y = 1.0874 },
    };
    for (cases) |c| try testing.expectApproxEqAbs(c.y, c.b.at(c.x), 1e-3);
    // The ends are exact, and x outside 0..1 is clamped.
    try testing.expectEqual(0, Bezier.ease.at(0));
    try testing.expectEqual(1, Bezier.ease.at(1));
    try testing.expectEqual(0, Bezier.ease.at(-3));
    try testing.expectEqual(1, Bezier.ease.at(7));
    // Flat at the start (x1 = 0 and the derivative 0 there): Newton
    // stalls and bisection finishes.
    const flat: Bezier = .{ .x1 = 0, .y1 = 0, .x2 = 1, .y2 = 0 };
    try testing.expect(std.math.isFinite(flat.at(0.001)));
}

test "ease-out-quad: close to 1 − (1 − x)², as GNOME's stylesheet draws it; the kit's transition is 200 ms of it" {
    var x: f32 = 0.1;
    while (x < 1) : (x += 0.1) {
        const quad = 1 - (1 - x) * (1 - x);
        try testing.expectApproxEqAbs(quad, Bezier.ease_out_quad.at(x), 0.03);
    }
    x = 0.1;
    while (x < 1) : (x += 0.1) {
        const cube = 1 - (1 - x) * (1 - x) * (1 - x);
        try testing.expectApproxEqAbs(cube, Bezier.ease_out_cubic.at(x), 0.03);
    }
    try testing.expectEqual(200, transition.tween.ms);
    try testing.expectEqual(Bezier.ease_out_quad, transition.tween.ease);
}

test "spring: settles in its time, no overshoot, the same however the frames fall" {
    const curve: Curve = .spring(500);
    var s: State = .{};
    _ = run(&s, 0, curve, 0);
    _ = run(&s, 100, curve, 0);
    // Critically damped from rest: 100·(1 − (1 + ωt)·e^(−ωt)).
    const omega = 9.2334 / 0.5;
    const t = 0.1;
    const want = 100 * (1 - (1 + omega * t) * @exp(-omega * t));
    try testing.expectApproxEqAbs(want, run(&s, 100, curve, 100), 0.05);
    var prev: f32 = 0;
    var at: i64 = 0;
    while (at < 500) : (at += 7) {
        const v = run(&s, 100, curve, at);
        try testing.expect(v >= prev and v <= 100);
        prev = v;
    }
    const end = update(&s, 100, curve, 500);
    try testing.expectEqual(100, end.value);
    try testing.expect(!end.moving);
    // Stiffness: ω = √k.
    try testing.expectApproxEqAbs(13, Curve.springStiffness(169).damped.omega, 1e-5);
}

test "retargeting mid-flight starts from where the value is; a spring keeps its speed" {
    var s: State = .{};
    _ = run(&s, 0, .linear(100), 0);
    _ = run(&s, 100, .linear(100), 0);
    try testing.expectApproxEqAbs(50, run(&s, 100, .linear(100), 50), 1e-4);
    // Back to 0 from 50, over a whole 100 ms.
    try testing.expectApproxEqAbs(50, run(&s, 0, .linear(100), 50), 1e-4);
    try testing.expectApproxEqAbs(25, run(&s, 0, .linear(100), 100), 1e-4);
    try testing.expectEqual(0, run(&s, 0, .linear(100), 150));

    const curve: Curve = .spring(400);
    var sp: State = .{};
    _ = update(&sp, 0, curve, 0);
    _ = update(&sp, 100, curve, 0);
    const mid = update(&sp, 100, curve, 50);
    try testing.expect(mid.velocity > 0);
    // Turned around: the same place and speed, then it slows and comes back.
    const turned = update(&sp, 0, curve, 50);
    try testing.expectApproxEqAbs(mid.value, turned.value, 1e-4);
    try testing.expectApproxEqAbs(mid.velocity, turned.velocity, 1e-3);
    try testing.expect(update(&sp, 0, curve, 60).value > mid.value); // still going up
    try testing.expectEqual(0, update(&sp, 0, curve, 2000).value);
}

test "a new curve with a new target starts from where the old curve had it" {
    var s: State = .{};
    _ = run(&s, 0, .linear(100), 0);
    _ = run(&s, 100, .linear(100), 0);
    try testing.expectApproxEqAbs(50, run(&s, 100, .linear(100), 50), 1e-4);
    // A tween turned into a spring: from 50, at rest.
    const turned = update(&s, 0, .spring(400), 50);
    try testing.expectApproxEqAbs(50, turned.value, 1e-4);
    try testing.expectEqual(0, turned.velocity);
}

test "a spring over a huge time stays finite and settles" {
    var s: State = .{};
    _ = update(&s, 0, .spring(300), 0);
    _ = update(&s, 1e9, .spring(300), 0);
    const out = update(&s, 1e9, .spring(300), std.math.maxInt(i64));
    try testing.expectEqual(1e9, out.value);
    try testing.expect(!out.moving);
    // A stiff spring a moment later is finite too.
    var t: State = .{};
    _ = update(&t, 0, .springStiffness(1e12), 0);
    const near = update(&t, 1, .springStiffness(1e12), 0);
    try testing.expect(std.math.isFinite(near.value));
    try testing.expectEqual(1, update(&t, 1, .springStiffness(1e12), 1).value);
}

test "odd curves snap: zero time, a spring of no stiffness" {
    var s: State = .{};
    _ = update(&s, 0, .linear(0), 0);
    const out = update(&s, 5, .linear(0), 0);
    try testing.expectEqual(5, out.value);
    try testing.expect(!out.moving);
    _ = update(&s, 0, .springStiffness(0), 0);
    try testing.expectEqual(0, update(&s, 0, .springStiffness(0), 0).value);
    try testing.expect(!s.moving);
}
