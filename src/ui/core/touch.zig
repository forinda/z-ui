// SPDX-License-Identifier: MIT

//! Touchscreens as a pointer: the first finger down taps and scrolls,
//! the way GTK and Qt emulate a pointer for touch. `Touches` turns that
//! finger's `touch` events into the events widgets already know:
//!
//! - **Tap.** A finger that lifts without moving past `drag_threshold`
//!   is a click where it went down: pointer motion there as it touches,
//!   then a left press and release as it lifts, then the pointer leaves
//!   (nothing stays hovered under a finger).
//! - **Drag.** Past the threshold it scrolls whatever is under where it
//!   went down: `scroll` events of the fingers' movement, reversed (the
//!   content follows the finger), source `finger`.
//! - **Fling.** Lifted while moving, the scrolling goes on and slows
//!   down (exponential decay, `time_constant`), a step a frame (`tick`),
//!   until a finger touches again or it is slower than `min_velocity`;
//!   then the pointer leaves. None under reduced motion.
//!
//! Other fingers down meanwhile are left out.
//!
//! Wayland's wl_touch: https://wayland.app/protocols/wayland#wl_touch.
// ponytail: no long press (a right click), no two-finger pinch or pan on
// a touchscreen, and a drag never selects text; add them when an app
// needs them. Touchpad pinches and swipes come as `gesture` events.

const std = @import("std");
const event = @import("../platform/event.zig");
const Event = event.Event;

/// How far, in logical pixels, a finger moves before a tap becomes a
/// drag (GTK's drag threshold).
pub const drag_threshold = 8;
/// How fast a fling slows: its speed falls to 1/e in this many ms
/// (the decay iOS and Android scroll views use).
pub const time_constant = 325;
/// A fling stops once slower than this, in logical pixels per ms.
pub const min_velocity = 0.02;
/// Only the finger's movement this recent counts toward a fling's speed.
pub const velocity_window_ms = 100;

