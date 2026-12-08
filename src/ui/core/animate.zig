// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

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
            .velocity = if (curve == .damped) now.velocity else 0,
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
    }
}

const testing = std.testing;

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
