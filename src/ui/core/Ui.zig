// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The UI core: each frame the app describes its whole UI again into a
//! fresh draw list (immediate mode), and everything that frame allocates
//! lives in one arena that is reset, not freed, when the next frame
//! begins. After the first few frames, building a UI allocates nothing
//! from the system.
//!
//! Design: docs/design.md (UI model: hybrid, per-frame arena).

const std = @import("std");
const DrawList = @import("../render/DrawList.zig");

const Ui = @This();

arena: std.heap.ArenaAllocator,

/// One frame being built. Everything in it, the draw list included, is
/// valid until the next `begin`.
pub const Frame = struct {
    /// Scratch memory for this frame; freed all at once next frame.
    arena: std.mem.Allocator,
    list: DrawList = .{},
    /// Size in pixels, and pixels per logical unit.
    width: f32,
    height: f32,
    scale: f32,

    pub fn add(f: *Frame, c: DrawList.Command) error{OutOfMemory}!void {
        try f.list.add(f.arena, c);
    }
};

pub fn init(gpa: std.mem.Allocator) Ui {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(ui: *Ui) void {
    ui.arena.deinit();
}

/// Starts a frame `width` × `height` pixels at `scale`, discarding the
/// previous frame's memory but keeping its capacity.
pub fn begin(ui: *Ui, width: f32, height: f32, scale: f32) Frame {
    _ = ui.arena.reset(.retain_capacity);
    return .{ .arena = ui.arena.allocator(), .width = width, .height = height, .scale = scale };
}

const testing = std.testing;

test "steady-state frames allocate nothing" {
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var ui = Ui.init(counting.allocator());
    defer ui.deinit();
    var after_warmup: usize = 0;
    for (0..50) |i| {
        var f = ui.begin(800, 600, 1);
        for (0..1000) |_| try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .color = .{ .r = 0, .g = 0, .b = 0 } } });
        _ = try f.arena.alloc(u8, 3000); // widget scratch
        if (i == 2) after_warmup = counting.allocations;
    }
    try testing.expectEqual(after_warmup, counting.allocations);
}

test "a frame carries its size and starts empty" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = ui.begin(800, 600, 1.5);
    try f.add(.pop_clip);
    f = ui.begin(800, 600, 1.5);
    try testing.expectEqual(0, f.list.commands.items.len);
    try testing.expectEqual(1.5, f.scale);
    try testing.expectEqual(800, f.width);
}