/// The first finger's state, and a fling going on.
pub const Touches = struct {
    state: State = .idle,
    /// The finger followed.
    id: i32 = 0,
    start: Event.Point = .{ .x = 0, .y = 0 },
    last: Event.Point = .{ .x = 0, .y = 0 },
    down_time: u32 = 0,
    /// Recent positions with their times (ms), oldest first, for the
    /// fling's speed.
    samples: [8]Sample = undefined,
    sample_count: usize = 0,
    fling: ?Fling = null,
    /// The window's scale as the events taken so far said (`rescale`):
    /// a resize queued counts from the events after it, before the frame
    /// that applies it. 0: none said yet.
    scale: f32 = 0,

    const State = enum { idle, pressed, dragging };
    const Sample = struct { t: i64, x: f32, y: f32 };
    const Fling = struct {
        /// Pixels per ms at `t0`, the scroll's direction.
        vx: f32,
        vy: f32,
        t0: i64,
        /// Scrolled so far, pixels.
        done_x: f32 = 0,
        done_y: f32 = 0,
    };

    /// Takes a `touch` event: pushes onto `q` what it means for a
    /// pointer. `now` is the frame clock in ms; `scale` the window's
    /// pixels per logical pixel; `fling` whether a lift while moving may
    /// fling (off under reduced motion).
    pub fn feed(t: *Touches, e: Event.Touch, now: i64, scale: f32, fling: bool, q: *event.Queue) void {
        const s = if (t.scale > 0) t.scale else if (scale > 0) scale else 1;
        const at: Event.Point = .{ .x = e.x, .y = e.y };
        // A sample's time: the event's, when it has one, so the speed
        // doesn't depend on when the frame loop read it.
        const when: i64 = if (e.time != 0) e.time else now;
        switch (e.phase) {
            .down => {
                if (t.state != .idle) return; // another finger: left out
                t.fling = null; // a touch stops a fling
                t.* = .{ .state = .pressed, .id = e.id, .start = at, .last = at, .down_time = e.time, .scale = t.scale };
                t.sample(when, at);
                q.push(.{ .pointer_motion = at });
            },
            .motion => {
                if (t.state == .idle or e.id != t.id) return;
                if (t.state == .pressed and std.math.hypot(at.x - t.start.x, at.y - t.start.y) < drag_threshold * s) return;
                t.state = .dragging;
                const dx = at.x - t.last.x;
                const dy = at.y - t.last.y;
                t.last = at;
                t.sample(when, at);
                if (dx != 0 or dy != 0) q.push(.{ .scroll = .{ .x = -dx, .y = -dy, .source = .finger } });
            },
            .up => {
                if (t.state == .idle or e.id != t.id) return;
                if (t.state == .pressed) {
                    const p = t.start;
                    q.push(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .time = t.down_time } });
                    q.push(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .time = e.time } });
                } else {
                    t.sample(when, t.last);
                    const v = t.velocity();
                    if (fling and std.math.hypot(v[0], v[1]) >= min_velocity * s) {
                        // The pointer stays for the fling's scrolls to
                        // land where the drag's did; it leaves at the end.
                        t.fling = .{ .vx = -v[0], .vy = -v[1], .t0 = now };
                    }
                }
                if (t.fling == null) q.push(.pointer_leave);
                t.state = .idle;
            },
            .cancel => {
                if (t.state == .idle) return;
                t.state = .idle;
                q.push(.pointer_leave);
            },
        }
    }

    /// A fling's scroll since the last tick, pushed onto `q`; true while
    /// it goes on (another frame wanted).
    pub fn tick(t: *Touches, now: i64, scale: f32, q: *event.Queue) bool {
        const f = &(t.fling orelse return false);
        const s = if (t.scale > 0) t.scale else if (scale > 0) scale else 1;
        const dt: f32 = @floatFromInt(@max(now - f.t0, 0));
        const decay = @exp(-dt / time_constant);
        // The distance a speed decaying from v covers by dt: v·τ·(1 − e^(−dt/τ)).
        const x = f.vx * time_constant * (1 - decay);
        const y = f.vy * time_constant * (1 - decay);
        const sx = x - f.done_x;
        const sy = y - f.done_y;
        f.done_x = x;
        f.done_y = y;
        if (sx != 0 or sy != 0) q.push(.{ .scroll = .{ .x = sx, .y = sy, .source = .finger } });
        if (std.math.hypot(f.vx, f.vy) * decay < min_velocity * s) {
            t.fling = null;
            q.push(.pointer_leave);
            return false;
        }
        return true;
    }

    /// Whether a fling goes on.
    pub fn flinging(t: *const Touches) bool {
        return t.fling != null;
    }

    /// Whether a finger is held or a fling goes on.
    pub fn active(t: *const Touches) bool {
        return t.state != .idle or t.fling != null;
    }

    /// Forgets the finger and any fling (its window's input blocked).
    pub fn reset(t: *Touches) void {
        t.* = .{ .scale = t.scale };
    }

    /// The window's scale is now `s` (a `resize` taken): a finger held
    /// and a fling going on keep their places and speed in it.
    pub fn rescale(t: *Touches, s: f32) void {
        if (!(s > 0)) return;
        if (t.scale > 0 and s != t.scale) {
            const k = s / t.scale;
            for ([_]*Event.Point{ &t.start, &t.last }) |p| {
                p.x *= k;
                p.y *= k;
            }
            for (t.samples[0..t.sample_count]) |*m| {
                m.x *= k;
                m.y *= k;
            }
            if (t.fling) |*f| {
                f.vx *= k;
                f.vy *= k;
                f.done_x *= k;
                f.done_y *= k;
            }
        }
        t.scale = s;
    }

    /// `reset`, and the pointer the finger or fling made leaves (onto
    /// `q`), as a fling's end leaves it. Nothing when there was none.
    pub fn cancel(t: *Touches, q: *event.Queue) void {
        const had = t.active();
        t.reset();
        if (had) q.push(.pointer_leave);
    }

    fn sample(t: *Touches, when: i64, at: Event.Point) void {
        if (t.sample_count == t.samples.len) {
            std.mem.copyForwards(Sample, t.samples[0 .. t.samples.len - 1], t.samples[1..]);
            t.sample_count -= 1;
        }
        t.samples[t.sample_count] = .{ .t = when, .x = at.x, .y = at.y };
        t.sample_count += 1;
    }

    /// The finger's speed over its last `velocity_window_ms`, pixels per
    /// ms; 0 when it didn't move in that time.
    fn velocity(t: *const Touches) [2]f32 {
        if (t.sample_count < 2) return .{ 0, 0 };
        const last = t.samples[t.sample_count - 1];
        var first = t.samples[t.sample_count - 1];
        var k = t.sample_count - 1;
        while (k > 0) {
            k -= 1;
            if (last.t - t.samples[k].t > velocity_window_ms) break;
            first = t.samples[k];
        }
        const dt: f32 = @floatFromInt(last.t - first.t);
        if (dt <= 0) return .{ 0, 0 };
        return .{ (last.x - first.x) / dt, (last.y - first.y) / dt };
    }
};

