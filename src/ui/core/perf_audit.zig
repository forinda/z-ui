// SPDX-License-Identifier: MIT

//! A performance audit (#1145): rules that explain a slow screen, read
//! from the last frames shown (`Ui.frame_times`), each finding a
//! `zui.Diagnostic` (codes 4xxx) as the accessibility audit's are:
//!
//! - `slow_frame` (4001): frames past the budget, and the phase that
//!   took them there most often.
//! - `idle_rebuild` (4002): frames built for nothing new (no input, no
//!   `State` set, nothing due): the whole UI built again for no change.
//! - `reshaped_text` (4003): text shaped again nearly every frame (text
//!   that changes every frame, or a run cache too small for the screen).
//! - `reshrunk_image` (4004): an image averaged down again nearly every
//!   frame (its pixels or its size change each frame).
//! - `one_thread` (4005): a filter or backdrop drawing the frame on one
//!   thread while rendering takes half the budget or more.
//!
//! `zui.testing.perfAudit` runs it in tests; the debug server's `perf`
//! on a running app.

const std = @import("std");
const FrameTime = @import("Ui.zig").FrameTime;
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const FrameTimes = @import("stats.zig").FrameTimes;

pub const Options = struct {
    /// A frame's budget, ms: 60 Hz by default.
    budget_ms: f64 = 16.7,
    /// Frames the rules that count "nearly every frame" need at least.
    min_frames: usize = 10,
    /// The share of frames that is "nearly every frame".
    every: f64 = 0.9,
};

/// The findings of `frames`, their messages in `arena`, at most one per
/// rule.
pub fn audit(arena: std.mem.Allocator, frames: []const FrameTime, opts: Options) error{OutOfMemory}![]Diagnostic {
    var out: std.ArrayList(Diagnostic) = .empty;
    if (frames.len == 0) return out.items;
    const budget_ns: u64 = @intFromFloat(@max(0, opts.budget_ms) * std.time.ns_per_ms);
    var slow: usize = 0;
    var worst: u64 = 0;
    var phases = std.EnumArray(FrameTime.Phase, usize).initFill(0);
    var idle: usize = 0;
    var shaped: usize = 0;
    var averaged: usize = 0;
    var filtered_slow: usize = 0;
    for (frames) |t| {
        const total = t.total();
        worst = @max(worst, total);
        if (total > budget_ns) {
            slow += 1;
            phases.getPtr(t.slowest()).* += 1;
        }
        if (t.reasons.none()) idle += 1;
        if (t.runs_shaped > 0) shaped += 1;
        if (t.images_averaged > 0) averaged += 1;
        if (t.filtered and t.render_ns * 2 >= budget_ns) filtered_slow += 1;
    }
    const n = frames.len;
    if (slow > 0) {
        var most: FrameTime.Phase = .build;
        for (std.enums.values(FrameTime.Phase)) |ph| if (phases.get(ph) > phases.get(most)) {
            most = ph;
        };
        try out.append(arena, .{ .code = .slow_frame, .message = try std.fmt.allocPrint(arena, "{d} of {d} frames over {d:.1} ms, the worst {d:.1} ms, most in {t}", .{ slow, n, opts.budget_ms, ms(worst), most }) });
    }
    const enough = n >= opts.min_frames;
    if (enough and @as(f64, @floatFromInt(idle)) >= 0.5 * @as(f64, @floatFromInt(n))) {
        try out.append(arena, .{ .code = .idle_rebuild, .message = try std.fmt.allocPrint(arena, "{d} of {d} frames built with nothing new", .{ idle, n }) });
    }
    if (enough and nearly(shaped, n, opts.every)) {
        try out.append(arena, .{ .code = .reshaped_text, .message = try std.fmt.allocPrint(arena, "text shaped in {d} of {d} frames", .{ shaped, n }) });
    }
    if (enough and nearly(averaged, n, opts.every)) {
        try out.append(arena, .{ .code = .reshrunk_image, .message = try std.fmt.allocPrint(arena, "images shrunk again in {d} of {d} frames", .{ averaged, n }) });
    }
    if (filtered_slow > 0) {
        try out.append(arena, .{ .code = .one_thread, .message = try std.fmt.allocPrint(arena, "{d} frames rendered on one thread, taking half the budget or more", .{filtered_slow}) });
    }
    return out.items;
}

/// `audit` of the frames `times` keeps (`Ui.frame_times`), oldest
/// first.
pub fn ofTimes(arena: std.mem.Allocator, times: *const FrameTimes, opts: Options) error{OutOfMemory}![]Diagnostic {
    const all = try arena.alloc(FrameTime, times.len);
    const k = times.newest(times.len, all);
    return audit(arena, all[0..k], opts);
}

fn nearly(k: usize, n: usize, share: f64) bool {
    return @as(f64, @floatFromInt(k)) >= share * @as(f64, @floatFromInt(n));
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

const testing = std.testing;

fn find(got: []const Diagnostic, code: @import("diagnostic.zig").Code) ?Diagnostic {
    for (got) |d| if (d.code == code) return d;
    return null;
}

test "perf audit: each rule, reproduced" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ms_ = std.time.ns_per_ms;
    var frames: [12]FrameTime = @splat(.{ .build_ns = 2 * ms_, .render_ns = 3 * ms_, .reasons = .{ .input = true } });
    try testing.expectEqual(0, (try audit(arena, &frames, .{})).len);
    // Slow, in render.
    frames[3].render_ns = 30 * ms_;
    var got = try audit(arena, &frames, .{});
    const slow = find(got, .slow_frame).?;
    try testing.expect(std.mem.indexOf(u8, slow.message, "most in render") != null);
    try testing.expect(std.mem.indexOf(u8, slow.message, "1 of 12") != null);
    // Built for nothing, text reshaped, images shrunk again, one thread.
    for (&frames) |*t| {
        t.reasons = .{};
        t.runs_shaped = 3;
        t.images_averaged = 1;
    }
    frames[3].filtered = true;
    got = try audit(arena, &frames, .{});
    try testing.expect(find(got, .idle_rebuild) != null);
    try testing.expect(find(got, .reshaped_text) != null);
    try testing.expect(find(got, .reshrunk_image) != null);
    try testing.expect(find(got, .one_thread) != null);
    // Too few frames to say "every frame".
    got = try audit(arena, frames[0..4], .{});
    try testing.expect(find(got, .reshaped_text) == null and find(got, .idle_rebuild) == null);
    try testing.expectEqual(0, (try audit(arena, &.{}, .{})).len);
}
