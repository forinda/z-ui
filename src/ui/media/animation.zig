// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Animated images: whole frames, each shown for its delay, played a
//! number of times or forever. What the GIF decoder gives
//! (`gif.decode`) and the image widget plays (`widgets.animation`).
//!
//! Frames are already composited (each the whole picture, as shown), so
//! any frame can be drawn on its own, and `at` says which one shows a
//! given time into the animation.

const std = @import("std");
const testing = std.testing;

/// One frame: the whole picture as shown (premultiplied ARGB, `width`
/// × `height` of its animation), for `delay_ms`.
pub const Frame = struct { pixels: []u32, delay_ms: u32 };

/// Frames in order, shown in turn.
pub const Animation = struct {
    width: u32,
    height: u32,
    frames: []Frame,
    /// How many times it plays through; null: forever.
    plays: ?u32 = null,

    /// Frees the frames. Only for an animation whose `frames` and each
    /// frame's `pixels` were allocated with `gpa`, each on its own (as
    /// the decoders make them); one that borrows or shares buffers is
    /// freed by whoever built it.
    pub fn deinit(a: Animation, gpa: std.mem.Allocator) void {
        for (a.frames) |f| gpa.free(f.pixels);
        gpa.free(a.frames);
    }

    /// Which frame shows `ms` into the animation, and how long until the
    /// next one does (null once it has stopped on its last frame).
    pub const Shown = struct { index: usize, next_ms: ?u32 };

    /// The frame showing `ms` after it started.
    pub fn at(a: Animation, ms: u64) Shown {
        if (a.frames.len == 0) return .{ .index = 0, .next_ms = null };
        var total: u64 = 0;
        for (a.frames) |f| total += f.delay_ms;
        const last: Shown = .{ .index = a.frames.len - 1, .next_ms = null };
        if (a.frames.len == 1 or total == 0) return last;
        if (a.plays) |n| if (ms / total >= n) return last;
        var t = ms % total;
        for (a.frames, 0..) |f, i| {
            if (t < f.delay_ms) {
                const left: u32 = @intCast(f.delay_ms - t);
                // The last frame of the last play stays.
                const ends = a.plays != null and i == a.frames.len - 1 and ms / total + 1 >= a.plays.?;
                return .{ .index = i, .next_ms = if (ends) null else left };
            }
            t -= f.delay_ms;
        }
        return last;
    }
};

test "at: each frame for its delay, looping forever or stopping on the last" {
    var px: [1]u32 = .{0};
    var frames = [_]Frame{ .{ .pixels = &px, .delay_ms = 100 }, .{ .pixels = &px, .delay_ms = 50 }, .{ .pixels = &px, .delay_ms = 200 } };
    var a: Animation = .{ .width = 1, .height = 1, .frames = &frames };
    try testing.expectEqual(Animation.Shown{ .index = 0, .next_ms = 100 }, a.at(0));
    try testing.expectEqual(Animation.Shown{ .index = 0, .next_ms = 1 }, a.at(99));
    try testing.expectEqual(Animation.Shown{ .index = 1, .next_ms = 50 }, a.at(100));
    try testing.expectEqual(Animation.Shown{ .index = 2, .next_ms = 200 }, a.at(150));
    try testing.expectEqual(Animation.Shown{ .index = 0, .next_ms = 90 }, a.at(360)); // forever: round again
    a.plays = 2;
    try testing.expectEqual(Animation.Shown{ .index = 0, .next_ms = 90 }, a.at(360));
    try testing.expectEqual(Animation.Shown{ .index = 2, .next_ms = null }, a.at(2 * 350 - 10)); // last play's last frame
    try testing.expectEqual(Animation.Shown{ .index = 2, .next_ms = null }, a.at(1_000_000));
    // One frame, or no time at all: it just shows.
    try testing.expectEqual(Animation.Shown{ .index = 0, .next_ms = null }, (Animation{ .width = 1, .height = 1, .frames = frames[0..1] }).at(5));
    for (&frames) |*f| f.delay_ms = 0;
    a.plays = null;
    try testing.expectEqual(Animation.Shown{ .index = 2, .next_ms = null }, a.at(5));
}