const testing = std.testing;

fn drain(q: *event.Queue, out: []Event) []Event {
    var n: usize = 0;
    while (q.pop()) |e| : (n += 1) out[n] = e;
    return out[0..n];
}

test "a tap is a click where the finger went down, then the pointer leaves" {
    var t: Touches = .{};
    var q: event.Queue = .{};
    t.feed(.{ .id = 1, .phase = .down, .x = 10, .y = 20, .time = 5 }, 0, 1, true, &q);
    t.feed(.{ .id = 1, .phase = .motion, .x = 13, .y = 22, .time = 6 }, 0, 1, true, &q); // within the threshold
    t.feed(.{ .id = 1, .phase = .up, .x = 13, .y = 22, .time = 9 }, 0, 1, true, &q);
    var buf: [8]Event = undefined;
    try testing.expectEqualSlices(Event, &.{
        .{ .pointer_motion = .{ .x = 10, .y = 20 } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 10, .y = 20, .time = 5 } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = 10, .y = 20, .time = 9 } },
        .pointer_leave,
    }, drain(&q, &buf));
    try testing.expect(!t.flinging());
}

test "a drag past the threshold scrolls the other way, no click; other fingers are left out" {
    var t: Touches = .{};
    var q: event.Queue = .{};
    t.feed(.{ .id = 1, .phase = .down, .x = 10, .y = 100 }, 0, 2, true, &q);
    t.feed(.{ .id = 2, .phase = .down, .x = 50, .y = 50 }, 0, 2, true, &q); // a second finger
    t.feed(.{ .id = 1, .phase = .motion, .x = 10, .y = 90 }, 0, 2, true, &q); // 10 px: under 8 × 2
    t.feed(.{ .id = 1, .phase = .motion, .x = 10, .y = 80 }, 0, 2, true, &q); // 20 px: a drag
    t.feed(.{ .id = 2, .phase = .motion, .x = 0, .y = 0 }, 0, 2, true, &q);
    t.feed(.{ .id = 1, .phase = .motion, .x = 14, .y = 75 }, 0, 2, true, &q);
    t.feed(.{ .id = 2, .phase = .up, .x = 0, .y = 0 }, 0, 2, true, &q);
    t.feed(.{ .id = 1, .phase = .up, .x = 14, .y = 75 }, 0, 2, false, &q); // no fling
    var buf: [8]Event = undefined;
    try testing.expectEqualSlices(Event, &.{
        .{ .pointer_motion = .{ .x = 10, .y = 100 } },
        .{ .scroll = .{ .x = 0, .y = 20, .source = .finger } },
        .{ .scroll = .{ .x = -4, .y = 5, .source = .finger } },
        .pointer_leave,
    }, drain(&q, &buf));
    try testing.expect(!t.flinging());
}

test "a lift while moving flings: the scroll goes on, slowing, until a touch stops it" {
    var t: Touches = .{};
    var q: event.Queue = .{};
    // 2 px a ms upward for 50 ms: scrolls down at 2 px/ms.
    t.feed(.{ .id = 1, .phase = .down, .x = 0, .y = 300, .time = 1000 }, 0, 1, true, &q);
    var y: f32 = 300;
    var time: u32 = 1000;
    for (0..5) |_| {
        y -= 20;
        time += 10;
        t.feed(.{ .id = 1, .phase = .motion, .x = 0, .y = y, .time = time }, 0, 1, true, &q);
    }
    t.feed(.{ .id = 1, .phase = .up, .x = 0, .y = y, .time = time }, 100, 1, true, &q);
    try testing.expect(t.flinging());
    // The pointer stays where the drag scrolled: the fling scrolls there.
    while (q.pop()) |e| try testing.expect(e != .pointer_leave);
    // 16 ms on: about 2 × 325 × (1 − e^(−16/325)) ≈ 31 px.
    try testing.expect(t.tick(116, 1, &q));
    const first = q.pop().?.scroll;
    try testing.expectApproxEqAbs(@as(f32, 31.2), first.y, 0.2);
    try testing.expectEqual(@as(f32, 0), first.x);
    try testing.expectEqual(Event.Scroll.Source.finger, first.source);
    // Later steps of the same length are shorter.
    try testing.expect(t.tick(132, 1, &q));
    try testing.expect(q.pop().?.scroll.y < first.y);
    // A touch stops it.
    t.feed(.{ .id = 4, .phase = .down, .x = 0, .y = 0 }, 140, 1, true, &q);
    try testing.expect(!t.flinging());
    try testing.expect(!t.tick(150, 1, &q));
}

test "a fling ends once slow, having scrolled about v × time_constant" {
    var t: Touches = .{ .fling = .{ .vx = 0, .vy = 1, .t0 = 0 } };
    var q: event.Queue = .{};
    var total: f32 = 0;
    var now: i64 = 0;
    var frames: usize = 0;
    while (t.tick(now, 1, &q)) : (frames += 1) {
        now += 16;
        while (q.pop()) |e| total += e.scroll.y;
    }
    // The last step, then the pointer leaves.
    total += q.pop().?.scroll.y;
    try testing.expectEqual(Event.pointer_leave, q.pop().?);
    // Down to 0.02 px/ms from 1: ln(50) × 325 ms ≈ 1271 ms.
    try testing.expect(frames >= 78 and frames <= 81);
    try testing.expectApproxEqAbs(@as(f32, 325 * 0.98), total, 1);
}

test "a slow lift or one under reduced motion doesn't fling; a cancel lets the finger go" {
    var t: Touches = .{};
    var q: event.Queue = .{};
    t.feed(.{ .id = 1, .phase = .down, .x = 0, .y = 0, .time = 10 }, 0, 1, true, &q);
    t.feed(.{ .id = 1, .phase = .motion, .x = 0, .y = 30, .time = 20 }, 0, 1, true, &q);
    t.feed(.{ .id = 1, .phase = .up, .x = 0, .y = 30, .time = 500 }, 0, 1, true, &q); // still for 480 ms
    try testing.expect(!t.flinging());
    t.feed(.{ .id = 2, .phase = .down, .x = 0, .y = 0, .time = 600 }, 0, 1, true, &q);
    t.feed(.{ .id = 2, .phase = .cancel, .x = 0, .y = 0 }, 0, 1, true, &q);
    t.feed(.{ .id = 2, .phase = .up, .x = 0, .y = 0, .time = 700 }, 0, 1, true, &q); // gone: nothing
    var buf: [16]Event = undefined;
    const got = drain(&q, &buf);
    try testing.expectEqual(Event.pointer_leave, got[got.len - 1]);
    for (got) |e| try testing.expect(e != .pointer_button);
}
